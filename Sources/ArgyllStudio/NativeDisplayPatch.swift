import AppKit
import CoreGraphics
import simd

@MainActor
final class NativeDisplayPatch {
    private let window: NSPanel
    private let content: NativePatchView

    static func id(of screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    // Argyll's -d numbering follows Core Graphics' active display order.
    static func correctionDisplayID(number: Int) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, number > 0, number <= Int(count) else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success, number <= Int(count) else { return nil }
        return displays[number - 1]
    }

    init(screen: NSScreen, level: Double, showsAlignmentTarget: Bool = false, windowLevel: NSWindow.Level = .floating) {
        let display = screen.frame
        let physical = CGDisplayScreenSize(Self.id(of: screen))
        let width = physical.width > 0 ? min(display.width, display.width * 100 / physical.width) : 260
        let height = physical.height > 0 ? min(display.height, display.height * 100 / physical.height) : 260
        let bounds = NSRect(x: display.midX - width / 2, y: display.midY - height / 2, width: width, height: height)
        let panel = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false, screen: screen)
        panel.setFrame(bounds, display: false)
        panel.level = windowLevel
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = true
        panel.hidesOnDeactivate = false
        panel.colorSpace = screen.colorSpace
        panel.collectionBehavior = [.transient, .ignoresCycle]
        let patch = NativePatchView(frame: NSRect(origin: .zero, size: bounds.size))
        patch.rgb = SIMD3(repeating: level)
        patch.showsAlignmentTarget = showsAlignmentTarget
        panel.contentView = patch
        panel.orderFrontRegardless()
        content = patch
        window = panel
    }

    func update(level: Double) { update(rgb: SIMD3(repeating: level)) }
    func update(rgb: SIMD3<Double>) { content.rgb = rgb }

    func showForAlignment() {
        content.showsAlignmentTarget = true
        window.orderFrontRegardless()
    }

    func settleForReading(rgb: SIMD3<Double>? = nil, delay: Duration = .milliseconds(350)) async throws {
        try Task.checkCancellation()
        if let rgb { update(rgb: rgb) }
        content.showsAlignmentTarget = false
        content.displayIfNeeded()
        try await Task.sleep(for: delay)
    }

    func close() { window.orderOut(nil) }
}

final class NativePatchView: NSView {
    var rgb = SIMD3<Double>(repeating: 1) { didSet { needsDisplay = true } }
    var showsAlignmentTarget = false {
        didSet { if showsAlignmentTarget != oldValue { needsDisplay = true } }
    }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(deviceRed: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1).setFill()
        dirtyRect.fill()
        if showsAlignmentTarget { drawAlignmentTarget() }
    }

    private func drawAlignmentTarget() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let span = min(bounds.width, bounds.height)
        let radius = span * 0.07
        let target = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                width: 2 * radius, height: 2 * radius))
        // The outside ticks remain visible on either side of the meter body.
        let inner = span * 0.35
        let outer = span * 0.44
        let directions: [NSPoint] = [NSPoint(x: 1, y: 0), NSPoint(x: -1, y: 0),
                                     NSPoint(x: 0, y: 1), NSPoint(x: 0, y: -1)]
        for direction in directions {
            target.move(to: NSPoint(x: center.x + direction.x * inner, y: center.y + direction.y * inner))
            target.line(to: NSPoint(x: center.x + direction.x * outer, y: center.y + direction.y * outer))
        }
        target.lineCapStyle = .round
        NSColor.black.setStroke()
        target.lineWidth = 4
        target.stroke()
        NSColor.white.setStroke()
        target.lineWidth = 1.5
        target.stroke()

        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4))
        NSColor.black.setFill()
        dot.fill()
        NSColor.white.setStroke()
        dot.lineWidth = 1
        dot.stroke()
    }
}
