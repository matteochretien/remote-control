// Draws RemoteControl's app icon at any size, straight from Core Graphics —
// no design tool, no binary source to lose track of. Scripts/make-icon.sh wraps
// this and folds the output into Resources/AppIcon.icns.
//
//   swift Scripts/AppIconArt.swift <folder|transfer|remote> <output-dir>
//
// Art is laid out in a 1024-point square and rendered at each size rather than
// downsampled. The tile fills the whole square as a rounded rect with a 22.5%
// corner radius: macOS 26 puts a grey plate behind any icon whose silhouette it
// doesn't recognise, and that shape is the one it takes as its own. It also
// supplies the shadow, so there is none here.

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Canvas

let CANVAS: CGFloat = 1024
let TILE = CGRect(x: 0, y: 0, width: CANVAS, height: CANVAS)

func makeContext(_ size: CGFloat) -> CGContext {
    CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func writePNG(_ image: CGImage, to path: String) {
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                               UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

func tilePath() -> CGPath {
    CGPath(roundedRect: TILE, cornerWidth: CANVAS * 0.225, cornerHeight: CANVAS * 0.225, transform: nil)
}

func fillVertical(_ ctx: CGContext, _ path: CGPath, _ top: CGColor, _ bottom: CGColor) {
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let box = path.boundingBox
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                       colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: box.midX, y: box.maxY),
                           end: CGPoint(x: box.midX, y: box.minY), options: [])
    ctx.restoreGState()
}

func drawTile(_ ctx: CGContext, top: UInt32, bottom: UInt32) {
    fillVertical(ctx, tilePath(), rgb(top), rgb(bottom))
}

/// Runs `body` with the glyph's own centre moved onto the canvas centre and
/// scaled to fill it, so each design can be drawn in whatever coordinates suit it.
func centred(_ ctx: CGContext, on centre: CGPoint, scale: CGFloat, _ body: () -> Void) {
    ctx.saveGState()
    ctx.translateBy(x: CANVAS / 2, y: CANVAS / 2)
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -centre.x, y: -centre.y)
    body()
    ctx.restoreGState()
}

extension CGContext {
    func addRoundedRect(in r: CGRect, radius: CGFloat) {
        addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
    }
}

/// A vertical arrow: head and shaft unioned by a single non-zero fill.
func arrowPath(cx: CGFloat, cy: CGFloat, length: CGFloat, shaft: CGFloat,
               headW: CGFloat, headH: CGFloat, up: Bool) -> CGPath {
    let p = CGMutablePath()
    let s: CGFloat = up ? 1 : -1
    let tip = CGPoint(x: cx, y: cy + s * length / 2)
    let base = cy + s * (length / 2 - headH)
    p.move(to: CGPoint(x: cx - headW / 2, y: base))
    p.addArc(tangent1End: tip, tangent2End: CGPoint(x: cx + headW / 2, y: base), radius: 34)
    p.addLine(to: CGPoint(x: cx + headW / 2, y: base))
    p.closeSubpath()
    // the shaft runs well into the head, so its rounding never shows at the join
    let far = cy - s * length / 2
    let near = base + s * 46
    p.addRoundedRect(in: CGRect(x: cx - shaft / 2, y: min(far, near),
                                width: shaft, height: abs(far - near)),
                     cornerWidth: shaft / 2, cornerHeight: shaft / 2)
    return p
}

extension CGMutablePath {
    func addRoundedRect(in r: CGRect, cornerWidth: CGFloat, cornerHeight: CGFloat) {
        addPath(CGPath(roundedRect: r, cornerWidth: cornerWidth, cornerHeight: cornerHeight, transform: nil))
    }
}

// MARK: - folder: a folder reached over the network

func folderPath() -> CGPath {
    let p = CGMutablePath()
    p.addRoundedRect(in: CGRect(x: 240, y: 246, width: 480, height: 344),
                     cornerWidth: 48, cornerHeight: 48)
    // the tab rises off the back edge, then falls away on a diagonal
    p.move(to: CGPoint(x: 240, y: 520))
    p.addArc(tangent1End: CGPoint(x: 240, y: 642), tangent2End: CGPoint(x: 404, y: 642), radius: 38)
    p.addArc(tangent1End: CGPoint(x: 404, y: 642), tangent2End: CGPoint(x: 470, y: 544), radius: 32)
    p.addLine(to: CGPoint(x: 470, y: 544))
    p.closeSubpath()
    return p
}

func conceptFolder(_ ctx: CGContext) {
    drawTile(ctx, top: 0x5BA4FF, bottom: 0x1B49CE)
    centred(ctx, on: CGPoint(x: 480, y: 444), scale: 1.24) {
        ctx.setFillColor(rgb(0xffffff))
        ctx.addPath(folderPath()); ctx.fillPath()

        // the signal fan is cut out of the folder, so the tile reads through it
        let centre = CGPoint(x: 480, y: 308)
        let arcs = CGMutablePath()
        for r in [CGFloat(84), 150, 216] {
            let a0 = CGFloat.pi * 0.30, a1 = CGFloat.pi * 0.70
            arcs.move(to: CGPoint(x: centre.x + r * cos(a0), y: centre.y + r * sin(a0)))
            arcs.addArc(center: centre, radius: r, startAngle: a0, endAngle: a1, clockwise: false)
        }
        let cut = CGMutablePath()
        cut.addPath(arcs.copy(strokingWithWidth: 44, lineCap: .round, lineJoin: .round, miterLimit: 10))
        cut.addPath(CGPath(ellipseIn: CGRect(x: centre.x - 29, y: centre.y - 12, width: 58, height: 58),
                           transform: nil))
        ctx.saveGState()
        ctx.addPath(cut); ctx.clip()
        ctx.clear(CGRect(x: -CANVAS, y: -CANVAS, width: CANVAS * 3, height: CANVAS * 3))
        ctx.restoreGState()
    }
    // repaint the tile through the cut-outs, so they show the gradient, not a hole
    ctx.saveGState()
    ctx.setBlendMode(.destinationOver)
    drawTile(ctx, top: 0x5BA4FF, bottom: 0x1B49CE)
    ctx.restoreGState()
}

// MARK: - transfer: what the app does

func conceptTransfer(_ ctx: CGContext) {
    drawTile(ctx, top: 0x5BA4FF, bottom: 0x1B49CE)
    centred(ctx, on: CGPoint(x: 512, y: 516), scale: 1.22) {
        ctx.setFillColor(rgb(0xffffff))
        ctx.addPath(arrowPath(cx: 398, cy: 556, length: 410, shaft: 146, headW: 226, headH: 150, up: true))
        ctx.fillPath()
        ctx.setFillColor(rgb(0xffffff, 0.80))
        ctx.addPath(arrowPath(cx: 626, cy: 476, length: 410, shaft: 146, headW: 226, headH: 150, up: false))
        ctx.fillPath()
    }
}

// MARK: - remote: the app's name, literally

func conceptRemote(_ ctx: CGContext) {
    drawTile(ctx, top: 0x3C424C, bottom: 0x15181D)
    centred(ctx, on: CGPoint(x: 512, y: 508), scale: 1.08) {
        let body = CGRect(x: 372, y: 176, width: 280, height: 664)
        let bodyPath = CGPath(roundedRect: body, cornerWidth: 132, cornerHeight: 132, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0x000000, 0.45))
        ctx.addPath(bodyPath); ctx.setFillColor(rgb(0xF2F4F7)); ctx.fillPath()
        ctx.restoreGState()
        fillVertical(ctx, bodyPath, rgb(0xFBFCFD), rgb(0xC9CFD8))
        ctx.setStrokeColor(rgb(0x2F7CF6)); ctx.setLineWidth(40)
        ctx.addEllipse(in: CGRect(x: 420, y: 532, width: 184, height: 184)); ctx.strokePath()
        ctx.setFillColor(rgb(0x2A2F38))
        for y in stride(from: CGFloat(400), through: 268, by: -66) {
            ctx.addRoundedRect(in: CGRect(x: 452, y: y, width: 120, height: 42), radius: 21)
        }
        ctx.fillPath()
    }
}

// MARK: - Render

let concepts: [String: (CGContext) -> Void] = [
    "folder": conceptFolder, "transfer": conceptTransfer, "remote": conceptRemote,
]

let concept = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "folder"
let out = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "."
guard let draw = concepts[concept] else {
    FileHandle.standardError.write(Data(
        "unknown design '\(concept)' — pick one of \(concepts.keys.sorted().joined(separator: ", "))\n".utf8))
    exit(1)
}

/// The sizes an .icns wants, and the names each rendering answers to.
let iconset: [(CGFloat, [String])] = [
    (16, ["icon_16x16"]),
    (32, ["icon_16x16@2x", "icon_32x32"]),
    (64, ["icon_32x32@2x"]),
    (128, ["icon_128x128"]),
    (256, ["icon_128x128@2x", "icon_256x256"]),
    (512, ["icon_256x256@2x", "icon_512x512"]),
    (1024, ["icon_512x512@2x"]),
]

for (size, names) in iconset {
    let ctx = makeContext(size)
    ctx.scaleBy(x: size / CANVAS, y: size / CANVAS)
    draw(ctx)
    let image = ctx.makeImage()!
    for name in names { writePNG(image, to: "\(out)/\(name).png") }
}
print("drew \(concept) at \(iconset.count) sizes")
