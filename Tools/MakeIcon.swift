import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])

func gradient(_ top: NSColor, _ bottom: NSColor) -> NSGradient {
    NSGradient(colors: [top, bottom])!
}

func drawIcon(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    context.setShouldAntialias(true)
    context.setAllowsAntialiasing(true)

    let baseRect = NSRect(x: 72, y: 76, width: 880, height: 880)
    let base = NSBezierPath(roundedRect: baseRect, xRadius: 205, yRadius: 205)
    NSGraphicsContext.saveGraphicsState()
    let baseShadow = NSShadow()
    baseShadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
    baseShadow.shadowBlurRadius = 30
    baseShadow.shadowOffset = NSSize(width: 0, height: -13)
    baseShadow.set()
    NSColor.white.setFill(); base.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    base.addClip()
    gradient(NSColor(calibratedWhite: 1.0, alpha: 1),
             NSColor(calibratedWhite: 0.89, alpha: 1)).draw(in: baseRect, angle: -90)
    let sheen = NSBezierPath(ovalIn: NSRect(x: 120, y: 680, width: 784, height: 310))
    NSColor.white.withAlphaComponent(0.38).setFill(); sheen.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.white.withAlphaComponent(0.92).setStroke(); base.lineWidth = 3; base.stroke()

    let colors: [(NSColor, NSColor)] = [
        (.init(calibratedRed: 0.32, green: 0.86, blue: 0.98, alpha: 1), .init(calibratedRed: 0.02, green: 0.59, blue: 0.90, alpha: 1)),
        (.init(calibratedRed: 0.38, green: 0.67, blue: 1.00, alpha: 1), .init(calibratedRed: 0.08, green: 0.35, blue: 0.91, alpha: 1)),
        (.init(calibratedRed: 0.50, green: 0.94, blue: 0.79, alpha: 1), .init(calibratedRed: 0.12, green: 0.72, blue: 0.54, alpha: 1)),
        (.init(calibratedRed: 0.57, green: 0.93, blue: 0.45, alpha: 1), .init(calibratedRed: 0.18, green: 0.68, blue: 0.22, alpha: 1)),
        (.init(calibratedRed: 0.45, green: 0.42, blue: 0.94, alpha: 1), .init(calibratedRed: 0.20, green: 0.16, blue: 0.65, alpha: 1)),
        (.init(calibratedRed: 1.00, green: 0.58, blue: 0.55, alpha: 1), .init(calibratedRed: 0.94, green: 0.22, blue: 0.27, alpha: 1)),
        (.init(calibratedRed: 1.00, green: 0.76, blue: 0.34, alpha: 1), .init(calibratedRed: 1.00, green: 0.43, blue: 0.05, alpha: 1)),
        (.init(calibratedRed: 0.69, green: 0.47, blue: 1.00, alpha: 1), .init(calibratedRed: 0.39, green: 0.20, blue: 0.87, alpha: 1)),
        (.init(calibratedRed: 0.70, green: 0.75, blue: 0.83, alpha: 1), .init(calibratedRed: 0.35, green: 0.42, blue: 0.53, alpha: 1)),
    ]
    let origins: [NSPoint] = [
        NSPoint(x: 210, y: 650), NSPoint(x: 427, y: 650), NSPoint(x: 644, y: 650),
        NSPoint(x: 210, y: 433), NSPoint(x: 427, y: 433), NSPoint(x: 644, y: 433),
        NSPoint(x: 210, y: 216), NSPoint(x: 427, y: 216), NSPoint(x: 644, y: 216),
    ]
    for (index, origin) in origins.enumerated() {
        let rect = NSRect(origin: origin, size: NSSize(width: 170, height: 170))
        let tile = NSBezierPath(roundedRect: rect, xRadius: 43, yRadius: 43)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.20)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -7)
        shadow.set(); colors[index].1.setFill(); tile.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        tile.addClip(); gradient(colors[index].0, colors[index].1).draw(in: rect, angle: -90)
        let gloss = NSBezierPath(roundedRect: NSRect(x: rect.minX + 4, y: rect.midY + 8, width: rect.width - 8, height: rect.height / 2 - 12), xRadius: 38, yRadius: 38)
        NSColor.white.withAlphaComponent(0.10).setFill(); gloss.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.30).setStroke(); tile.lineWidth = 2; tile.stroke()
    }

    NSGraphicsContext.saveGraphicsState()
    let transform = NSAffineTransform()
    transform.translateX(by: 512, yBy: 518)
    transform.rotate(byDegrees: -18)
    transform.concat()
    let launchbitMark = NSBezierPath(ovalIn: NSRect(x: -59, y: -26, width: 118, height: 52))
    NSColor.white.withAlphaComponent(0.90).setStroke(); launchbitMark.lineWidth = 8; launchbitMark.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let core = NSBezierPath(ovalIn: NSRect(x: 497, y: 503, width: 30, height: 30))
    gradient(.white, NSColor(calibratedRed: 0.78, green: 0.83, blue: 1.0, alpha: 1)).draw(in: core, angle: -90)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

if output.pathExtension.lowercased() == "png" {
    try drawIcon(size: 1024).write(to: output)
} else {
    for size in [16, 32, 128, 256, 512] {
        try drawIcon(size: size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
        try drawIcon(size: size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
    }
}
