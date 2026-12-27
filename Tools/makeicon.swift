import AppKit

// Draws the MacEQ icon on a 1024 x 1024 canvas: neon faders riding a sound wave.
// Usage: makeicon <output.iconset directory>

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
}

func draw(_ c: CGContext) {
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.45))
    c.addPath(shape); c.setFillColor(color(0x0B0820)); c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(gradient([color(0x2A1466), color(0x0B0820), color(0x05040F)]),
                         start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])
    c.drawRadialGradient(gradient([color(0xB026FF, 0.35), color(0xB026FF, 0)]),
                         startCenter: CGPoint(x: 512, y: 500), startRadius: 0,
                         endCenter: CGPoint(x: 512, y: 500), endRadius: 430, options: [])

    let xs: [CGFloat] = [232, 372, 512, 652, 792]
    let levels: [CGFloat] = [400, 640, 470, 690, 540]

    // Fader tracks.
    c.setLineCap(.round)
    for x in xs {
        c.move(to: CGPoint(x: x, y: 250)); c.addLine(to: CGPoint(x: x, y: 774))
    }
    c.setStrokeColor(color(0xFFFFFF, 0.14)); c.setLineWidth(18); c.strokePath()

    // Glowing wave through the fader positions, cyan to magenta.
    let wave = CGMutablePath()
    var points = [CGPoint(x: 90, y: 512)]
    points += zip(xs, levels).map { CGPoint(x: $0, y: $1) }
    points.append(CGPoint(x: 934, y: 512))
    wave.move(to: points[0])
    for (a, b) in zip(points, points.dropFirst()) {
        let mid = (a.x + b.x) / 2
        wave.addCurve(to: b, control1: CGPoint(x: mid, y: a.y), control2: CGPoint(x: mid, y: b.y))
    }
    let stroke = wave.copy(strokingWithWidth: 34, lineCap: .round, lineJoin: .round, miterLimit: 10)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 60, color: color(0xFF2BD6, 0.9))
    c.addPath(stroke); c.setFillColor(color(0x9A4DFF)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(stroke); c.clip()
    c.drawLinearGradient(gradient([color(0x00F0FF), color(0x8A5CFF), color(0xFF2BD6)]),
                         start: CGPoint(x: 100, y: 512), end: CGPoint(x: 924, y: 512), options: [])
    c.restoreGState()

    // Fader knobs.
    let tints: [UInt32] = [0x00F0FF, 0x4FB4FF, 0x8A5CFF, 0xC944F0, 0xFF2BD6]
    for ((x, y), tint) in zip(zip(xs, levels), tints) {
        c.saveGState()
        c.setShadow(offset: .zero, blur: 40, color: color(tint))
        c.setFillColor(color(0xFFFFFF))
        c.fillEllipse(in: CGRect(x: x - 44, y: y - 44, width: 88, height: 88))
        c.restoreGState()
        c.setFillColor(color(tint))
        c.fillEllipse(in: CGRect(x: x - 20, y: y - 20, width: 40, height: 40))
    }
    c.restoreGState()
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Shadow sizes are in device pixels, so draw full size and scale the result down.
        let full = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(full)
        c.interpolationQuality = .high
        c.draw(full.makeImage()!, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try png.write(to: out.appendingPathComponent(name))
    }
}
