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
    # The daemon reads server secrets from the login Keychain, whose items trust the
    # signing requirement of the binary that wrote them. An ad-hoc signature changes
    # with every build, so each update would ask for Keychain access again for every
    # server. Sign with a Developer ID and a fixed identifier so access survives updates.
    identity=${CODE_SIGN_IDENTITY:--}
    identifier=dev.levi.XNotch.MCP${${name#xnotch-mcp}:+.shim}
    if [[ "$identity" == "-" ]]; then
        echo "warning: ad-hoc signing $name; every rebuild will ask for Keychain access again." >&2
        echo "         Set CODE_SIGN_IDENTITY to your Developer ID Application identity." >&2
        codesign --force --identifier "$identifier" --sign - "$out"
    else
        codesign --force --options runtime --timestamp --identifier "$identifier" --sign "$identity" "$out"
    fi
done
