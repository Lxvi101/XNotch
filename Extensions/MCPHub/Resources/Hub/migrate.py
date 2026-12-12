"""Explicit, single-use migration. No config access on import or daemon startup."""

import json
import os
import re
import sys
import uuid
from datetime import datetime
from pathlib import Path

import tomlkit

from config import ROOT, Keychain, save


def normalize(name, entry):
    entry = dict(entry)
    enabled = entry.pop("enabled", True) and not entry.pop("disabled", False)
    kind = entry.pop("type", None)
    if kind not in (None, "stdio", "http"):
        raise ValueError(f"{name}: unsupported transport")
    if "http_headers" in entry:
        entry["headers"] = entry.pop("http_headers")
    allowed = {
        "command",
        "args",
        "env",
        "cwd",
        "url",
        "headers",
        "bearer_token_env_var",
        "env_http_headers",
        "env_vars",
    }
    if set(entry) - allowed:
        raise ValueError(f"{name}: unsupported options {sorted(set(entry) - allowed)}")
    if bool(entry.get("url")) == bool(entry.get("command")):
        raise ValueError(f"{name}: expected one command or URL")
    idle = 300 if name in ("disko", "dokploy") or "url" in entry else 0
    args = entry.get("args", [])
    if Path(entry.get("command", "")).name in ("mcp-lazy", "mcp-lazy.mjs") or (
        args and Path(args[0]).name == "mcp-lazy.mjs"
    ):
        sep = args.index("--")
        if "--idle" in args[:sep]:
            idle = int(args[args.index("--idle") + 1])
        entry.update(command=args[sep + 1], args=args[sep + 2 :])
    # Resolve explicitly named environment values at import. launchd does not
    # inherit the interactive shell that started Claude or Codex.
    for key in entry.pop("env_vars", []):
        entry.setdefault("env", {})[key] = os.environ[key]
    for key, source in entry.pop("env_http_headers", {}).items():
        entry.setdefault("headers", {})[key] = os.environ[source]
    if source := entry.pop("bearer_token_env_var", None):
        entry.setdefault("headers", {})["Authorization"] = (
            "Bearer " + os.environ[source]
        )
    return entry, dict(
        enabled=enabled,
        shared=name != "slay" and (name in ("disko", "dokploy") or "url" in entry),
        always=name == "slay",
        idle=0 if name == "slay" else idle,
    )


def migrate(home, root, vault):
    claude, codex = home / ".claude.json", home / ".codex/config.toml"
    registry = root / "servers.json"
    if registry.exists() or any(p.is_symlink() for p in (claude, codex)):
        raise ValueError(
            "Existing registry or linked client config. Refusing to overwrite."
        )
    originals = {p: p.read_bytes() for p in (claude, codex)}
    a = json.loads(originals[claude])
    b = tomlkit.parse(originals[codex].decode())
    servers = {}
    launches = {}
    definitions = {}

    def add(entries, project=None):
        for name, entry in entries.items():
            if (
                not re.fullmatch(r"[a-zA-Z0-9_-]+", name)
                or "__" in name
                or name == "xnotch"
            ):
                raise ValueError(f"Unsupported or reserved name {name}")
            launch, options = normalize(name, entry)
            if name in servers:
                if launches[name] != launch or definitions[name] != options:
                    raise ValueError(
                        f"Conflicting definitions for {name}. Rename one before importing."
                    )
                continue
            # A global endpoint must not silently run project-specific commands everywhere.
            definitions[name] = options.copy()
            if project is not None:
                options.update(enabled=False, project=project)
            launches[name] = launch
            servers[name] = options

    add(a.get("mcpServers", {}))
    add(b.get("mcp_servers", {}).unwrap() if "mcp_servers" in b else {})
    for path, project in a.get("projects", {}).items():
        add(project.pop("mcpServers", {}), path)
    if not servers:
        raise ValueError("No servers to import")
    single = {"xnotch": {"command": str(root / "xnotch-mcp")}}
    a["mcpServers"] = single
    b["mcp_servers"] = single
    outputs = {claude: json.dumps(a, indent=2) + "\n", codex: tomlkit.dumps(b)}
    tomlkit.parse(outputs[codex])
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    for p, data in originals.items():
        with p.with_name(p.name + ".before-xnotch-" + stamp).open("xb") as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(data)
    for name, launch in launches.items():
        account = uuid.uuid4().hex
        vault.put(account, launch)
        servers[name]["keychain"] = account
    if any(p.read_bytes() != data for p, data in originals.items()):
        raise RuntimeError("Configuration changed during migration")
    save(registry, json.dumps(servers, indent=2))
    changed = []
    try:
        for p, data in outputs.items():
            save(p, data)
            changed.append(p)
    except Exception:
        for p in changed:
            save(p, originals[p].decode())
        registry.unlink()
        raise
    return servers


if __name__ == "__main__":
    os.umask(0o077)
    if sys.argv[1:] != ["--apply"]:
        sys.exit("Pass --apply to back up and replace both client configurations.")
    for name, opts in migrate(Path.home(), ROOT, Keychain()).items():
        print(name, "enabled" if opts["enabled"] else "disabled")
