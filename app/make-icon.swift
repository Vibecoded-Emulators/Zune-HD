// SPDX-License-Identifier: GPL-2.0-only
// Draws the app icon: an original drawing of a dark pocket player with a touch screen.
// usage: make-icon <out.iconset>
import AppKit

let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func draw(_ c: CGContext, _ size: CGFloat) {
    c.scaleBy(x: size / 1024, y: size / 1024)
    func shape(_ r: CGRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
    func fill(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
        c.saveGState()
        c.addPath(path)
        c.clip()
        c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)!,
                             start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0, 0.35))
    c.addPath(shape(tile, 186))
    c.setFillColor(color(0xE8743B))
    c.fillPath()
    c.restoreGState()
    fill(shape(tile, 186), [color(0xF6A04D), color(0xD9486A), color(0x8C3A8F)],
         from: CGPoint(x: 200, y: 924), to: CGPoint(x: 824, y: 100))

    let body = CGRect(x: 324, y: 156, width: 376, height: 712)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -22), blur: 48, color: color(0, 0.5))
    c.addPath(shape(body, 30))
    c.setFillColor(color(0x2A2B2E))
    c.fillPath()
    c.restoreGState()
    fill(shape(body, 30), [color(0x5A5C61), color(0x26272A)],
         from: CGPoint(x: 512, y: 868), to: CGPoint(x: 512, y: 156))
    c.addPath(shape(body.insetBy(dx: 3, dy: 3), 27))
    c.setStrokeColor(color(0xFFFFFF, 0.2))
    c.setLineWidth(6)
    c.strokePath()

    let screen = CGRect(x: 346, y: 256, width: 332, height: 586)
    fill(shape(screen, 8), [color(0x17171A), color(0x050506)],
         from: CGPoint(x: 346, y: 842), to: CGPoint(x: 678, y: 256))
    // A menu in large type that runs off the screen, the first line picked
    c.saveGState()
    c.clip(to: screen)
    for (i, width) in [236.0, 400, 300, 190, 270].enumerated() {
        c.addPath(shape(CGRect(x: 378, y: 740 - Double(i) * 104, width: width, height: 46), 23))
        c.setFillColor(i == 0 ? color(0xFFFFFF) : color(0xFFFFFF, 0.3))
        c.fillPath()
    }
    c.restoreGState()
    // The Home button
    fill(shape(CGRect(x: 462, y: 190, width: 100, height: 32), 16), [color(0x8B8D93), color(0x55575C)],
         from: CGPoint(x: 512, y: 222), to: CGPoint(x: 512, y: 190))
}

for (points, scale) in [16, 32, 128, 256, 512].flatMap({ p in [(p, 1), (p, 2)] }) {
    let pixels = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    draw(NSGraphicsContext(bitmapImageRep: rep)!.cgContext, CGFloat(pixels))
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/" + name))
}
