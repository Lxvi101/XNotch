import tempfile
import asyncio
import json
from pathlib import Path
import sys
import time
import unittest
import tomllib
from aiohttp.test_utils import TestClient, TestServer
from daemon import application, Client
from hub import Hub
from migrate import migrate


class Vault(dict):
    put = dict.__setitem__


class Migration(unittest.TestCase):
    def test_import(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            a = root / ".claude.json"
            b = root / ".codex/config.toml"
            b.parent.mkdir()
            a.write_text(
                json.dumps(
                    dict(
                        projects={
                            "/tmp/demo": {"mcpServers": {"private": {"command": "abc"}}}
                        },
                        mcpServers={
                            "disko": {
                                "command": "node",
                                "args": [
                                    "/x/mcp-lazy.mjs",
                                    "--idle",
                                    "42",
                                    "--",
                                    "real",
                                ],
                            }
                        },
                    )
                )
            )
            b.write_text(
                '# Keep\nmodel="demo"\n[mcp_servers.slay]\ncommand="slay"\n[mcp_servers.test]\nurl="https://example.invalid"\nhttp_headers={ Authorization="secret" }'
            )
            originals = [p.read_bytes() for p in (a, b)]
            vault = Vault()
            servers = migrate(root, root, vault)
            self.assertTrue(servers["slay"]["always"])
            self.assertFalse(servers["private"]["enabled"])
            self.assertEqual(servers["disko"]["idle"], 42)
            self.assertEqual(vault[servers["disko"]["keychain"]]["command"], "real")
            self.assertNotIn("secret", (root / "servers.json").read_text())
            self.assertEqual(list(json.loads(a.read_text())["mcpServers"]), ["xnotch"])
            self.assertEqual(
                list(tomllib.loads(b.read_text())["mcp_servers"]), ["xnotch"]
            )
            self.assertIn("# Keep", b.read_text())
            for p, data in zip((a, b), originals):
                self.assertEqual(
                    next(p.parent.glob(p.name + ".before*")).read_bytes(), data
                )
            with self.assertRaises(ValueError):
                migrate(root, root, vault)


class HubTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.launch = dict(
            command=sys.executable,
            args=[str(Path(__file__).with_name("fake.py").resolve())],
        )
        (self.root / "servers.json").write_text(
            json.dumps(
                {"demo": dict(shared=True, always=False, idle=5, launch=self.launch)}
            )
        )
        self.h = Hub(self.root, None)
        self.a, self.b = Client(), Client()
        self.params = {
            "clientInfo": {"name": "fixture"},
            "protocolVersion": "2025-06-18",
        }
        self.call = dict(
            id=7,
            method="tools/call",
            params={"name": "demo__echo", "arguments": {"value": "hello"}},
        )
        await self.h.initialize(self.a, self.params)

    async def asyncTearDown(self):
        for key in list(self.h.peers):
            await self.h.stop(key)
        self.h.db.close()

    async def test_lazy(self):
        await self.h.reap(True)
        self.h.catalog.clear()
        init = await self.h.initialize(self.b, self.params)
        self.assertIn("Fixture", init["instructions"])
        for method in [
            "tools/list",
            "prompts/list",
            "resources/list",
            "resources/templates/list",
        ]:
            await self.h.dispatch(self.b, method, {})
        self.assertFalse(self.h.peers)
        await self.b.handle(self.h, self.call)
        self.assertEqual(len(self.h.peers), 1)
        self.h.launches["demo"]["args"].append("changed")
        self.assertFalse(self.h.cached("demo"))

    async def test_multiplex(self):
        await self.h.initialize(self.b, self.params)
        second = dict(
            self.call, params={"name": "demo__echo", "arguments": {"value": "world"}}
        )
        results = await asyncio.gather(
            self.a.handle(self.h, self.call), self.b.handle(self.h, second)
        )
        self.assertEqual(
            [r["result"]["content"][0]["text"] for r in results], ["hello", "world"]
        )
        self.assertEqual(len({r["result"]["pid"] for r in results}), 1)
        self.assertEqual(self.h.status()["servers"][0]["calls"], 2)

    async def test_policies(self):
        await self.h.policy("demo", "echo", "hour")
        self.assertEqual(self.h.listing("tools")["tools"], [])
        self.assertIn("error", await self.a.handle(self.h, self.call))
        self.assertEqual(
            self.a.queue.get_nowait()["method"], "notifications/tools/list_changed"
        )
        await self.h.policy("demo", "echo", "ask")
        task = asyncio.create_task(self.a.handle(self.h, self.call))
        await asyncio.sleep(0)
        next(iter(self.h.asks.values()))[1].set_result(True)
        self.assertIn("result", await task)
        await self.h.policy("demo", "", "off")
        self.assertFalse(self.h.peers)
        self.assertIn("error", await self.a.handle(self.h, self.call))

    async def test_session_and_pressure(self):
        await self.h.reap(True)
        self.h.servers["demo"].update(shared=False, always=True)
        await self.h.initialize(self.b, self.params)
        await self.a.handle(self.h, self.call)
        await self.h.reap(True)
        self.assertEqual(len(self.h.peers), 2)
        await self.h.disconnect(self.b)
        self.assertEqual(len(self.h.peers), 1)

    async def test_http(self):
        async with TestClient(
            TestServer(application(self.h, "token", "admin"))
        ) as client:
            headers = {"Authorization": "Bearer token"}
            self.assertEqual(
                (await client.post("/control", headers=headers, json={})).status, 403
            )
            r = await client.post(
                "/mcp",
                headers=headers,
                json=dict(id=1, method="initialize", params=self.params),
            )
            headers["Mcp-Session-Id"] = r.headers["Mcp-Session-Id"]
            r = await client.post("/mcp", headers=headers, json=self.call)
            self.assertIn("result", await r.json())
            self.assertEqual((await client.delete("/mcp", headers=headers)).status, 204)

    async def test_changed_catalog_broadcast_and_expiry(self):
        await self.h.reap(True)
        data = self.h.catalog["demo"]
        data["lists"]["tools"] = []
        await self.a.handle(self.h, self.call)
        self.assertEqual(
            self.a.queue.get_nowait()["method"], "notifications/tools/list_changed"
        )
        self.h.catalog["demo"]["saved"] = time.time() - 8 * 86400
        self.assertFalse(self.h.cached("demo"))

    async def test_lock_trim_keeps_session_state(self):
        self.assertEqual(await self.h.reap(True, shared_only=True), ["demo"])
        self.h.servers["demo"]["shared"] = False
        await self.a.handle(self.h, self.call)
        self.assertFalse(await self.h.reap(True, shared_only=True))
        self.assertEqual(len(self.h.peers), 1)

    async def test_cap_and_idle(self):
        peer = next(iter(self.h.peers.values()))
        peer.last = time.monotonic() - 10
        peer.busy = 1
        await self.h.reap()
        self.assertIn(peer, self.h.peers.values())
        peer.busy = 0
        await self.h.reap()
        self.assertFalse(self.h.peers)
        self.h.limit = 1
        self.h.servers["demo"].update(shared=False, always=True)
        await self.a.handle(self.h, self.call)
        await self.h.initialize(self.b, self.params)
        self.assertEqual(len(self.h.peers), 1)
        self.assertIn("error", await self.b.handle(self.h, self.call))

    async def test_timeout_preserves_ask(self):
        await self.h.policy("demo", "echo", "ask")
        await self.h.policy("demo", "echo", "hour")
        self.h.servers["demo"]["tools"]["echo"]["until"] = time.time() - 1
        await self.h.reap()
        self.assertTrue(self.h.status()["servers"][0]["tools"][0]["ask"])

    async def test_http_upstream(self):
        from aiohttp import web

        async def handler(request):
            if request.method != "POST":
                return web.Response(status=405)
            msg = await request.json()
            if msg["method"] == "initialize":
                return web.json_response(
                    {
                        "id": msg["id"],
                        "result": {
                            "capabilities": {"tools": {}},
                            "protocolVersion": "2025-06-18",
                        },
                    },
                    headers={"Mcp-Session-Id": "fixture"},
                )
            self.assertEqual(request.headers["Mcp-Session-Id"], "fixture")
            if "id" not in msg:
                return web.Response(status=202)
            data = json.dumps(dict(id=msg["id"], result={"tools": [{"name": "echo"}]}))
            return web.Response(
                text="data: " + data + "\n\n", content_type="text/event-stream"
            )

        app = web.Application()
        app.router.add_route("*", "/mcp", handler)
        async with TestServer(app) as upstream:
            await self.h.reap(True)
            self.h.launches["demo"] = {"url": str(upstream.make_url("/mcp"))}
            await self.h.initialize(self.b, self.params)
            self.assertEqual(self.h.listing("tools")["tools"], [{"name": "demo__echo"}])
            await self.h.reap(True)


class MigrationFailure(unittest.TestCase):
    def test_conflict_and_rollback(self):
        from unittest.mock import patch
        from config import save

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            a = root / ".claude.json"
            b = root / ".codex/config.toml"
            b.parent.mkdir()
            a.write_text('{"mcpServers":{"demo":{"command":"abc"}}}')
            b.write_text('[mcp_servers.demo]\ncommand="other"')
            with self.assertRaises(ValueError):
                migrate(root, root, Vault())
            self.assertFalse((root / "servers.json").exists())
            self.assertFalse(list(root.glob("*.before*")))
            b.write_text('[mcp_servers.demo]\ncommand="abc"')
            originals = (a.read_bytes(), b.read_bytes())

            def fail_second(path, data):
                if path == b:
                    raise OSError("fixture disk error")
                save(path, data)

            with (
                patch("migrate.save", side_effect=fail_second),
                self.assertRaises(OSError),
            ):
                migrate(root, root, Vault())
            self.assertEqual(originals, (a.read_bytes(), b.read_bytes()))
            self.assertFalse((root / "servers.json").exists())
