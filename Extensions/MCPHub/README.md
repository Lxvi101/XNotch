# MCP Hub and Lock-in (draft)

MCP Hub gives Claude Code and Codex a single local MCP endpoint. An opt-in
LaunchAgent owns the sessions independently of the XNotch window. The Swift
extension is a dashboard and approval surface. Turning off the extension
leaves the agent running. Approval requests expire denied after 60 seconds.

## Install

In XNotch on macOS 14+, enable MCP Hub under Settings → Extensions.
Choose **Reveal installer** and run the bundled `install.sh` with zsh as
the logged-in user. It copies the Rust executable and lightweight relay
into Application Support and registers
`~/Library/LaunchAgents/dev.levi.XNotch.MCP.plist`. No Python environment
or compiler is required for the packaged app. Re-run it for upgrades.

To build from source, install Rust with rustup and Xcode command line tools.
From the repository root run

```sh
rustup target add aarch64-apple-darwin x86_64-apple-darwin
CODE_SIGN_IDENTITY='Developer ID Application: Levi Dan Berger (59UPSTU6WZ)' Extensions/MCPHub/prepare.sh
zsh Extensions/MCPHub/Resources/Hub/install.sh
```

Sign with the Developer ID. Keychain items trust the signing requirement of
the binary that created them. An ad-hoc signature changes with every build,
so an ad-hoc daemon stalls at start on one Keychain prompt per server after
each update. `prepare.sh` gives both binaries fixed identifiers
(`dev.levi.XNotch.MCP`, `dev.levi.XNotch.MCP.shim`), so a Developer ID build
keeps access across updates. Items written by an earlier ad-hoc build need one
re-import with the signed binary.

Installing restarts the daemon. Agent sessions connected through the relay
lose their MCP connection and need a restart; the relay doesn't reconnect.

## Migrate once

Close Claude Code and Codex before migrating. Review project-only servers and
keep the backup files private. Both client configs must already exist.
Run the importer yourself from a shell containing any referenced environment
variables. Then restart the agent so it loads the new registry.

```sh
root="$HOME/Library/Application Support/XNotch/mcp"
"$root/xnotch-mcp" migrate --apply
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
- `hub.sock` accepts newline-delimited JSON-RPC through `xnotch-mcp-shim`.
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

Use **Lock in** in the notch. The changes menu lists actions and shows
the change in system-wide RAM usage since activation. The app samples
nonpurgeable internal memory, wired memory and compressed pages at entry
and again after 3, 10 and 20 seconds. Other processes affect the result.

- The hub trims idle servers, excludes always-on and busy instances, and
  caps idle limits at 20 seconds. On exit it restores normal timeouts and
  restarts trimmed instances for connected clients when capacity allows.
  A 15-second lease expires if XNotch stops renewing it. Restarting a
  server cannot restore its internal session state.
- Lock-in prevents idle sleep and checks booted iOS simulators for process
  command lines referencing their UDIDs. Only successful shutdowns are
  journaled for reboot. A runner that never exposes its device ID can be
  missed. Disable simulator cleanup in Settings if that applies.
- Save work first. Apps listed for quit receive a normal quit request.
  Confirmed exits are recorded for background relaunch. Apps can veto or
  delay quitting. Relaunch cannot recover unsaved state. Google Drive is
  opt-in and escalates after normal quit through TERM, INT and KILL at
  five-second intervals for remaining user processes in its app bundle.
  Finish syncing before enabling it.
- The separate freeze list pauses each selected regular app's main
  process. Only your non-Apple apps in /Applications and ~/Applications
  qualify. The extension verifies UID, executable path, PID and start time
  before resuming. Paused apps retain their RAM. No priority changes.
  On a crash, reopen XNotch with the extension enabled to run recovery.

Entering Lock-in plays one sequence of about 2.8 seconds on each display.
A shockwave leaves the notch and warps the desktop like a pressure wave.
Content bulges outward ahead of the front and is pulled in behind it, then
springs back. A wide band around the front goes soft and doubled, with its
colour channels split. A thin iridescent rim and a green trail ride on it.
When it reaches the nearest edge, an Aurora glow bursts in along the
screen edges, holds briefly and dissolves. Then each overlay window
closes, and its Metal view and SwiftUI timeline stop. Nothing draws while
Lock-in stays on, so the notch is the only indicator: its closed wings show
**Agents · N**, the number of connected agent sessions (and how many called a
tool in the last 30 seconds), for as long as Lock-in lasts. A setting turns
this off. Ending Lock-in plays no effect.

The first animated activation explains the optional Screen Recording
permission. A single still per display feeds the wave's refraction and is
discarded with the window. Without access there is nothing to warp, so
the wave draws only its rim, trail and specks. The still's brightness sets how saturated the colours get; without
a still, the system appearance does. With Reduce Motion the edge glow only
fades in and out, without capture or a wave.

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

From Extensions/MCPHub run

```sh
cargo test --manifest-path Rust/Cargo.toml --locked
swift test
```

Tests use temporary configs, an in-memory credential store, a synthetic
subprocess and a loopback HTTP server. The simulator tests inject a fake
command runner. No real migration or simulator operation is needed.
Upstream sampling, roots, elicitation, OAuth flows, legacy SSE endpoints
and general bidirectional request forwarding are outside this draft.

## Visual checks

Fixture sequences at 60 fps over a [dark desktop](Docs/sequence-dark.mp4)
and a [light desktop](Docs/sequence-light.mp4). They use the production
wave renderer and the pinned Aurora shader through SwiftUI, rendered
offscreen over synthetic desktops. They are not screen recordings.

The colours are sRGB samples from Jakub Antalik's distortion-waves video.
Per hue, each is the median of the pixels between the 95th and 99th chroma
percentile. The rim colours come from the upload pill (4.0–6.2 s) and the
green from the card wave (7.9–9.3 s). Partly transparent pastels turn
white over light desktops and grey over dark ones, so the edge glow gains
chroma on both, and more over dark desktops.

![Notch page with an approval request](Docs/dashboard.png)

![The wave over a dark desktop](Docs/wave.jpg)

![Aurora bursting in as the wave reaches the edges](Docs/intro.jpg)
