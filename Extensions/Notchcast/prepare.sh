#!/bin/zsh
# Build the Notchcast commit named in notchcast.pin into Resources/Notchcast.app, signed like XNotch.
# scripts/build_extension.sh runs this first; it does nothing when that commit is already there.
#
# NOTCHCAST_SOURCE=<checkout>  build a local checkout as it is, instead of the pinned commit
# ARCHITECTURES="arm64 x86_64" (default) and CODE_SIGN_IDENTITY, as for scripts/build_app.sh
set -euo pipefail

PKG=${0:A:h}
WORK="$PKG/.build/notchcast"
APP="$PKG/Resources/Notchcast.app"
pin() { sed -n "s/^$1=//p" "$PKG/notchcast.pin" }

if [[ -n "${NOTCHCAST_SOURCE:-}" ]]; then
    SRC=${NOTCHCAST_SOURCE:A}
    COMMIT=$(git -C "$SRC" rev-parse HEAD)
    [[ -z $(git -C "$SRC" status --porcelain) ]] || COMMIT="$COMMIT-dirty"
else
    SRC="$WORK/src"
    if [[ ! -d "$SRC/.git" ]]; then
        git clone --quiet --filter=blob:none "$(pin repository)" "$SRC"
    fi
    git -C "$SRC" fetch --quiet origin
    COMMIT=$(git -C "$SRC" rev-parse "$(pin commit)^{commit}")
fi

ARCHS=${ARCHITECTURES:-"arm64 x86_64"}
STAMP="$COMMIT ${ARCHS// /+}"
BUILT_ALREADY=0
if [[ -f "$APP/Contents/Info.plist" && "$COMMIT" != *-dirty ]] \
    && [[ $(/usr/libexec/PlistBuddy -c "Print :NotchcastBuildStamp" "$APP/Contents/Info.plist" 2>/dev/null) == "$STAMP" ]]; then
    BUILT_ALREADY=1
fi

# The same identity XNotch signs with, so Notchcast keeps its permissions across updates.
TIMESTAMP=(--timestamp)
if [[ -z "${CODE_SIGN_IDENTITY:-}" ]]; then
    CODE_SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
    CODE_SIGN_IDENTITY=${CODE_SIGN_IDENTITY:--}
    TIMESTAMP=(--timestamp=none)
fi

# Whether every binary is signed by this identity, with a secure timestamp when
# a release asks for one: a copy built locally (no timestamp, so it builds
# offline) must not ship in a release, or notarization rejects it.
signed_as_wanted() {
    local item
    for item in "$APP/Contents/Helpers/"*(N) "$APP"; do
        local info=$(codesign -dvv "$item" 2>&1) || return 1
        if [[ "$CODE_SIGN_IDENTITY" != "-" ]]; then
            [[ "$info" == *"Authority=$CODE_SIGN_IDENTITY"* ]] || return 1
            if [[ "${TIMESTAMP[1]}" == --timestamp ]]; then [[ "$info" == *$'\nTimestamp='* ]] || return 1; fi
        fi
    done
}

if (( BUILT_ALREADY )); then
    signed_as_wanted && exit 0
    echo "Re-signing Notchcast ${COMMIT:0:12} for this build…" >&2
    rm -rf "$APP.new"
    ditto "$APP" "$APP.new"
else
    if [[ -z "${NOTCHCAST_SOURCE:-}" ]]; then
        git -C "$SRC" checkout --quiet --detach "$COMMIT"
    fi
    echo "Building Notchcast ${COMMIT:0:12} for $ARCHS…" >&2
    (cd "$SRC" && xcodegen generate --quiet)
    xcodebuild -project "$SRC/Notchcast.xcodeproj" -scheme Notchcast -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$WORK/derived" \
        ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- -jobs 4 -quiet build >&2

    BUILT="$WORK/derived/Build/Products/Release/Notchcast.app"
    rm -rf "$APP.new"
    ditto "$BUILT" "$APP.new"
    PLIST="$APP.new/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :NotchcastSourceCommit" "$PLIST" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :NotchcastSourceCommit string $COMMIT" "$PLIST"
    /usr/libexec/PlistBuddy -c "Delete :NotchcastBuildStamp" "$PLIST" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :NotchcastBuildStamp string $STAMP" "$PLIST"
fi

SIGN=(codesign --force --sign "$CODE_SIGN_IDENTITY" --preserve-metadata=entitlements)
if [[ "$CODE_SIGN_IDENTITY" != "-" ]]; then SIGN+=(--options runtime "${TIMESTAMP[@]}"); fi
# Inside out, never --deep: each helper keeps its own entitlements.
for HELPER in "$APP.new/Contents/Helpers/"*(N); do "${SIGN[@]}" "$HELPER" >/dev/null; done
"${SIGN[@]}" "$APP.new" >/dev/null
codesign --verify --deep --strict "$APP.new"

rm -rf "$APP"
mv "$APP.new" "$APP"
cp "$SRC/LICENSE" "$PKG/Resources/Notchcast-LICENSE.txt"
cp "$SRC/NOTICE.md" "$PKG/Resources/Notchcast-NOTICE.md"
echo "$APP" >&2
