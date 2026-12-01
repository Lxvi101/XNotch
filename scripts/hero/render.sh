#!/bin/zsh
# Render every hero shot of a release: scripts/hero/render.sh 0.18.0
# One Blender at a time (this Mac has 16 GB). Shots live in scripts/hero/shots/<version>/<name>/shot.json.
set -euo pipefail
ROOT=${0:A:h:h:h}
VERSION=${1:?usage: scripts/hero/render.sh <version>}
for SHOT in "$ROOT"/scripts/hero/shots/$VERSION/*/shot.json(N); do
    echo "Rendering ${SHOT:h:t}"
    blender -b --factory-startup -P "$ROOT/scripts/hero/render_hero.py" -- "$SHOT" 2>&1 | grep -E "render_hero|Error|Traceback" || true
done
