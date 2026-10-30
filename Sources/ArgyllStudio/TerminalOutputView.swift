import AppKit
import SwiftUI

enum TerminalKeyInput {
    static func bytes(for event: NSEvent) -> String? {
        guard !event.modifierFlags.contains(.command) else { return nil }
        if event.modifierFlags.contains(.control), let scalar = event.charactersIgnoringModifiers?.uppercased().unicodeScalars.first,
           scalar.value >= 64, scalar.value <= 95, let control = UnicodeScalar(scalar.value & 0x1f) {
            return String(control)
        }
        switch event.keyCode {
        case 36, 76: return "\n"
        case 53: return "\u{1b}"
        case 48: return "\t"
        case 51: return "\u{7f}"
        case 117: return "\u{1b}[3~"
        case 123: return "\u{1b}[D"
        case 124: return "\u{1b}[C"
        case 125: return "\u{1b}[B"
        case 126: return "\u{1b}[A"
        case 115: return "\u{1b}[H"
        case 119: return "\u{1b}[F"
        case 116: return "\u{1b}[5~"
        case 121: return "\u{1b}[6~"
        default: return event.characters.flatMap { $0.isEmpty ? nil : $0 }
        }
    }
}

final class TerminalTextView: NSTextView {
    var capturesInput = false
    var inputHandler: (String) -> Void = { _ in }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if capturesInput, let bytes = TerminalKeyInput.bytes(for: event) {
            inputHandler(bytes)
        } else {
            super.keyDown(with: event)
        }
    }
}

struct TerminalOutputView: NSViewRepresentable {
    var text: String
    var follow: Bool
    var running: Bool
    var waitingForInput: Bool
    var focusRequest: Int
    var onInput: (String) -> Void

    final class Coordinator {
        weak var view: TerminalTextView?
        var monitor: Any?
        var waiting = false
        var running = false
        var lastFocusRequest = -1
        var input: (String) -> Void = { _ in }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.drawsBackground = true
        let view = TerminalTextView(frame: .zero)
        view.isEditable = false; view.isSelectable = true; view.isRichText = false
        view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textColor = .white.withAlphaComponent(0.78)
        view.backgroundColor = NSColor(Palette.background)
        view.insertionPointColor = NSColor(Palette.accent)
        view.textContainerInset = NSSize(width: 15, height: 8)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.containerSize = view.maxSize
        view.textContainer?.widthTracksTextView = false
        view.setAccessibilityLabel("Argyll command output. Click here to type keys directly to the running command.")
        scroll.documentView = view
        context.coordinator.view = view
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            guard let coordinator, coordinator.running, coordinator.waiting, NSApp.isActive,
                  let view = coordinator.view, let window = view.window, NSApp.keyWindow === window else { return event }
            // Keep ordinary text editing and Copy/Paste shortcuts intact. The output
            // view handles its own keys; this also covers a focused Continue button.
            if let editor = window.firstResponder as? NSTextView, editor.isEditable || editor === view { return event }
            guard let bytes = TerminalKeyInput.bytes(for: event) else { return event }
            coordinator.input(bytes)
            return nil
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TerminalTextView else { return }
        let display = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if view.string != display {
            view.string = display
            if follow { view.scrollToEndOfDocument(nil) }
        }
        let starting = running && !context.coordinator.running
        view.capturesInput = running; view.inputHandler = onInput
        context.coordinator.running = running
        context.coordinator.waiting = waitingForInput
        context.coordinator.input = onInput
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            if running {
                DispatchQueue.main.async { [weak view] in
                    guard let view, view.capturesInput, let window = view.window else { return }
                    if !starting, let editor = window.firstResponder as? NSTextView, editor.isEditable { return }
                    window.makeFirstResponder(view)
                }
            }
        }
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor); coordinator.monitor = nil }
    }
}
