#!/bin/zsh
set -euo pipefail
umask 077
cd "${0:A:h}"
root="$HOME/Library/Application Support/XNotch/mcp"
label=dev.levi.XNotch.MCP
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$root" "${plist:h}"
chmod 700 "$root"
python3.12 -m venv "$root/env"
"$root/env/bin/python" -m pip install -r requirements.txt
clang -Os shim.c -o "$root/xnotch-mcp"
clang -Os -dynamiclib -fblocks -framework Security -Wno-deprecated-declarations native.c -o "$root/native.dylib"
cp *.py "$root/"
"$root/env/bin/python" - "$root" "$plist" "$label" <<'PY'
import os,plistlib,sys
root,path,label=sys.argv[1:]
with open(path,'wb') as f:
    plistlib.dump(dict(Label=label,ProgramArguments=[root+'/env/bin/python',root+'/daemon.py'],
                       EnvironmentVariables=dict(PATH=os.environ['PATH']),RunAtLoad=True,
                       KeepAlive=True,ThrottleInterval=10,StandardErrorPath=root+'/errors.log'),f)
PY
launchctl bootout "gui/$UID/$label" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$plist"
