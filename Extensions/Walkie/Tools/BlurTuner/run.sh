#!/bin/zsh
# Walkie Blur Tuner: sliders over the real progressive blur.
# ./run.sh            the renderer this Mac picks (variable on macOS 27)
# ./run.sh stepped    the gaussian-ring fallback (or: faded)
set -e
here=${0:A:h}
out=${TMPDIR:-/tmp}/walkie-blur-tuner
swiftc -D DEBUG -O -o "$out" "$here/main.swift" "$here/../../Sources/Walkie/Views/ProgressiveBlur.swift"
pkill -f "$out" 2>/dev/null || true
WALKIE_BLUR=${1:-} nohup "$out" >/dev/null 2>&1 &
echo "Walkie Blur Tuner running ($out)"
