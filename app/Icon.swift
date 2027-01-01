// Makes every app icon size from logo.png: swift Icon.swift <logo.png> <output.iconset>
import AppKit

let logo = NSImage(contentsOfFile: CommandLine.arguments[1])!
let folder = CommandLine.arguments[2]
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        // macOS puts a grey plate behind icons that do not fill its standard shape, and the logo's corners
        // are rounder than that. So stretch one column of its background across the shape, then draw it on top.
        let box = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: CGFloat(side) * 100 / 1024, dy: CGFloat(side) * 100 / 1024)
        NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.width * 0.225).addClip()
        let column = NSRect(x: logo.size.width * 0.75, y: 0, width: 1, height: logo.size.height)
        let grown = box.insetBy(dx: -box.width * 0.04, dy: -box.height * 0.04)
        logo.draw(in: grown, from: column, operation: .sourceOver, fraction: 1)
        logo.draw(in: grown)
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
    }
}
