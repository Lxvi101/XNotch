#!/bin/zsh
# Prepare a signed release; --publish also pushes a tag and publishes on GitHub.
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
[[ $# == 0 || ( $# == 1 && $1 == --publish ) ]] || { echo 'usage: scripts/release.sh [--publish]' >&2; exit 2; }
VERSION=$(plutil -extract version raw -o - release.json)
REPOSITORY=$(plutil -extract repository raw -o - release.json)
ACCOUNT=$(plutil -extract sparkleKeyAccount raw -o - release.json)
PUBLIC_KEY=$(plutil -extract sparklePublicKey raw -o - release.json)
NOTES="$ROOT/releases/$VERSION.md"
[[ -f "$NOTES" ]] || { echo "Missing $NOTES" >&2; exit 1; }
if [[ "${1:-}" == --publish ]]; then
    # Signed but unnotarized apps are blocked by Gatekeeper on first launch.
    [[ -n "${NOTARY_PROFILE:-}" ]] || { echo 'Set NOTARY_PROFILE to publish; see RELEASING.md.' >&2; exit 1; }
    [[ -z $(git status --porcelain) ]] || { echo 'Commit all changes before publishing.' >&2; exit 1; }
    [[ $(gh repo view --json nameWithOwner --jq .nameWithOwner) == "$REPOSITORY" ]] || { echo 'Wrong origin repository.' >&2; exit 1; }
    [[ $(git rev-parse HEAD) == $(git ls-remote origin refs/heads/main | cut -f1) ]] || { echo 'Push main before publishing.' >&2; exit 1; }
    if gh release view "v$VERSION" --repo "$REPOSITORY" >/dev/null 2>&1; then
        echo "v$VERSION already exists; increment version and build in release.json." >&2
        exit 1
    fi
fi
scripts/build_app.sh
TOOLS="$ROOT/.build/artifacts/sparkle/Sparkle/bin"
[[ $("$TOOLS/generate_keys" --account "$ACCOUNT" -p) == "$PUBLIC_KEY" ]] || { echo 'Keychain public key differs from release.json.' >&2; exit 1; }
OUT="$ROOT/build/releases/$VERSION"
mkdir -p "$OUT"
ARCHIVE="$OUT/XNotch-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$ROOT/build/XNotch.app" "$ARCHIVE"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$ARCHIVE" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$ROOT/build/XNotch.app"
    ditto -c -k --sequesterRsrc --keepParent "$ROOT/build/XNotch.app" "$ARCHIVE"
fi
# The DMG is the first download; Sparkle keeps updating from the ZIP.
DMG="$OUT/XNotch-$VERSION.dmg"
STAGING="$OUT/dmg"
rm -rf "$STAGING" "$DMG"
mkdir -p "$STAGING"
ditto "$ROOT/build/XNotch.app" "$STAGING/XNotch.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname XNotch -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGING"
if [[ "${CODE_SIGN_IDENTITY:--}" != "-" ]]; then codesign --sign "$CODE_SIGN_IDENTITY" --timestamp "$DMG"; fi
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    spctl --assess --type execute --verbose "$ROOT/build/XNotch.app"
    spctl --assess --type open --context context:primary-signature --verbose "$DMG"
fi
# sign_update signs from a private copy of the key that generate_keys exports:
# generate_keys made the Keychain item and reads it without asking, while
# sign_update reading it can raise a Keychain prompt that hangs an unattended Mac.
KEY_DIR=$(mktemp -d)
trap 'rm -P -f "$KEY_DIR/key" 2>/dev/null; rm -rf "$KEY_DIR"' EXIT
"$TOOLS/generate_keys" --account "$ACCOUNT" -x "$KEY_DIR/key" >/dev/null
SIGNATURE=$("$TOOLS/sign_update" --ed-key-file "$KEY_DIR/key" -p "$ARCHIVE")
python3 scripts/make_appcast.py "$ARCHIVE" "$SIGNATURE" "$OUT/appcast.xml"
# GitHub shows the notes with their pictures from the release's tag.
python3 scripts/release_notes.py github "$VERSION" > "$OUT/notes.md"
"$TOOLS/sign_update" --ed-key-file "$KEY_DIR/key" "$OUT/appcast.xml"
SPARKLE_KEY_FILE="$KEY_DIR/key" python3 scripts/verify_release.py "$OUT"
rm -P -f "$KEY_DIR/key"
(cd "$OUT" && shasum -a 256 "XNotch-$VERSION.dmg" "XNotch-$VERSION.zip" appcast.xml > SHA256SUMS)
echo "Prepared $OUT"
if [[ "${1:-}" == --publish ]]; then
    COMMIT=$(git rev-parse HEAD)
    git tag -a "v$VERSION" -m "XNotch $VERSION" "$COMMIT"
    git push origin "v$VERSION"
    gh release create "v$VERSION" "$DMG" "$ARCHIVE" "$OUT/appcast.xml" "$OUT/SHA256SUMS" \
        --repo "$REPOSITORY" --verify-tag --latest --title "XNotch $VERSION" --notes-file "$OUT/notes.md"
fi
