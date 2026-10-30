import AppKit
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = directory.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.lockFocus()
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        NSColor(calibratedRed: 0.10, green: 0.115, blue: 0.14, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 40, y: 40, width: 944, height: 944), xRadius: 210, yRadius: 210).fill()
        let ring = NSBezierPath(ovalIn: NSRect(x: 220, y: 220, width: 584, height: 584)); ring.lineWidth = 54
        NSColor(calibratedRed: 0.94, green: 0.67, blue: 0.37, alpha: 1).setStroke(); ring.stroke()
        context.saveGState()
        context.addEllipse(in: CGRect(x: 285, y: 285, width: 454, height: 454)); context.clip()
        context.translateBy(x: 512, y: 512); context.rotate(by: -.pi / 5)
        NSColor(calibratedRed: 0.94, green: 0.67, blue: 0.37, alpha: 1).setFill()
        context.fill(CGRect(x: -300, y: -300, width: 300, height: 600))
        context.restoreGState()
        image.unlockFocus()
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", directory.appendingPathComponent("AppIcon.icns").path]
try process.run(); process.waitUntilExit()
if process.terminationStatus != 0 { exit(process.terminationStatus) }
