import asyncio
import json
import os
import secrets
import signal
import time
import uuid

from aiohttp import web

from config import ROOT, Keychain, save
from hub import Hub
from peer import LIMIT, RPCError


class Client:
    def __init__(self):
        self.id = uuid.uuid4().hex
        self.params = {}
        self.queue = asyncio.Queue(256)
        self.last = time.monotonic()
        self.streaming = False
        self.local = False
        self.tasks = set()

    @property
    def name(self):
        return self.params.get("clientInfo", {}).get("name", "unknown")

    def push(self, msg):
        if self.queue.full():
            self.queue.get_nowait()
        self.queue.put_nowait(msg)

    async def handle(self, hub, msg):
        self.last = time.monotonic()
        if "id" not in msg:
            return
        response = dict(jsonrpc="2.0", id=msg["id"])
        try:
            if (msg.get("method") == "initialize") == bool(self.params):
                raise ValueError()
            response["result"] = await hub.dispatch(
                self, msg["method"], msg.get("params", {})
            )
        except RPCError as e:
            response["error"] = e.error
        except PermissionError:
            response["error"] = dict(code=-32001, message="Blocked by XNotch policy")
        except Exception:
            response["error"] = dict(
                code=-32603, message="XNotch server unavailable or invalid request"
            )
        return response


async def relay(hub, reader, writer):
    client = Client()
    client.local = True

    async def send():
        while True:
            msg = await client.queue.get()
            writer.write(json.dumps(msg).encode() + b"\n")
            await writer.drain()

    async def reply(msg):
        response = await client.handle(hub, msg)
        if response:
            client.push(response)

    sender = asyncio.create_task(send())
    try:
        while line := await reader.readline():
            msg = json.loads(line)
            if msg.get("method") == "initialize":
                await reply(msg)
            else:
                task = asyncio.create_task(reply(msg))
                client.tasks.add(task)
                task.add_done_callback(client.tasks.discard)
    finally:
        sender.cancel()
        for task in client.tasks:
            task.cancel()
        await hub.disconnect(client)
        writer.close()


def application(hub, token, admin):
    app = web.Application(client_max_size=LIMIT)

    async def endpoint(request):
        control = request.path == "/control"
        if request.headers.get("Origin") or not secrets.compare_digest(
            request.headers.get("Authorization", ""),
            "Bearer " + (admin if control else token),
        ):
            raise web.HTTPForbidden()
        if control:
            data = await request.json()
            if "decision" in data:
                pending = hub.asks.get(data["decision"])
                if pending and not pending[1].done():
                    pending[1].set_result(data["allow"] is True)
            elif "server" in data:
                await hub.policy(data["server"], data.get("tool", ""), data["action"])
            elif data.get("trim"):
                stopped = await hub.reap(True, shared_only=True)
                return web.json_response({**hub.status(), "trimmed": stopped})
            return web.json_response(hub.status())
        sid = request.headers.get("Mcp-Session-Id")
        client = hub.clients.get(sid)
        if sid and not client:
            raise web.HTTPNotFound()
        if request.method == "POST":
            msg = await request.json()
            if not isinstance(msg, dict):
                raise web.HTTPBadRequest()
            if not client:
                if msg.get("method") != "initialize":
                    raise web.HTTPBadRequest()
                client = Client()
            result = await client.handle(hub, msg)
            if not result:
                return web.Response(status=202)
            return web.json_response(result, headers={"Mcp-Session-Id": client.id})
        if not client:
            raise web.HTTPBadRequest()
        if request.method == "DELETE":
            await hub.disconnect(client)
            return web.Response(status=204)
        if request.method != "GET" or client.streaming:
            raise web.HTTPConflict()
        stream = web.StreamResponse(
            headers={"Content-Type": "text/event-stream", "Cache-Control": "no-cache"}
        )
        await stream.prepare(request)
        client.streaming = True
        try:
            while sid in hub.clients:
                try:
                    msg = await asyncio.wait_for(client.queue.get(), 20)
                    await stream.write(b"data: " + json.dumps(msg).encode() + b"\n\n")
                except TimeoutError:
                    await stream.write(b": keepalive\n\n")
        except ConnectionError:
            pass
        finally:
            client.streaming = False
        return stream

    app.router.add_post("/control", endpoint)
    app.router.add_route("*", "/mcp", endpoint)
    return app


async def run():
    os.umask(0o077)
    vault = Keychain()
    hub = Hub(ROOT, vault, int(os.getenv("XNOTCH_MAX_INSTANCES", "16")))

    def token(name):
        path = ROOT / name
        if not path.exists():
            save(path, secrets.token_hex(32))
        return path.read_text()

    runner = web.AppRunner(
        application(hub, token("client.token"), token("admin.token"))
    )
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", 48721).start()
    path = ROOT / "hub.sock"
    path.unlink(missing_ok=True)
    server = await asyncio.start_unix_server(
        lambda r, w: relay(hub, r, w), path, limit=LIMIT
    )
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    loop.add_signal_handler(signal.SIGUSR1, lambda: asyncio.create_task(hub.reap(True)))
    vault.lib.observe_pressure()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    try:
        while not stop.is_set():
            try:
                await asyncio.wait_for(stop.wait(), 5)
            except TimeoutError:
                await hub.reap()
                for client in list(hub.clients.values()):
                    if (
                        not client.local
                        and not client.streaming
                        and not client.tasks
                        and time.monotonic() - client.last > 3600
                    ):
                        await hub.disconnect(client)
    finally:
        server.close()
        await asyncio.gather(*(hub.stop(k) for k in list(hub.peers)))
        await runner.cleanup()


if __name__ == "__main__":
    asyncio.run(run())
