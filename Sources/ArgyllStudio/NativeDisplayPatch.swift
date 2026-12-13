import AppKit
import ArgyllCore
import CoreGraphics
import simd

@MainActor
final class NativeDisplayPatch {
    private let onCancel: (() -> Void)?
    private let displayID: UInt32
    private let displayFrame: NSRect
    private let alignmentLevel: NSWindow.Level
    private let window: NativePatchPanel
    private let content: NativePatchView
    private weak var priorKeyWindow: NSWindow?
    private let presentation: NativePatchPresentation
    private var presentationObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var wasVisible = false

    // Keep the placement target compact so it never covers the measurement controls.
    // The chosen area applies once the black surround replaces the desktop.
    var measurementProtocol: DirectPatchProtocol

    static func centeredPatch(in frame: NSRect, area: DirectPatchProtocol.Area = .ten) -> NSRect {
        let scale = sqrt(area.fraction)
        let width = frame.width * scale
        let height = frame.height * scale
        return NSRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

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

    init(screen: NSScreen, level: Double, measurementProtocol: DirectPatchProtocol, presentation: NativePatchPresentation,
         showsAlignmentTarget: Bool = false, windowLevel: NSWindow.Level = .floating,
         onCancel: (() -> Void)? = nil) {
        self.presentation = presentation
        self.measurementProtocol = measurementProtocol
        displayID = Self.id(of: screen)
        displayFrame = screen.frame
        alignmentLevel = windowLevel
        self.onCancel = onCancel
        let bounds = Self.centeredPatch(in: screen.frame)
        let panel = NativePatchPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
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
        if content.showsSurround { close() }
        window.level = alignmentLevel
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.setFrame(Self.centeredPatch(in: displayFrame), display: false)
        content.showsAlignmentTarget = true
        window.orderFrontRegardless()
    }

    func measure<T>(rgb: SIMD3<Double>? = nil, read: () async throws -> T) async throws -> T {
        do {
            try Task.checkCancellation()
            _ = try measurementScreen()
            if let rgb { update(rgb: rgb) }
            let configuration = measurementProtocol
            content.area = configuration.area
            content.showsAlignmentTarget = false
            if content.showsSurround {
                try checkPresentation()
            } else {
                try beginPresentation()
            }
            window.displayIfNeeded()
            try await presentation.settle(for: configuration.delay.duration)
            try checkPresentation()
            wasVisible = true
            let result = try await read()
            try checkPresentation()
            return result
        } catch {
            close()
            throw error
        }
    }

    private func beginPresentation() throws {
        guard NSApp.isActive, !NSApp.isHidden else {
            throw ArgumentError.invalid("Bring Argyll Studio to the foreground before measuring the display.")
        }
        try presentation.begin { [weak window] in window?.orderOut(nil) }
        priorKeyWindow = NSApp.keyWindow
        content.showsSurround = true
        window.level = .screenSaver
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.stationary, .ignoresCycle]
        window.onCancel = onCancel
        window.setFrame(displayFrame, display: false)
        window.makeKeyAndOrderFront(nil)
        wasVisible = patchIsVisible
        observePresentation()
    }

    private var patchIsVisible: Bool {
        window.isVisible && window.isOnActiveSpace && window.occlusionState.contains(.visible)
    }

    private func checkPresentation() throws {
        try Task.checkCancellation()
        _ = try measurementScreen()
        try presentation.check(isVisible: patchIsVisible && NSApp.isActive && !NSApp.isHidden)
    }

    private func observePresentation() {
        observe(NSWindow.didChangeOcclusionStateNotification, object: window) { patch in
            if patch.patchIsVisible {
                patch.wasVisible = true
            } else if patch.wasVisible {
                patch.interruptPresentation()
            }
        }
        observe(NSApplication.willHideNotification, object: NSApp) { $0.interruptPresentation() }
        observe(NSApplication.willResignActiveNotification, object: NSApp) { $0.interruptPresentation() }
        observe(NSWorkspace.activeSpaceDidChangeNotification, center: NSWorkspace.shared.notificationCenter) {
            $0.interruptPresentation()
        }
    }

    private func observe(_ name: Notification.Name, object: AnyObject? = nil, center: NotificationCenter = .default,
                         handle: @escaping (NativeDisplayPatch) -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { handle(self) }
            }
        }
        presentationObservers.append((center, token))
    }

    private func interruptPresentation() {
        _ = presentation.interrupt()
    }

    func refreshColorSpace() throws {
        window.colorSpace = try measurementScreen().colorSpace
        content.needsDisplay = true
    }

    func close() {
        for (center, token) in presentationObservers { center.removeObserver(token) }
        presentationObservers.removeAll()
        let restoreFocus = window.isKeyWindow && NSApp.isActive
        if content.showsSurround { presentation.end() }
        wasVisible = false
        window.orderOut(nil)
        window.onCancel = nil
        content.showsSurround = false
        if restoreFocus { priorKeyWindow?.makeKey() }
        priorKeyWindow = nil
    }

    private func measurementScreen() throws -> NSScreen {
        guard let screen = NSScreen.screens.first(where: { Self.id(of: $0) == displayID }), screen.frame == displayFrame else {
            throw ArgumentError.invalid("The display layout changed. Start a fresh measurement to keep the patch centered.")
        }
        return screen
    }
}

@MainActor
final class NativePatchPresentation {
    private var pendingDelay: Task<Void, Error>?
    private enum State { case idle, presenting, interrupted }
    private var state = State.idle
    private var hidePatch: (() -> Void)?
    private var quitPending = false
    private(set) var interruptedForQuit = false
    private let hideCursor: () -> Void
    private let restoreCursor: () -> Void

    init(hideCursor: @escaping () -> Void = { NSCursor.hide() },
         restoreCursor: @escaping () -> Void = { NSCursor.unhide() }) {
        self.hideCursor = hideCursor
        self.restoreCursor = restoreCursor
    }

    func begin(hidePatch: @escaping () -> Void = {}) throws {
        guard !quitPending else { throw ArgumentError.invalid("Close the quit confirmation before measuring.") }
        guard state == .idle else { return }
        self.hidePatch = hidePatch
        state = .presenting
        hideCursor()
    }

    // A pending meter read must fail its post-read check even if the user keeps working.
    // Block the next patch too, including one still waiting for the meter to connect.
    func setQuitPending(_ pending: Bool) {
        quitPending = pending
        interruptedForQuit = pending && interrupt()
    }

    func interrupt() -> Bool {
        guard state == .presenting else { return false }
        state = .interrupted
        pendingDelay?.cancel()
        restoreCursor()
        hidePatch?()
        hidePatch = nil
        return true
    }

    func end() {
        _ = interrupt()
        state = .idle
    }

    func settle(for duration: Duration) async throws {
        try Task.checkCancellation()
        try check()
        // Cancel only the wait on focus loss. The caller must still unwind any curve bypass.
        let delay = Task { try await Task.sleep(for: duration) }
        pendingDelay = delay
        defer { pendingDelay = nil }
        let result = await withTaskCancellationHandler {
            await delay.result
        } onCancel: {
            delay.cancel()
        }
        try Task.checkCancellation()
        try check()
        try result.get()
    }

    func check(isVisible: Bool = true) throws {
        guard state == .presenting, isVisible else {
            throw ArgumentError.invalid("The measurement patch was interrupted. Keep it visible and take a fresh reading.")
        }
    }
}

private final class NativePatchPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { onCancel != nil }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1b}", let onCancel {
            onCancel()
            return
        }
        super.sendEvent(event)
    }
}

final class NativePatchView: NSView {
    var rgb = SIMD3<Double>(repeating: 1) { didSet { needsDisplay = true } }
    var area: DirectPatchProtocol.Area = .ten { didSet { if oldValue != area { needsDisplay = true } } }
    var showsSurround = false {
        didSet { if showsSurround != oldValue { needsDisplay = true } }
    }
    var showsAlignmentTarget = false {
        didSet { if showsAlignmentTarget != oldValue { needsDisplay = true } }
    }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let patch = showsSurround ? NativeDisplayPatch.centeredPatch(in: bounds, area: area) : bounds
        if showsSurround {
            NSColor(deviceWhite: 0, alpha: 1).setFill()
            dirtyRect.fill()
        }
        NSColor(deviceRed: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1).setFill()
        dirtyRect.intersection(patch).fill()
        if showsAlignmentTarget { drawAlignmentTarget(in: patch) }
    }

    private func drawAlignmentTarget(in patch: NSRect) {
        let center = NSPoint(x: patch.midX, y: patch.midY)
        let span = min(patch.width, patch.height)
        let target = NSBezierPath()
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

        let crossbar = NSBezierPath()
        let arm = min(10, span * 0.07)
        crossbar.move(to: NSPoint(x: center.x - arm, y: center.y))
        crossbar.line(to: NSPoint(x: center.x + arm, y: center.y))
        crossbar.move(to: NSPoint(x: center.x, y: center.y - arm))
        crossbar.line(to: NSPoint(x: center.x, y: center.y + arm))
        NSColor.white.setStroke()
        crossbar.lineWidth = 3.5
        crossbar.stroke()
        NSColor.black.setStroke()
        crossbar.lineWidth = 1.5
        crossbar.stroke()
    }
}
