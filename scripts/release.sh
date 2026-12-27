#!/usr/bin/env bash
# Makes the download, dist/Glance.dmg: builds Glance, signs it for all Macs, has Apple notarize it and
# packs it. Needs uv, a "Developer ID Application" certificate and a notarytool Keychain profile:
#
#   NOTARY_PROFILE="example-notary" ./scripts/release.sh
#
# Everything happens to a copy of its own, which no other build can touch; dist/ changes only at the end,
# once Apple has accepted both the app and the disk image and both have been checked.
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN="${SIGN:-Developer ID Application}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ -z "$NOTARY_PROFILE" ]; then
    cat >&2 <<'HELP'
error: NOTARY_PROFILE is not set

Store your Apple notary credentials in the Keychain once, under any name:
    xcrun notarytool store-credentials "example-notary"
Then:
    NOTARY_PROFILE="example-notary" ./scripts/release.sh
HELP
    exit 1
fi
command -v uvx >/dev/null || { echo "error: uvx not found; install uv (https://docs.astral.sh/uv) to pack the disk image" >&2; exit 1; }

require_clean_tree() {
    # On a line of its own, so that a git that fails ends the release instead of passing for a clean tree.
    local git_status
    git_status="$(git status --porcelain)"
    [ -z "$git_status" ] || { echo "error: commit first, so that the download matches a commit" >&2; exit 1; }
}
require_clean_tree
COMMIT="$(git rev-parse HEAD)"

WORK=
MOUNT=
cleanup() {
    [ -z "$MOUNT" ] || hdiutil detach -quiet "$MOUNT" || hdiutil detach -quiet -force "$MOUNT" || true
    [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Apple may answer "Invalid" with exit code 0, so the answer itself counts.
notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$WORK/notary.txt"
    grep -q '^ *status: Accepted' "$WORK/notary.txt" || {
        echo "error: Apple refused $1. This says why:" >&2
        echo "    xcrun notarytool log $(awk '$1 == "id:" { print $2; exit }' "$WORK/notary.txt") --keychain-profile \"$NOTARY_PROFILE\"" >&2
        exit 1
    }
}

mkdir -p dist
WORK="$(mktemp -d "$PWD/dist/.release.XXXXXX")"
APP="$WORK/Glance.app"
DMG="$WORK/Glance.dmg"

SIGN="$SIGN" OUT_APP="$APP" ./scripts/bundle_mac.sh
require_clean_tree
[ "$(git rev-parse HEAD)" = "$COMMIT" ] || { echo "error: the commit changed during the build" >&2; exit 1; }

echo "==> Notarizing the app"
ditto -c -k --keepParent "$APP" "$WORK/Glance.zip"
notarize "$WORK/Glance.zip"
xcrun stapler staple "$APP"

echo "==> Packing the disk image"
uvx dmgbuild==1.6.7 -s assets/dmg/settings.py -D app="$APP" Glance "$DMG"
codesign --force --sign "$SIGN" --timestamp "$DMG"

echo "==> Notarizing the disk image"
notarize "$DMG"
xcrun stapler staple "$DMG"

echo "==> Checking it as another Mac would"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
xcrun stapler validate "$DMG"
mkdir "$WORK/mount"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$WORK/mount" "$DMG"
MOUNT="$WORK/mount"
codesign --verify --deep --strict "$MOUNT/Glance.app"
xcrun stapler validate "$MOUNT/Glance.app"
spctl --assess --type execute --verbose "$MOUNT/Glance.app"
hdiutil detach -quiet "$MOUNT"
MOUNT=

echo "==> Replacing dist/Glance.app and dist/Glance.dmg"
# In turn with scripts/bundle_mac.sh, so that the app, the bare binary and the disk image are of one build.
lockf -k build/.bundle.lock bash -euo pipefail -c '
    codesign --verify --deep --strict "$1/Glance.app"
    xcrun stapler validate "$1/Glance.app"
    swift scripts/replace.swift "$1/Glance.app" dist/Glance.app
    mv -f "$1/Glance" build/Glance
    mv -f "$1/Glance.dmg" dist/Glance.dmg
' publish "$WORK"
echo "OK: dist/Glance.dmg, version $(plutil -extract CFBundleShortVersionString raw dist/Glance.app/Contents/Info.plist), commit ${COMMIT:0:12}"
