"""A transport owns a single upstream MCP session and its own request ID space."""

import asyncio
import itertools
import json
import os
import time

import aiohttp
import psutil

LISTS = {
    "tools/list": "tools",
    "prompts/list": "prompts",
    "resources/list": "resources",
    "resources/templates/list": "resourceTemplates",
}
LIMIT = 16 * 1024 * 1024


class RPCError(Exception):
    def __init__(self, error):
        self.error = error


async def events(response):
    data = []
    async for raw in response.content:
        line = raw.decode().rstrip("\r\n")
        if line.startswith("data:"):
            data.append(line[5:].lstrip())
        elif not line and data:
            yield json.loads("\n".join(data))
            data = []


class Peer:
    def __init__(self, launch, notify):
        self.launch = launch
        self.notify = notify
        self.pending = {}
        self.ids = itertools.count(1)
        self.child = self.http = self.reader = self.process = None
        self.last = time.monotonic()
        self.dead = False
        self.busy = 0
        self.headers = {"Accept": "application/json, text/event-stream"}

    async def start(self, params):
        cfg = self.launch
        if "url" in cfg:
            self.headers.update(cfg.get("headers", {}))
            for key, env in cfg.get("env_http_headers", {}).items():
                self.headers[key] = os.environ[env]
            if token := cfg.get("bearer_token_env_var"):
                self.headers["Authorization"] = "Bearer " + os.environ[token]
            self.http = aiohttp.ClientSession(read_bufsize=LIMIT)
        else:
            env = {
                key: os.environ[key]
                for key in (
                    "HOME",
                    "PATH",
                    "USER",
                    "LOGNAME",
                    "SHELL",
                    "LANG",
                    "TMPDIR",
                )
                if key in os.environ
            }
            env.update(cfg.get("env", {}))
            self.child = await asyncio.create_subprocess_exec(
                cfg["command"],
                *cfg.get("args", []),
                stdin=-1,
                stdout=-1,
                stderr=-3,
                limit=LIMIT,
                env=env,
                cwd=cfg.get("cwd"),
            )
            self.process = psutil.Process(self.child.pid)
            self.process.cpu_percent()
            self.reader = asyncio.create_task(self.read_lines())
        init = await self.request("initialize", params)
        self.headers["MCP-Protocol-Version"] = init["protocolVersion"]
        await self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        if self.http:
            self.reader = asyncio.create_task(self.listen())
        return init

    async def listen(self):
        try:
            async with self.http.get(
                self.launch["url"],
                headers=self.headers,
                allow_redirects=False,
                timeout=aiohttp.ClientTimeout(total=None),
            ) as r:
                if r.status == 200 and r.content_type == "text/event-stream":
                    async for msg in events(r):
                        self.receive(msg)
        except (aiohttp.ClientError, ValueError):
            pass

    async def read_lines(self):
        try:
            while line := await self.child.stdout.readline():
                try:
                    self.receive(json.loads(line))
                except ValueError:
                    continue
        finally:
            self.dead = True
            for waiter in self.pending.values():
                if not waiter.done():
                    waiter.set_exception(ConnectionError("server exited"))

    def receive(self, msg):
        self.last = time.monotonic()
        if "method" in msg:
            self.notify(msg)
        elif (future := self.pending.get(msg.get("id"))) and not future.done():
            future.set_result(msg)

    async def send(self, msg):
        if self.child:
            self.child.stdin.write(json.dumps(msg).encode() + b"\n")
            await self.child.stdin.drain()
            return
        async with self.http.post(
            self.launch["url"], json=msg, headers=self.headers, allow_redirects=False
        ) as r:
            if r.status == 404:
                self.dead = True
            if r.status not in (200, 202, 204):
                raise ConnectionError("upstream HTTP error")
            if msg.get("method") == "initialize" and "Mcp-Session-Id" in r.headers:
                self.headers["Mcp-Session-Id"] = r.headers["Mcp-Session-Id"]
            if r.status != 200:
                return
            if r.content_type == "text/event-stream":
                async for event in events(r):
                    self.receive(event)
                    if (
                        "id" in msg
                        and event.get("id") == msg["id"]
                        and "method" not in event
                    ):
                        break
            else:
                self.receive(await r.json())

    async def request(self, method, params):
        uid = next(self.ids)
        future = self.pending[uid] = asyncio.get_running_loop().create_future()
        try:
            async with asyncio.timeout(120):
                await self.send(
                    dict(jsonrpc="2.0", id=uid, method=method, params=params)
                )
                response = await future
                if "error" in response:
                    raise RPCError(response["error"])
                return response["result"]
        finally:
            self.pending.pop(uid, None)
            self.last = time.monotonic()

    async def lists(self, init):
        result = {}
        for method, key in LISTS.items():
            cap = method.split("/")[0]
            if cap not in init.get("capabilities", {}):
                continue
            rows = result[key] = []
            page = {}
            seen = set()
            while True:
                try:
                    data = await self.request(method, page)
                except RPCError as e:
                    if e.error.get("code") == -32601:
                        break
                    raise
                rows.extend(data[key])
                cursor = data.get("nextCursor")
                if not cursor:
                    break
                if cursor in seen:
                    raise ValueError("Repeated cursor")
                seen.add(cursor)
                page = {"cursor": cursor}
        return result

    async def close(self):
        self.dead = True
        if self.reader:
            self.reader.cancel()
        if self.child and self.child.returncode is None:
            self.child.stdin.close()
            try:
                self.child.terminate()
                try:
                    await asyncio.wait_for(self.child.wait(), 3)
                except TimeoutError:
                    self.child.kill()
                    await self.child.wait()
            except ProcessLookupError:
                pass
        if self.http:
            if "Mcp-Session-Id" in self.headers:
                try:
                    async with self.http.delete(
                        self.launch["url"],
                        headers=self.headers,
                        allow_redirects=False,
                        timeout=3,
                    ):
                        pass
                except (aiohttp.ClientError, TimeoutError):
                    pass
            await self.http.close()
