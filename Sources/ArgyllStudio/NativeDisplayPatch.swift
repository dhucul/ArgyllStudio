import AppKit
import CoreGraphics
import simd

@MainActor
final class NativeDisplayPatch {
    private let window: NSPanel
    private let content: PatchView

    static func id(of screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    init(screen: NSScreen, level: Double) {
        let display = screen.frame
        let physical = CGDisplayScreenSize(Self.id(of: screen))
        let width = physical.width > 0 ? min(display.width, display.width * 100 / physical.width) : 260
        let height = physical.height > 0 ? min(display.height, display.height * 100 / physical.height) : 260
        let bounds = NSRect(x: display.midX - width / 2, y: display.midY - height / 2, width: width, height: height)
        let panel = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false, screen: screen)
        panel.setFrame(bounds, display: false)
        panel.level = .floating
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = true
        panel.hidesOnDeactivate = false
        panel.colorSpace = screen.colorSpace
        panel.collectionBehavior = [.transient, .ignoresCycle]
        let patch = PatchView(frame: NSRect(origin: .zero, size: bounds.size))
        patch.rgb = SIMD3(repeating: level)
        panel.contentView = patch
        panel.orderFrontRegardless()
        content = patch
        window = panel
    }

    func update(level: Double) { update(rgb: SIMD3(repeating: level)) }
    func update(rgb: SIMD3<Double>) { content.rgb = rgb }
    func close() { window.orderOut(nil) }
}

private final class PatchView: NSView {
    var rgb = SIMD3<Double>(repeating: 1) { didSet { needsDisplay = true } }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(deviceRed: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1).setFill()
        dirtyRect.fill()
    }
}
