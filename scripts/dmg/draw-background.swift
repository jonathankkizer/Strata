// Draws the disk image's background, at both resolutions:
//
//   swift scripts/dmg/draw-background.swift && tiffutil -cathidpicheck \
//     scripts/dmg/background.png scripts/dmg/background@2x.png -out scripts/dmg/background.tiff
import AppKit

let size = NSSize(width: 600, height: 400)
let folder = URL(filePath: #filePath).deletingLastPathComponent()

func draw() {
    // The icon's blue, barely there, so the Finder's black labels read on it.
    NSGradient(
        starting: NSColor(srgbRed: 0.97, green: 0.98, blue: 1.0, alpha: 1),
        ending: NSColor(srgbRed: 0.86, green: 0.91, blue: 0.98, alpha: 1)
    )!.draw(in: NSRect(origin: .zero, size: size), angle: -90)

    // From Strata to Applications. The icons' centres are 190 points down.
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 266, y: 210))
    arrow.line(to: NSPoint(x: 332, y: 210))
    arrow.move(to: NSPoint(x: 314, y: 228))
    arrow.line(to: NSPoint(x: 332, y: 210))
    arrow.line(to: NSPoint(x: 314, y: 192))
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    NSColor(srgbRed: 0.36, green: 0.52, blue: 0.78, alpha: 1).setStroke()
    arrow.stroke()

    let style = NSMutableParagraphStyle()
    style.alignment = .center
    NSAttributedString(string: "Drag Strata to your Applications folder", attributes: [
        .font: NSFont.systemFont(ofSize: 13), .paragraphStyle: style,
        .foregroundColor: NSColor(srgbRed: 0.30, green: 0.37, blue: 0.48, alpha: 1),
    ]).draw(in: NSRect(x: 0, y: 44, width: size.width, height: 20))
}

for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    try! rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
}
