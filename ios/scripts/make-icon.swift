import AppKit

// Draws the Chapscreen icon layers for Icon Composer.
//
//   swift ios/scripts/make-icon.swift <AppIcon.icon/Assets> [preview.png]
//
// body.png    a MacBook Pro silhouette in white: lid with a cut-out screen and notch, plus the base.
//             icon.json marks it as glass, so iOS renders it as Liquid Glass.
// screen.png  a soft glow that shows through the cut-out screen.
// preview.png optional flat rendering on black, for looking at outside Xcode.
let size: CGFloat = 1024

func image(_ draw: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func save(_ rep: NSBitmapImageRep, _ path: String) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// Geometry, in points on the 1024 canvas (origin bottom left).
let lid = NSRect(x: (size - 690) / 2, y: 350, width: 690, height: 448)
let bezel: CGFloat = 26, chin: CGFloat = 30
let screen = NSRect(x: lid.minX + bezel, y: lid.minY + chin, width: lid.width - 2 * bezel, height: lid.height - bezel - chin)
let notch = NSRect(x: size / 2 - 40, y: screen.maxY - 16, width: 80, height: 16)
let base = NSRect(x: (size - 850) / 2, y: 302, width: 850, height: 38)

func bodyPath() -> NSBezierPath {
    let path = NSBezierPath(roundedRect: lid, xRadius: 34, yRadius: 34)
    // The screen is a hole; the notch stays part of the bezel.
    let hole = NSBezierPath(roundedRect: screen, xRadius: 12, yRadius: 12)
    // The notch hangs from the bezel: square top, rounded bottom corners, drawn inside the hole.
    let n = NSBezierPath()
    let nr: CGFloat = 9
    n.move(to: NSPoint(x: notch.minX, y: notch.maxY))
    n.line(to: NSPoint(x: notch.minX, y: notch.minY + nr))
    n.appendArc(withCenter: NSPoint(x: notch.minX + nr, y: notch.minY + nr), radius: nr, startAngle: 180, endAngle: 270)
    n.line(to: NSPoint(x: notch.maxX - nr, y: notch.minY))
    n.appendArc(withCenter: NSPoint(x: notch.maxX - nr, y: notch.minY + nr), radius: nr, startAngle: 270, endAngle: 360)
    n.line(to: NSPoint(x: notch.maxX, y: notch.maxY))
    n.close()
    path.append(hole)
    path.append(n)
    path.windingRule = .evenOdd

    // The base: square-ish top edge, rounded front corners, and a finger notch at the front center.
    let b = NSBezierPath()
    let r: CGFloat = 17, groove: CGFloat = 70, depth: CGFloat = 9
    b.move(to: NSPoint(x: base.minX + 4, y: base.maxY))
    b.line(to: NSPoint(x: size / 2 - groove, y: base.maxY))
    b.curve(to: NSPoint(x: size / 2 - groove + 18, y: base.maxY - depth),
            controlPoint1: NSPoint(x: size / 2 - groove + 9, y: base.maxY),
            controlPoint2: NSPoint(x: size / 2 - groove + 9, y: base.maxY - depth))
    b.line(to: NSPoint(x: size / 2 + groove - 18, y: base.maxY - depth))
    b.curve(to: NSPoint(x: size / 2 + groove, y: base.maxY),
            controlPoint1: NSPoint(x: size / 2 + groove - 9, y: base.maxY - depth),
            controlPoint2: NSPoint(x: size / 2 + groove - 9, y: base.maxY))
    b.line(to: NSPoint(x: base.maxX - 4, y: base.maxY))
    b.curve(to: NSPoint(x: base.maxX, y: base.maxY - 6),
            controlPoint1: NSPoint(x: base.maxX - 1, y: base.maxY), controlPoint2: NSPoint(x: base.maxX, y: base.maxY - 2))
    b.line(to: NSPoint(x: base.maxX, y: base.minY + r))
    b.appendArc(withCenter: NSPoint(x: base.maxX - r * 2.2, y: base.minY + r), radius: r, startAngle: 0, endAngle: -90, clockwise: true)
    b.line(to: NSPoint(x: base.minX + r * 2.2, y: base.minY))
    b.appendArc(withCenter: NSPoint(x: base.minX + r * 2.2, y: base.minY + r), radius: r, startAngle: 270, endAngle: 180, clockwise: true)
    b.line(to: NSPoint(x: base.minX, y: base.maxY - 6))
    b.curve(to: NSPoint(x: base.minX + 4, y: base.maxY),
            controlPoint1: NSPoint(x: base.minX, y: base.maxY - 2), controlPoint2: NSPoint(x: base.minX + 1, y: base.maxY))
    b.close()
    path.append(b)
    return path
}

func drawBody() {
    NSColor.white.setFill()
    bodyPath().fill()
}

func drawScreenGlow() {
    let glow = NSGradient(colors: [NSColor(white: 1, alpha: 0.5), NSColor(white: 1, alpha: 0.12), NSColor(white: 1, alpha: 0)],
                          atLocations: [0, 0.55, 1], colorSpace: .deviceRGB)!
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: screen.insetBy(dx: -4, dy: -4), xRadius: 14, yRadius: 14).addClip()
    glow.draw(in: screen.offsetBy(dx: 0, dy: 70).insetBy(dx: -40, dy: -40), relativeCenterPosition: NSPoint(x: 0, y: 0.15))
    NSGraphicsContext.restoreGraphicsState()
}

let out = CommandLine.arguments[1]
try save(image(drawBody), out + "/body.png")
try save(image(drawScreenGlow), out + "/screen.png")

if CommandLine.arguments.count > 2 {
    // A flat stand-in for the system's glass rendering: black fill, glow, then a softly shaded white body.
    let preview = image {
        NSGradient(colors: [NSColor(white: 0.14, alpha: 1), NSColor(white: 0.01, alpha: 1)])!
            .draw(in: NSRect(x: 0, y: 0, width: size, height: size), angle: -90)
        drawScreenGlow()
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.6)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -12)
        shadow.set()
        NSColor(white: 0.92, alpha: 0.9).setFill()
        bodyPath().fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        bodyPath().addClip()
        NSGradient(colors: [NSColor(white: 1, alpha: 0.95), NSColor(white: 0.78, alpha: 0.85)])!
            .draw(in: NSRect(x: 0, y: 290, width: size, height: 500), angle: -90)
        NSGraphicsContext.restoreGraphicsState()
    }
    try save(preview, CommandLine.arguments[2])
}
