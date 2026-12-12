import asyncio
import hashlib
import json
import sqlite3
import time
import uuid
from pathlib import Path

import psutil

from config import save
from peer import LISTS, Peer, RPCError


def enabled(policy):
    return policy.get("enabled", True) and policy.get("until", 0) <= time.time()


def fingerprint(cfg):
    files = [cfg.get("command", ""), *cfg.get("args", [])]

    def modified(file):
        try:
            return Path(file).stat().st_mtime_ns if file.startswith("/") else None
        except OSError:
            return None

    return hashlib.sha256(
        json.dumps([cfg, list(map(modified, files))], sort_keys=True).encode()
    ).hexdigest()


class Hub:
    def __init__(self, root, vault, limit=16):
        self.root = root
        self.vault = vault
        self.limit = limit
        self.registry = root / "servers.json"
        self.servers = (
            json.loads(self.registry.read_text()) if self.registry.exists() else {}
        )
        self.clients = {}
        self.peers = {}
        self.catalog = {}
        self.errors = set()
        self.asks = {}
        self.activity = 0
        self.db = sqlite3.connect(root / "usage.sqlite")
        self.db.executescript("""
        CREATE TABLE IF NOT EXISTS calls(at REAL,server TEXT,tool TEXT,client TEXT,session TEXT,
                                         milliseconds INTEGER,ok INTEGER,bytes INTEGER);
        CREATE INDEX IF NOT EXISTS by_time ON calls(at);
        CREATE TABLE IF NOT EXISTS audit(at REAL,server TEXT,tool TEXT,action TEXT,session TEXT);
        """)
        self.launches = {}
        for name, options in self.servers.items():
            try:
                self.launches[name] = (
                    vault.get(options["keychain"])
                    if "keychain" in options
                    else options["launch"]
                )
            except Exception:
                self.errors.add(name)

    def cache_path(self, name):
        return self.root / (hashlib.sha256(name.encode()).hexdigest() + ".json")

    def cached(self, name):
        try:
            data = self.catalog.get(name) or json.loads(
                self.cache_path(name).read_text()
            )
            if time.time() - data["saved"] < 604800 and data["key"] == fingerprint(
                self.launches[name]
            ):
                self.catalog[name] = data
                return True
        except (OSError, ValueError, KeyError):
            pass
        self.catalog.pop(name, None)
        return False

    def broadcast(self):
        for client in self.clients.values():
            client.push(dict(jsonrpc="2.0", method="notifications/tools/list_changed"))

    async def refresh(self, name, peer):
        lists = await peer.lists(peer.init)
        if peer.dead:
            return
        old = self.catalog.get(name)
        data = dict(
            saved=time.time(),
            key=fingerprint(self.launches[name]),
            init=peer.init,
            lists=lists,
        )
        save(self.cache_path(name), json.dumps(data))
        self.catalog[name] = data
        if old and old["lists"].get("tools") != lists.get("tools"):
            self.broadcast()

    def notification(self, key, msg):
        name, sid = key
        peer = self.peers.get(key)
        if not peer:
            return
        if "id" in msg:
            # The hub advertises no sampling, roots or elicitation capabilities.
            asyncio.create_task(
                peer.send(
                    dict(
                        jsonrpc="2.0",
                        id=msg["id"],
                        error=dict(code=-32601, message="Unsupported"),
                    )
                )
            )
        elif msg["method"] == "notifications/tools/list_changed":
            asyncio.create_task(self.update_tools(name, peer))
        elif sid and sid in self.clients:
            self.clients[sid].push(msg)

    async def update_tools(self, name, peer):
        try:
            await self.refresh(name, peer)
        except Exception:
            self.errors.add(name)

    async def stop(self, key):
        peer = self.peers.pop(key, None)
        if peer:
            if not peer.ready.done():
                peer.ready.cancel()
            await asyncio.gather(peer.ready, return_exceptions=True)
            await peer.close()

    async def acquire(self, name, client):
        opts = self.servers[name]
        key = (name, None if opts["shared"] else client.id)
        if key in self.peers and self.peers[key].dead:
            await self.stop(key)
        if key not in self.peers:
            if len(self.peers) >= self.limit:
                eligible = [
                    (p.last, k) for k, p in self.peers.items() if self.idle(k, p)
                ]
                if not eligible:
                    raise RuntimeError("At capacity")
                await self.stop(min(eligible, key=lambda item: item[0])[1])
                return await self.acquire(name, client)
            peer = Peer(self.launches[name], lambda msg: self.notification(key, msg))
            self.peers[key] = peer
            peer.ready = asyncio.create_task(self.start(name, client, peer))
        peer = self.peers[key]
        peer.busy += 1
        try:
            await asyncio.shield(peer.ready)
            return peer
        except BaseException:
            peer.busy -= 1
            if peer.ready.done() and self.peers.get(key) is peer:
                await self.stop(key)
            if peer.ready.cancelled():
                raise ConnectionError("Server stopped")
            raise

    async def start(self, name, client, peer):
        try:
            peer.init = await peer.start({**client.params, "capabilities": {}})
            await self.refresh(name, peer)
            self.errors.discard(name)
        except Exception:
            self.errors.add(name)
            peer.dead = True
            raise

    def idle(self, key, p):
        return not (
            self.servers[key[0]]["always"] or p.busy or p.pending or not p.ready.done()
        )

    async def reap(self, pressure=False, shared_only=False):
        stopped = []
        for key, p in list(self.peers.items()):
            if shared_only and key[1] is not None:
                continue
            seconds = self.servers[key[0]]["idle"]
            if self.peers.get(key) is p and (
                p.dead
                or (
                    self.idle(key, p)
                    and (pressure or seconds and time.monotonic() - p.last >= seconds)
                )
            ):
                stopped.append(key[0])
                await self.stop(key)
        for name, opts in self.servers.items():
            if opts["always"] and enabled(opts):
                for client in list(self.clients.values()):
                    if (name, client.id) not in self.peers:
                        await self.warm(name, client)
            for tool, policy in [("", opts), *opts.get("tools", {}).items()]:
                if policy.get("until") and policy["until"] <= time.time():
                    await self.policy(name, tool, "ask" if policy.get("ask") else "on")

        return stopped

    async def warm(self, name, client):
        opts = self.servers[name]
        if not enabled(opts):
            return
        if self.cached(name) and not opts["always"]:
            return
        try:
            peer = await self.acquire(name, client)
            peer.busy -= 1
        except Exception:
            self.errors.add(name)

    async def initialize(self, client, params):
        client.params = params
        self.clients[client.id] = client
        await asyncio.gather(*(self.warm(n, client) for n in self.servers))
        instructions = "\n\n".join(
            f"[{n}] {data['init']['instructions']}"
            for n, data in self.catalog.items()
            if enabled(self.servers[n]) and data["init"].get("instructions")
        )
        return dict(
            protocolVersion=params.get("protocolVersion", "2025-06-18"),
            serverInfo=dict(name="XNotch", version="1"),
            instructions=instructions,
            capabilities=dict(tools=dict(listChanged=True), resources={}, prompts={}),
        )

    async def disconnect(self, client):
        self.clients.pop(client.id, None)
        for key in list(self.peers):
            if key[1] == client.id:
                await self.stop(key)

    def listing(self, kind):
        rows = []
        for name, opts in self.servers.items():
            if not enabled(opts):
                continue
            for item in self.catalog.get(name, {}).get("lists", {}).get(kind, []):
                row = dict(item)
                if kind in ("tools", "prompts"):
                    if kind == "tools" and not enabled(
                        opts.get("tools", {}).get(item["name"], {})
                    ):
                        continue
                    row["name"] = name + "__" + item["name"]
                else:
                    field = "uri" if kind == "resources" else "uriTemplate"
                    row[field] = f"xnotch://{name}/" + item[field]
                rows.append(row)
        return {kind: rows}

    def audit(self, name, tool, action, sid=""):
        with self.db:
            self.db.execute(
                "INSERT INTO audit VALUES(?,?,?,?,?)",
                (time.time(), name, tool, action, sid),
            )

    async def policy(self, name, tool, action):
        opts = self.servers[name]
        policy = opts.setdefault("tools", {}).setdefault(tool, {}) if tool else opts
        if action == "hour":
            policy.update(enabled=True, until=time.time() + 3600)
        elif action in ("on", "off"):
            policy.update(enabled=action == "on", until=0, ask=False)
        elif action == "ask" and tool:
            policy.update(enabled=True, until=0, ask=True)
        else:
            raise ValueError()
        save(self.registry, json.dumps(self.servers, indent=2))
        self.audit(name, tool, action)
        if not tool:
            if not enabled(opts):
                for key in list(self.peers):
                    if key[0] == name:
                        await self.stop(key)
            else:
                for client in list(self.clients.values()):
                    await self.warm(name, client)
        self.broadcast()

    async def confirm(self, name, tool, client):
        uid = uuid.uuid4().hex
        future = asyncio.get_running_loop().create_future()
        self.asks[uid] = (
            dict(id=uid, server=name, tool=tool, client=client.name),
            future,
        )
        try:
            allowed = await asyncio.wait_for(future, 60)
        except TimeoutError:
            allowed = False
        finally:
            self.asks.pop(uid, None)
        self.audit(name, tool, "approved" if allowed else "denied", client.id)
        if not allowed:
            raise PermissionError()

    async def dispatch(self, client, method, params):
        if method == "initialize":
            return await self.initialize(client, params)
        if method in ("ping", "logging/setLevel"):
            return {}
        if method in LISTS:
            return self.listing(LISTS[method])
        params = dict(params)
        if method in ("tools/call", "prompts/get"):
            name, _, tool = params["name"].partition("__")
            params["name"] = tool
        elif method == "resources/read":
            if not params["uri"].startswith("xnotch://"):
                raise ValueError()
            name, _, tool = params["uri"][9:].partition("/")
            params["uri"] = tool
        else:
            raise RPCError(dict(code=-32601, message="Method not found"))
        opts = self.servers[name]
        call = method == "tools/call"
        start = time.time()
        ok = False
        size = 0
        try:
            policy = opts.get("tools", {}).get(tool, {}) if call else {}
            if not enabled(opts) or not enabled(policy):
                raise PermissionError()
            approved = policy.get("ask", False)
            if approved:
                await self.confirm(name, tool, client)
                if not enabled(opts):
                    raise PermissionError()
            peer = await self.acquire(name, client)
            try:
                # Policy may have changed during a cold launch or approval.
                current = opts.get("tools", {}).get(tool, {}) if call else {}
                if (
                    not enabled(opts)
                    or not enabled(current)
                    or current.get("ask")
                    and not approved
                ):
                    raise PermissionError()
                result = await peer.request(method, params)
                ok = not result.get("isError", False)
                size = len(json.dumps(result, ensure_ascii=False).encode())
                return result
            finally:
                peer.busy -= 1
        finally:
            if call:
                self.activity += 1
                with self.db:
                    self.db.execute(
                        "INSERT INTO calls VALUES(?,?,?,?,?,?,?,?)",
                        (
                            start,
                            name,
                            tool,
                            client.name,
                            client.id,
                            round((time.time() - start) * 1000),
                            ok,
                            size,
                        ),
                    )

    def status(self):
        counts = dict(
            self.db.execute("""SELECT server,count(*) FROM calls
            WHERE at>=unixepoch('now','localtime','start of day','utc') GROUP BY server""")
        )
        rows = []
        for name, opts in self.servers.items():
            peers = [p for k, p in self.peers.items() if k[0] == name and not p.dead]
            rss = cpu = 0
            for p in peers:
                if p.process:
                    try:
                        rss += p.process.memory_info().rss
                        cpu += p.process.cpu_percent()
                    except psutil.Error:
                        pass
            state = (
                "stopped"
                if not enabled(opts)
                else "error"
                if name in self.errors
                else "running"
                if peers
                else "cached"
                if name in self.catalog
                else "idle"
            )
            tools = []
            for item in self.catalog.get(name, {}).get("lists", {}).get("tools", []):
                policy = opts.get("tools", {}).get(item["name"], {})
                tools.append(
                    dict(
                        name=item["name"],
                        enabled=enabled(policy),
                        ask=policy.get("ask", False),
                    )
                )
            rows.append(
                dict(
                    name=name,
                    state=state,
                    rss=rss,
                    cpu=cpu,
                    calls=counts.get(name, 0),
                    enabled=enabled(opts),
                    tools=tools,
                    until=opts.get("until", 0),
                )
            )
        return dict(
            servers=rows,
            asks=[a for a, _ in self.asks.values()],
            activity=self.activity,
        )
