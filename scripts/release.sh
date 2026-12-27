#!/usr/bin/env bash
# Makes the download, dist/Glance.dmg: builds Glance, signs it for all Macs, has Apple notarize it and
# packs it. Needs uv, a "Developer ID Application" certificate and a notarytool Keychain profile:
#
#   NOTARY_PROFILE=<profile> ./scripts/release.sh
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN="${SIGN:-Developer ID Application}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
APP=dist/Glance.app
DMG=dist/Glance.dmg

if [ -z "$NOTARY_PROFILE" ]; then
    cat >&2 <<'HELP'
error: NOTARY_PROFILE is not set

Store your Apple notary credentials in the Keychain once, under any name:
    xcrun notarytool store-credentials <profile>
Then:
    NOTARY_PROFILE=<profile> ./scripts/release.sh
HELP
    exit 1
fi
command -v uvx >/dev/null || { echo "error: uvx not found; install uv (https://docs.astral.sh/uv) to pack the disk image" >&2; exit 1; }

require_clean_tree() {
    [ -z "$(git status --porcelain)" ] || { echo "error: commit first, so that the download matches a commit" >&2; exit 1; }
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
        echo "error: Apple refused $1; xcrun notarytool log <id> --keychain-profile <profile> says why" >&2
        exit 1
    }
}

SIGN="$SIGN" ./scripts/bundle_mac.sh
require_clean_tree
[ "$(git rev-parse HEAD)" = "$COMMIT" ] || { echo "error: the commit changed during the build" >&2; exit 1; }
WORK="$(mktemp -d "$PWD/dist/.release.XXXXXX")"

echo "==> Notarizing the app"
ditto -c -k --keepParent "$APP" "$WORK/Glance.zip"
notarize "$WORK/Glance.zip"
xcrun stapler staple "$APP"

echo "==> Packing the disk image"
# Made and checked aside, so that a disk image in dist/ is always one that passed.
STAGED="$WORK/Glance.dmg"
uvx dmgbuild==1.6.7 -s assets/dmg/settings.py -D app="$APP" Glance "$STAGED"
codesign --force --sign "$SIGN" --timestamp "$STAGED"

echo "==> Notarizing the disk image"
notarize "$STAGED"
xcrun stapler staple "$STAGED"

echo "==> Checking it as another Mac would"
spctl --assess --type open --context context:primary-signature --verbose "$STAGED"
xcrun stapler validate "$STAGED"
mkdir "$WORK/mount"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$WORK/mount" "$STAGED"
MOUNT="$WORK/mount"
codesign --verify --deep --strict "$MOUNT/Glance.app"
xcrun stapler validate "$MOUNT/Glance.app"
spctl --assess --type execute --verbose "$MOUNT/Glance.app"
hdiutil detach -quiet "$MOUNT"
MOUNT=

mv -f "$STAGED" "$DMG"
echo "OK: $DMG, version $(plutil -extract CFBundleShortVersionString raw assets/Info.plist), commit ${COMMIT:0:12}"
