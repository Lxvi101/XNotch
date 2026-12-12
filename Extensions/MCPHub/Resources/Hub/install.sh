#!/bin/zsh
set -euo pipefail
umask 077
cd "${0:A:h}"
root="$HOME/Library/Application Support/XNotch/mcp"
label=dev.levi.XNotch.MCP
plist="$HOME/Library/LaunchAgents/$label.plist"
if [[ ! -x ./xnotch-mcp || ! -x ./xnotch-mcp-shim ]]; then
    echo "Build MCP Hub first, or use the installer bundled with XNotch." >&2
    exit 1
fi
mkdir -p "$root" "${plist:h}"
chmod 700 "$root"
install -m 700 ./xnotch-mcp "$root/xnotch-mcp.new"
install -m 700 ./xnotch-mcp-shim "$root/xnotch-mcp-shim.new"
tmp=$(mktemp "$plist.XXXXXX")
trap 'rm -f "$tmp"' EXIT
plutil -create xml1 "$tmp"
plutil -insert Label -string "$label" "$tmp"
plutil -insert ProgramArguments -array "$tmp"
plutil -insert ProgramArguments.0 -string "$root/xnotch-mcp" "$tmp"
plutil -insert ProgramArguments.1 -string daemon "$tmp"
plutil -insert EnvironmentVariables -dictionary "$tmp"
plutil -insert EnvironmentVariables.PATH -string "$PATH" "$tmp"
plutil -insert RunAtLoad -bool true "$tmp"
plutil -insert KeepAlive -bool true "$tmp"
plutil -insert ThrottleInterval -integer 10 "$tmp"
plutil -insert StandardErrorPath -string "$root/errors.log" "$tmp"
plutil -lint "$tmp"
launchctl bootout "gui/$UID/$label" 2>/dev/null || true
# bootout returns before the old job is gone; bootstrapping too early fails with
# "Bootstrap failed: 5" and leaves the hub stopped.
for _ in {1..50}; do launchctl print "gui/$UID/$label" >/dev/null 2>&1 || break; sleep 0.1; done
mv "$root/xnotch-mcp.new" "$root/xnotch-mcp"
mv "$root/xnotch-mcp-shim.new" "$root/xnotch-mcp-shim"
mv "$tmp" "$plist"
for attempt in 1 2 3; do
    launchctl bootstrap "gui/$UID" "$plist" && break
    (( attempt == 3 )) && { echo "Could not start the hub; run: launchctl bootstrap gui/$UID '$plist'" >&2; exit 1; }
    sleep 1
done
