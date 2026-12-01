#!/bin/zsh
# Render every hero of a release: scripts/hero/render.sh 0.18.0
# Each shot is a folder in scripts/hero/shots/<version>/ with a device.json (XNotch on
# a MacBook's rebuilt macOS desktop, render_device.py) or a shot.json (flat cards on a
# canvas, render_hero.py). One Blender at a time: this Mac has 16 GB.
set -euo pipefail
ROOT=${0:A:h:h:h}
VERSION=${1:?usage: scripts/hero/render.sh <version>}
[[ -d "$ROOT/scripts/hero/desktop/node_modules" ]] \
    || (cd "$ROOT/scripts/hero/desktop" && npm install --ignore-scripts --no-audit --no-fund >/dev/null)
for SHOT in "$ROOT"/scripts/hero/shots/$VERSION/*(N/); do
    if [[ -f "$SHOT/device.json" ]]; then
        SCRIPT=render_device.py SPEC="$SHOT/device.json"
    elif [[ -f "$SHOT/shot.json" ]]; then
        SCRIPT=render_hero.py SPEC="$SHOT/shot.json"
    else
        continue
    fi
    echo "Rendering ${SHOT:t}"
    blender -b --factory-startup -P "$ROOT/scripts/hero/$SCRIPT" -- "$SPEC" 2>&1 | grep -E "render_hero|Error|Traceback" || true
done
