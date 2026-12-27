#!/usr/bin/env bash
# Builds dist/Glance.app: a release binary, a drawn icon and an ad-hoc signature.
set -euo pipefail
cd "$(dirname "$0")/.."

BLOOD="$(command -v blood || echo "$HOME/.blood/bin/blood")"
[ -x "$BLOOD" ] || { echo "error: blood not found; install it or put it on PATH" >&2; exit 1; }

APP=dist/Glance.app
mkdir -p build

echo "==> Building"
"$BLOOD" build glance.main --release -o build/Glance

echo "==> Drawing the icon"
rm -rf build/Glance.iconset
mkdir -p build/Glance.iconset
cat > build/icon.swift <<'SWIFT'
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
swift build/icon.swift build/Glance.iconset
iconutil -c icns build/Glance.iconset -o build/Glance.icns

# Built and checked beside the app, so that a failure leaves the last good one alone. On the same disk,
# because only there can the two trade places.
STAGED=dist/.Glance.app.staging
trap 'rm -rf "$STAGED"' EXIT

echo "==> Assembling"
rm -rf "$STAGED"
mkdir -p "$STAGED/Contents/MacOS" "$STAGED/Contents/Resources"
cp build/Glance "$STAGED/Contents/MacOS/Glance"
cp build/Glance.icns "$STAGED/Contents/Resources/Glance.icns"
cp assets/Info.plist "$STAGED/Contents/Info.plist"
plutil -lint "$STAGED/Contents/Info.plist"

echo "==> Signing"
codesign --force --deep --sign - "$STAGED"
codesign --verify --deep --strict "$STAGED"

echo "==> Replacing $APP"
if [ -e "$APP" ]; then
    # One step: at no moment is there no app, or half of one. The old one ends up in $STAGED.
    cat > build/swap.swift <<'SWIFT'
import Darwin

let paths = CommandLine.arguments
guard renamex_np(paths[1], paths[2], UInt32(RENAME_SWAP)) == 0 else {
    perror("swapping \(paths[1]) and \(paths[2])")
    exit(1)
}
SWIFT
    swift build/swap.swift "$STAGED" "$APP"
else
    mv "$STAGED" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "OK: $APP"
