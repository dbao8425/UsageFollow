// Builds AppIcon.icns from logo.jpg, making the black corners transparent (rounded-rect mask).
import AppKit
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let src = NSImage(contentsOf: dir.appendingPathComponent("logo.jpg"))!
let set = dir.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
func png(_ px: Int, _ name: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: 0, y: 0, width: px, height: px)
    NSBezierPath(roundedRect: r, xRadius: CGFloat(px) * 0.225, yRadius: CGFloat(px) * 0.225).addClip()
    src.draw(in: r)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
}
for s in [16, 32, 128, 256, 512] {
    png(s, "icon_\(s)x\(s).png"); png(s * 2, "icon_\(s)x\(s)@2x.png")
}
