# MCP Hub and Lock-in (draft)

MCP Hub gives Claude Code and Codex a single local MCP endpoint. An opt-in
LaunchAgent owns the sessions independently of the XNotch window. The Swift
extension is a dashboard and approval surface. Turning off the extension
leaves the agent running. Approval requests expire denied after 60 seconds.

## Install from a checkout

Requires macOS 14+, Xcode command line tools and Python 3.12 on PATH.
Run these commands as the logged-in user from the repository root.

```sh
zsh Extensions/MCPHub/Resources/Hub/install.sh
```

The installer creates a private virtual environment, installs pinned packages,
builds the native relay and pressure/Keychain bridge, and registers
`~/Library/LaunchAgents/dev.levi.XNotch.MCP.plist`. Re-run it for upgrades.
The same installer is included in the extension. Enable MCP Hub under
Settings → Extensions and use **Reveal installer** to find it.

## Migrate once

Close Claude Code and Codex before migrating. Review project-only servers and
keep the backup files private. Both client configs must already exist.
Run the importer yourself from a shell containing any referenced environment
variables. Then restart the agent so it loads the new registry.

```sh
root="$HOME/Library/Application Support/XNotch/mcp"
"$root/env/bin/python" "$root/migrate.py" --apply
launchctl kickstart -k "gui/$UID/dev.levi.XNotch.MCP"
```

The importer backs up `~/.claude.json` and `~/.codex/config.toml` beside each
original with a `.before-xnotch-<timestamp>` suffix. **Backups contain the
original plaintext credentials.** It unwraps mcp-lazy commands, deduplicates
identical definitions and writes launch settings, including arguments,
environment and headers, to the login Keychain. It replaces both MCP tables
with one `xnotch` entry using the native stdio relay. Project-specific entries
start disabled. Enabling one exposes it to **all** hub clients. This draft
has no per-project access control. Review the project and command first.

Existing registries, symlinked files, incompatible same-name definitions,
unsupported options and transports fail closed. Resolve conflicts in a copy
before trying again. File replacement is atomic per file. A failed second
write triggers rollback of the first. After a crash, inspect both backups
before restarting clients. Unused Keychain entries can remain after failure.

## Operate

Open MCP in the notch. The badge counts running servers. Each menu provides
a one-hour pause and per-tool On, Ask, Off for 1 hour and Off policies.
The approval shows the client, server and tool, without arguments. Client
names are self-reported. Use this with trusted local clients and servers.
A process with your user account's filesystem access can also access the hub.

Under `~/Library/Application Support/XNotch/mcp`:

- `servers.json` maps server names to a Keychain account, enabled flag,
  sharing mode (`shared`), always-on flag (`always`) and idle seconds
  (`idle`, 0 disables timed shutdown). Stop the agent before manual edits.
  Disko, Dokploy and HTTP endpoints share sessions. Slay stays running per
  connected client. Other commands get separate sessions. A cold discovery
  starts each enabled server to learn all list pages. Subsequent sessions
  reuse a seven-day cache invalidated by launch settings or file changes.
  Tool names look like `disko__search`. Tool schemas, resource metadata and
  server instructions are cached locally. Avoid secrets in that metadata.
- `hub.sock` accepts newline-delimited JSON-RPC through `xnotch-mcp`.
  For Streamable HTTP use `http://127.0.0.1:48721/mcp` with the bearer
  value from `client.token`. Keep the returned Mcp-Session-Id for calls,
  GET event streaming and DELETE. Inactive HTTP sessions without a stream
  expire after an hour. Browser origins are refused. The local dashboard
  uses a separate `admin.token`. These local tokens are owner-only files.
- `usage.sqlite` stores calls and audit events without tool arguments or
  result bodies. There is no automatic retention limit yet. `errors.log`
  holds daemon errors. To inspect status use
  `launchctl print "gui/$UID/dev.levi.XNotch.MCP"`.
- The pool defaults to 16 instances. Set XNOTCH_MAX_INSTANCES in the
  LaunchAgent environment to change it. Capacity eviction and memory
  pressure can discard idle session state. Always-on or busy instances
  are excluded. Server RSS and CPU are direct child samples only.

## Lock-in

The flame button requests idle shared server cleanup, prevents idle sleep
and shows the overlay. Settings lets you opt into normal quit requests for
Google Drive and comma-separated app bundle IDs. Save work first. Confirmed
exits are recorded for background relaunch on exit or next activation.
Review changes in Settings. Apps can refuse or delay quitting. Relaunch
cannot restore unsaved documents, helper state or a previous MCP session.
The main benefit is reclaiming memory. No CPU priority changes, forced Drive
helper termination or simulator shutdown are included.

With Screen Recording already authorized, one screenshot per display feeds
the transient Metal refraction effect in memory. Without access the wave
uses glow and particles. Reduce Motion or the static option skips capture
and animation. The persistent border uses composited noise strips.

## Roll back

Quit clients and end Lock-in. Unregister the LaunchAgent, then restore both
matching timestamped backups before starting either client again.

```sh
launchctl bootout "gui/$UID/dev.levi.XNotch.MCP"
```

Move the plist out of LaunchAgents to prevent startup at login. After
verifying the restored configs, remove the hub directory and its
`dev.levi.XNotch.MCP` login Keychain entries if no longer needed.

## Fixture tests

From Extensions/MCPHub, with dependencies from Resources/Hub/requirements.txt
installed in a test virtual environment, run

```sh
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=Resources/Hub python -m unittest discover -s Tests -v
swift build
```

Tests create temporary client configs and an in-memory credential store.
They use synthetic subprocesses and a loopback HTTP server. They never
migrate live client settings. The hub supports tools, prompts and resources.
Upstream sampling, roots, elicitation, OAuth flows, legacy SSE endpoints
and general bidirectional request forwarding are outside this draft.

## Visual checks

The dashboard uses synthetic server and approval data. The wave and fire
frames use a test grid with the production Metal shader and border layers.
These are fixture renders. Live desktop capture requires Screen Recording.

![Notch page with an approval request](Docs/dashboard.png)

![Shockwave refraction on a test grid](Docs/wave.jpg)

![Settled border on a test grid](Docs/fire.jpg)
