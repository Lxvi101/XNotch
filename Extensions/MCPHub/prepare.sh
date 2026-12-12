#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/Rust"
export MACOSX_DEPLOYMENT_TARGET=14.0
targets=()
for arch in ${=${ARCHITECTURES:-"arm64 x86_64"}}; do
    case $arch in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
    esac
    cargo build --locked --release --target "$target"
    targets+=("$target")
done
for name in xnotch-mcp xnotch-mcp-shim; do
    inputs=()
    for target in "${targets[@]}"; do inputs+=("target/$target/release/$name"); done
    out=../Resources/Hub/$name
    lipo -create "${inputs[@]}" -output "$out"
    identity=${CODE_SIGN_IDENTITY:--}
    if [[ "$identity" == "-" ]]; then
        codesign --force --sign - "$out"
    else
        codesign --force --options runtime --timestamp --sign "$identity" "$out"
    fi
done
