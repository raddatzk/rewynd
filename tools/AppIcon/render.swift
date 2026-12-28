// Renders the Rewynd app icon (default, dark, tinted) as 1024x1024 PNGs.
// Usage: swift render.swift <outdir>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let gray = CGColorSpace(name: CGColorSpace.linearGray)!

// MARK: Geometry (CG coords, y up; positive angles run counter-clockwise on screen)
let C = CGPoint(x: S / 2, y: S / 2)
let R: CGFloat = 300          // loop radius (centre of stroke)
let W: CGFloat = 88           // loop stroke width
let headAngle: CGFloat = 62 * .pi / 180     // where the arrow head sits
let tailAngle: CGFloat = 116 * .pi / 180     // where the loop starts (gap at the top)
let headWidth: CGFloat = 94  // half-width of arrow head base (radially)
let headLength: CGFloat = 132 // arrow head length along the tangent

func pt(_ a: CGFloat, _ r: CGFloat) -> CGPoint { CGPoint(x: C.x + r * cos(a), y: C.y + r * sin(a)) }

/// Loop: arc from tail CCW round to head (300°), round cap at the tail.
func loopPath() -> CGPath {
    let p = CGMutablePath()
    p.addArc(center: C, radius: R, startAngle: tailAngle, endAngle: headAngle + 2 * .pi, clockwise: false)
    return p.copy(strokingWithWidth: W, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

/// Arrow head at the end of the loop, pointing counter-clockwise (rewind direction).
func headPath() -> CGPath {
    let a = headAngle
    let P = pt(a, R)
    let T = CGPoint(x: -sin(a), y: cos(a))   // CCW tangent
    let N = CGPoint(x: cos(a), y: sin(a))    // outward normal
    let back: CGFloat = 6                    // overlap with the arc so there is no seam
    let b = CGPoint(x: P.x - T.x * back, y: P.y - T.y * back)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: b.x + N.x * headWidth, y: b.y + N.y * headWidth))
    p.addLine(to: CGPoint(x: P.x + T.x * headLength, y: P.y + T.y * headLength))
    p.addLine(to: CGPoint(x: b.x - N.x * headWidth, y: b.y - N.y * headWidth))
    p.closeSubpath()
    return p
}

/// Play triangle in the centre, optically centred (shifted right), rounded corners.
func playPath() -> CGPath {
    let h: CGFloat = 250
    let w: CGFloat = h * 0.92
    let cx = C.x + w * 0.10
    let p = CGMutablePath()
    p.move(to: CGPoint(x: cx - w / 2, y: C.y + h / 2))
    p.addLine(to: CGPoint(x: cx + w / 2, y: C.y))
    p.addLine(to: CGPoint(x: cx - w / 2, y: C.y - h / 2))
    p.closeSubpath()
    return p
}

let corner: CGFloat = 34 // rounding for triangle corners (stroke width used to soften joins)

/// Draws shapes as a white-on-black grayscale mask image.
func mask(_ draw: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: S, height: S))
    ctx.setFillColor(gray: 1, alpha: 1); ctx.setStrokeColor(gray: 1, alpha: 1)
    ctx.setLineJoin(.round)
    draw(ctx)
    return ctx.makeImage()!
}

func fillRounded(_ ctx: CGContext, _ path: CGPath, _ r: CGFloat) {
    // Fill a slightly inset shape and stroke it with round joins -> rounded corners.
    ctx.addPath(path); ctx.fillPath()
    ctx.setLineWidth(r); ctx.addPath(path); ctx.strokePath()
}

let loopMask = mask { ctx in
    ctx.addPath(loopPath()); ctx.fillPath()
    fillRounded(ctx, headPath(), 22)
}
let playMask = mask { ctx in
    fillRounded(ctx, playPath(), corner)
}

// MARK: Painting

enum Variant { case standard, dark, tinted }

func makeContext() -> CGContext {
    CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func linear(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locs)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func radial(_ ctx: CGContext, _ colors: [CGColor], _ locs: [CGFloat], center: CGPoint, radius: CGFloat) {
    let g = CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locs)!
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                           options: [.drawsAfterEndLocation])
}

let apricot = rgb(0xF4C9B5), blush = rgb(0xD9A5A0), lavender = rgb(0xA893C2), linen = rgb(0xFBF1EA)

func render(_ v: Variant) -> CGImage {
    let ctx = makeContext()
    let full = CGRect(x: 0, y: 0, width: S, height: S)

    if v == .standard {
        // Deep indigo -> black, lit from the top.
        linear(ctx, [rgb(0x3B3A4F), rgb(0x24232F), rgb(0x16151F)], [0, 0.55, 1],
               from: CGPoint(x: S * 0.35, y: S), to: CGPoint(x: S * 0.65, y: 0))
        // Soft glow behind the glyph.
        radial(ctx, [rgb(0xF4C9B5, 0.10), rgb(0xA893C2, 0.06), rgb(0x000000, 0)], [0, 0.55, 1],
               center: CGPoint(x: C.x, y: C.y + 20), radius: 470)
    }

    // Loop + arrow head.
    ctx.saveGState()
    ctx.clip(to: full, mask: loopMask)
    switch v {
    case .standard, .dark:
        linear(ctx, [apricot, apricot, blush, lavender], [0, 0.25, 0.6, 1],
               from: CGPoint(x: S * 0.80, y: S * 0.90), to: CGPoint(x: S * 0.20, y: S * 0.10))
    case .tinted:
        // Grayscale: bright at the head, slightly darker toward the tail.
        linear(ctx, [rgb(0xFFFFFF), rgb(0xBDBDBD)], [0, 1],
               from: CGPoint(x: S * 0.80, y: S * 0.90), to: CGPoint(x: S * 0.20, y: S * 0.10))
    }
    ctx.restoreGState()

    // Play triangle.
    ctx.saveGState()
    ctx.clip(to: full, mask: playMask)
    ctx.setFillColor(v == .tinted ? rgb(0xFFFFFF) : linen)
    ctx.fill(full)
    ctx.restoreGState()

    return ctx.makeImage()!
}

func write(_ img: CGImage, _ name: String) {
    let url = URL(fileURLWithPath: outDir).appendingPathComponent(name)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(name)")
}

/// Removes the alpha channel (App Store requires an opaque default icon).
func opaque(_ img: CGImage) -> CGImage {
    let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return ctx.makeImage()!
}

let standard = opaque(render(.standard))
let dark = render(.dark)
let tinted = render(.tinted)
write(standard, "AppIcon.png")
write(dark, "AppIcon-Dark.png")
write(tinted, "AppIcon-Tinted.png")

// Preview: 1024 icon, 180 / 120 / 60 px downscales (masked to the iOS rounded rect) on black.
func preview() {
    let pw: CGFloat = 1024 + 40 + 180 + 40 + 120 + 40 + 60 + 40 + 40
    let ph: CGFloat = 1024 * 2 + 120
    let ctx = CGContext(data: nil, width: Int(pw), height: Int(ph), bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(rgb(0x1C1C1E)); ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
    ctx.interpolationQuality = .high
    func place(_ img: CGImage, _ r: CGRect, bg: CGColor? = nil) {
        ctx.saveGState()
        let rr = CGPath(roundedRect: r, cornerWidth: r.width * 0.2237, cornerHeight: r.width * 0.2237, transform: nil)
        ctx.addPath(rr); ctx.clip()
        if let bg { ctx.setFillColor(bg); ctx.fill(r) }
        // downscale via a real small bitmap so we see the actual resampling
        let w = Int(r.width)
        let small = CGContext(data: nil, width: w, height: w, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        small.interpolationQuality = .high
        small.draw(img, in: CGRect(x: 0, y: 0, width: w, height: w))
        ctx.draw(small.makeImage()!, in: r)
        ctx.restoreGState()
    }
    func row(_ img: CGImage, y: CGFloat, bg: CGColor?) {
        var x: CGFloat = 40
        place(img, CGRect(x: x, y: y, width: 1024, height: 1024), bg: bg); x += 1024 + 40
        for s in [180, 120, 60] as [CGFloat] {
            place(img, CGRect(x: x, y: y + 1024 - s, width: s, height: s), bg: bg); x += s + 40
        }
    }
    row(standard, y: 1024 + 80, bg: nil)
    // second row: dark variant on system dark background, tinted on gray to check legibility
    row(dark, y: 40, bg: rgb(0x000000))
    let url = URL(fileURLWithPath: outDir).appendingPathComponent("preview.png")
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)

    // 60 px standalone + tinted preview tile
    let t = CGContext(data: nil, width: 1024 + 60 + 80, height: 1024 + 40, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    t.setFillColor(rgb(0x2A2A2E)); t.fill(CGRect(x: 0, y: 0, width: 1024 + 60 + 80, height: 1024 + 40))
    t.draw(tinted, in: CGRect(x: 20, y: 20, width: 1024, height: 1024))
    let u2 = URL(fileURLWithPath: outDir).appendingPathComponent("preview-tinted.png")
    let d2 = CGImageDestinationCreateWithURL(u2 as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d2, t.makeImage()!, nil)
    CGImageDestinationFinalize(d2)
}
preview()
print("ok")
