#!/usr/bin/env bash
# Builds dist/Glance.app: a release binary, a drawn icon and a signature.
#
# macOS remembers the camera permission by signature, so the app is signed with the first "Apple
# Development" certificate on this Mac. Without one it is signed ad hoc, and macOS may ask again after a
# rebuild. SIGN=<name> requires another certificate, as scripts/release.sh does.
set -euo pipefail
cd "$(dirname "$0")/.."

BLOOD="$(command -v blood || echo "$HOME/.blood/bin/blood")"
[ -x "$BLOOD" ] || { echo "error: blood not found; install it or put it on PATH" >&2; exit 1; }

identity="$(security find-identity -v -p codesigning |
    awk -v name="\"${SIGN:-Apple Development}" 'index($0, name) && !found { print $2; found = 1 }')"
stamp=--timestamp=none
if [ -n "${SIGN:-}" ]; then
    [ -n "$identity" ] || { echo "error: no certificate \"$SIGN\" on this Mac" >&2; exit 1; }
    stamp=--timestamp
fi

APP=dist/Glance.app
mkdir -p build dist

# Each run works in directories of its own, so that two at once cannot mix, and removes only those.
# The app is staged in dist/, because only on the same disk can it trade places with the old one.
BUILD_TMP=
STAGE_DIR=
cleanup() {
    [ -z "$BUILD_TMP" ] || rm -rf "$BUILD_TMP"
    [ -z "$STAGE_DIR" ] || rm -rf "$STAGE_DIR"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
BUILD_TMP="$(mktemp -d "$PWD/build/.bundle.XXXXXX")"
STAGE_DIR="$(mktemp -d "$PWD/dist/.Glance.staging.XXXXXX")"

echo "==> Building"
# Blood drops a build when another of the same source starts, so runs take turns here. The lock goes with
# the process that holds it; only its empty file stays.
lockf -k build/.bundle.lock "$BLOOD" build glance.main --release -o "$BUILD_TMP/Glance"

echo "==> Drawing the icon"
mkdir "$BUILD_TMP/Glance.iconset"
cat > "$BUILD_TMP/icon.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let tau = 2 * CGFloat.pi

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [
        CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, alpha,
    ])!
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

// A superellipse, so the corners bend continuously like Apple's.
func squircle(_ r: CGRect) -> CGPath {
    let path = CGMutablePath()
    let n: CGFloat = 5
    for i in 0..<720 {
        let t = CGFloat(i) / 720 * tau
        let (c, s) = (cos(t), sin(t))
        let p = CGPoint(x: r.midX + r.width / 2 * copysign(pow(abs(c), 2 / n), c),
                        y: r.midY + r.height / 2 * copysign(pow(abs(s), 2 / n), s))
        i == 0 ? path.move(to: p) : path.addLine(to: p)
    }
    path.closeSubpath()
    return path
}

func disc(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }

// Shadows ignore the context's scale, so they take it as `k`.
func draw(_ ctx: CGContext, _ k: CGFloat) {
    let mid = CGPoint(x: 512, y: 512)
    let body = squircle(CGRect(x: 100, y: 100, width: 824, height: 824))

    func clipped(_ path: CGPath, _ paint: () -> Void) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        paint()
        ctx.restoreGState()
    }
    func fall(_ g: CGGradient, from: CGFloat, to: CGFloat) {
        ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: from), end: CGPoint(x: 512, y: to), options: [])
    }
    func glow(_ g: CGGradient, _ at: CGPoint, _ r: CGFloat) {
        ctx.drawRadialGradient(g, startCenter: at, startRadius: 0, endCenter: at, endRadius: r, options: [])
    }

    // Obsidian body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * k), blur: 28 * k, color: rgb(0x000000, 0.45))
    ctx.addPath(body)
    ctx.setFillColor(rgb(0x14161A))
    ctx.fillPath()
    ctx.restoreGState()
    clipped(body) {
        fall(gradient([(0, rgb(0x34383F)), (0.55, rgb(0x191B20)), (1, rgb(0x0B0C0F))]), from: 924, to: 100)
        glow(gradient([(0, rgb(0xFFFFFF, 0.10)), (1, rgb(0xFFFFFF, 0))]), CGPoint(x: 380, y: 900), 520)
    }
    clipped(body.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 1)) {
        fall(gradient([(0, rgb(0xFFFFFF, 0.42)), (0.5, rgb(0xFFFFFF, 0.08)), (1, rgb(0xFFFFFF, 0.04))]), from: 924, to: 100)
    }

    // Machined ring.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16 * k), blur: 44 * k, color: rgb(0x000000, 0.7))
    ctx.setFillColor(rgb(0x202329))
    ctx.fillEllipse(in: disc(mid, 292))
    ctx.restoreGState()
    clipped(CGPath(ellipseIn: disc(mid, 292), transform: nil)) {
        fall(gradient([(0, rgb(0xF2F4F7)), (0.35, rgb(0x8B9099)), (0.7, rgb(0x3A3E46)), (1, rgb(0x767B85))]), from: 804, to: 220)
    }
    clipped(CGPath(ellipseIn: disc(mid, 270), transform: nil)) {
        fall(gradient([(0, rgb(0x0A0B0D)), (1, rgb(0x24272D))]), from: 782, to: 242)
    }

    // Coated glass: near black, with colour gathering at its edge.
    let glass = CGPath(ellipseIn: disc(mid, 238), transform: nil)
    clipped(glass) {
        ctx.setFillColor(rgb(0x07080B))
        ctx.fill(disc(mid, 238))
        glow(gradient([(0, rgb(0x5B6CFF, 0.62)), (1, rgb(0x5B6CFF, 0))]), CGPoint(x: 640, y: 372), 290)
        glow(gradient([(0, rgb(0xC45CFF, 0.40)), (1, rgb(0xC45CFF, 0))]), CGPoint(x: 700, y: 560), 220)
        glow(gradient([(0, rgb(0x2FD6D0, 0.42)), (1, rgb(0x2FD6D0, 0))]), CGPoint(x: 430, y: 320), 230)
        glow(gradient([(0, rgb(0xFFB25C, 0.38)), (1, rgb(0xFFB25C, 0))]), CGPoint(x: 330, y: 610), 200)
    }
    ctx.setLineWidth(3)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.14))
    ctx.strokeEllipse(in: disc(mid, 236))

    // Inner element and iris.
    clipped(CGPath(ellipseIn: disc(mid, 150), transform: nil)) {
        fall(gradient([(0, rgb(0x0A0B10, 0.92)), (1, rgb(0x1B1E2B, 0.72))]), from: 662, to: 362)
    }
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.12))
    ctx.strokeEllipse(in: disc(mid, 150))
    glow(gradient([(0, rgb(0x000000)), (0.82, rgb(0x020204)), (1, rgb(0x020204, 0))]), mid, 88)

    // Window light across the top of the glass, and one bright point.
    let shine = CGMutablePath()
    shine.addEllipse(in: disc(mid, 222))
    let cut = CGPath(ellipseIn: disc(CGPoint(x: 548, y: 430), 262), transform: nil)
    clipped(shine.subtracting(cut)) {
        fall(gradient([(0, rgb(0xFFFFFF, 0.62)), (1, rgb(0xFFFFFF, 0.04))]), from: 734, to: 500)
    }
    glow(gradient([(0, rgb(0xFFFFFF, 0.95)), (0.45, rgb(0xFFFFFF, 0.75)), (1, rgb(0xFFFFFF, 0))]), CGPoint(x: 436, y: 588), 30)
    glow(gradient([(0, rgb(0xBFD0FF, 0.55)), (1, rgb(0xBFD0FF, 0))]), CGPoint(x: 598, y: 430), 20)
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = points * scale
        let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
        draw(ctx, CGFloat(side) / 1024)
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        let file = CGImageDestinationCreateWithURL(out.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(file, ctx.makeImage()!, nil)
        guard CGImageDestinationFinalize(file) else { fatalError("could not write \(name)") }
    }
}
SWIFT
swift "$BUILD_TMP/icon.swift" "$BUILD_TMP/Glance.iconset"
iconutil -c icns "$BUILD_TMP/Glance.iconset" -o "$BUILD_TMP/Glance.icns"

# Built and checked beside the app, so that a failure leaves the last good one alone.
STAGED="$STAGE_DIR/Glance.app"

echo "==> Assembling"
mkdir -p "$STAGED/Contents/MacOS" "$STAGED/Contents/Resources"
cp "$BUILD_TMP/Glance" "$STAGED/Contents/MacOS/Glance"
cp "$BUILD_TMP/Glance.icns" "$STAGED/Contents/Resources/Glance.icns"
cp assets/Info.plist "$STAGED/Contents/Info.plist"
# What ends up inside the app wants its licenses to go along.
LICENSES="$STAGED/Contents/Resources/Licenses"
mkdir "$LICENSES"
cp LICENSE "$LICENSES/Glance.txt"
TOOLCHAIN="$(dirname "$(realpath "$BLOOD")")"
[ ! -f "$TOOLCHAIN/LICENSE" ] || cp "$TOOLCHAIN/LICENSE" "$LICENSES/Blood.txt"
for notice in THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
    [ ! -f "$TOOLCHAIN/$notice" ] || cp "$TOOLCHAIN/$notice" "$LICENSES/"
done
plutil -lint "$STAGED/Contents/Info.plist"

if [ -n "$identity" ]; then echo "==> Signing (${SIGN:-Apple Development})"; else echo "==> Signing (ad hoc)"; fi
# The hardened runtime keeps other programs from putting their code into Glance and using its camera.
codesign --force --options runtime "$stamp" --entitlements assets/Glance.entitlements --sign "${identity:--}" "$STAGED"
codesign --verify --deep --strict "$STAGED"

echo "==> Replacing $APP"
# One step: at no moment is there no app, or half of one. The old one, if any, ends up in $STAGE_DIR.
cat > "$BUILD_TMP/install.swift" <<'SWIFT'
import Darwin

let (staged, app) = (CommandLine.arguments[1], CommandLine.arguments[2])
if renamex_np(staged, app, UInt32(RENAME_SWAP)) == 0 { exit(0) }
if errno == ENOENT && renamex_np(staged, app, UInt32(RENAME_EXCL)) == 0 { exit(0) }
perror("installing \(app)")
exit(1)
SWIFT
# One run at a time, so that the app and the bare binary, for headless renders, are always of one build.
lockf -k build/.bundle.lock bash -euo pipefail -c '
    swift "$1/install.swift" "$2" "$3"
    codesign --verify --deep --strict "$3"
    mv -f "$1/Glance" build/Glance
' publish "$BUILD_TMP" "$STAGED" "$APP"
echo "OK: $APP"
