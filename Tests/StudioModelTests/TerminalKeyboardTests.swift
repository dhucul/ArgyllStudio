import XCTest
import AppKit
import SwiftUI
import ArgyllCore
@testable import ArgyllStudio

final class TerminalKeyboardTests: XCTestCase {
    private func event(_ characters: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: keyCode)!
    }

    func testKeysAreEncodedAsTerminalInputAndCopyShortcutIsPreserved() {
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("a")), "a")
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("7", keyCode: 26)), "7")
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("\r", keyCode: 36)), "\n")
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("", keyCode: 53)), "\u{1b}")
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("c", keyCode: 8, modifiers: .control)), "\u{3}")
        XCTAssertEqual(TerminalKeyInput.bytes(for: event("d", keyCode: 2, modifiers: .control)), "\u{4}")
        XCTAssertNil(TerminalKeyInput.bytes(for: event("c", keyCode: 8, modifiers: .command)))
    }

    @MainActor
    func testConsoleFollowsLatestOutputThroughBurstsFocusAndResize() async throws {
        let text = String(repeating: "Long output ", count: 300) + "\n" + (1...250).map { "Patch \($0) of 250\n" }.joined()
        let fixture = ConsoleScrollFixture(text: text)
        defer { fixture.window.close() }
        try await waitForScroll(fixture) { $0.isAtLatestOutput }
        let scroll = try XCTUnwrap(fixture.scrollView)
        let document = try XCTUnwrap(scroll.documentView as? TerminalTextView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height * 5)
        scroll.contentView.scroll(to: NSPoint(x: 200, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)

        for patch in 251...300 { fixture.state.text += "Patch \(patch) of 300\n" }
        fixture.state.text += "Place instrument on test window. Hit any key to continue:\n"
        fixture.state.focusRequest += 1
        try await waitForScroll(fixture) {
            $0.isAtLatestOutput && ($0.scrollView?.documentView as? NSTextView)?.string.contains("Hit any key") == true
                && abs($0.scrollView?.contentView.bounds.minX ?? -1) < 1
        }
        fixture.window.setContentSize(NSSize(width: 520, height: 220))
        try await waitForScroll(fixture) {
            $0.isAtLatestOutput && ($0.scrollView?.contentView.bounds.height ?? 0) > 150
        }
    }

    @MainActor
    func testConsoleCanPauseAndResumeFollowingWithoutWaitingForNewText() async throws {
        let fixture = ConsoleScrollFixture(text: (1...250).map { "Line \($0)\n" }.joined())
        defer { fixture.window.close() }
        try await waitForScroll(fixture) { $0.isAtLatestOutput }
        fixture.state.follow = false
        try await waitForScroll(fixture) { $0.scrollView?.followsOutput == false }
        let scroll = try XCTUnwrap(fixture.scrollView)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        fixture.state.text += "Newest prompt\n"
        try await waitForScroll(fixture) {
            ($0.scrollView?.documentView as? NSTextView)?.string.contains("Newest prompt") == true
        }
        XCTAssertLessThan(abs(scroll.contentView.bounds.minY), 1, "Paused following must leave earlier output in view")
        fixture.state.follow = true
        try await waitForScroll(fixture) { $0.isAtLatestOutput }
        XCTAssertEqual((scroll.documentView as? NSTextView)?.string, fixture.state.text)
    }

    @MainActor
    private func waitForScroll(_ fixture: ConsoleScrollFixture, condition: (ConsoleScrollFixture) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            fixture.host.layoutSubtreeIfNeeded()
            if condition(fixture) {
                try await Task.sleep(nanoseconds: 30_000_000)
                fixture.host.layoutSubtreeIfNeeded()
                if condition(fixture) { return }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Console did not reach the expected scroll position")
    }

    @MainActor
    func testKeyboardEventReachesARealTerminalAtTheReferenceCalibrationPrompt() async throws {
        let runner = TerminalRunner(), done = expectation(description: "Keyboard input completes prompt")
        let view = TerminalTextView(frame: .zero)
        view.capturesInput = true
        view.inputHandler = runner.send
        var output = "", sent = false, exitCode: Int32?
        let script = "import os,tty; tty.setraw(0); print('Place the instrument on its reflective white reference S/N 0000000,\\n and then hit any key to continue,\\n or hit Esc or Q to abort:',flush=True); c=os.read(0,1); print('KEY='+c.decode(),flush=True)"
        try runner.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script], directory: FileManager.default.temporaryDirectory,
            output: { value in
                output += value
                if output.contains("abort:"), !sent { sent = true; view.keyDown(with: self.event("a")) }
            }, completion: { code in exitCode = code; done.fulfill() })
        await fulfillment(of: [done], timeout: 10)
        if runner.isRunning { runner.cancel() }
        XCTAssertEqual(exitCode, 0, output)
        XCTAssertTrue(output.contains("KEY=a"), output)
    }
}

@MainActor
private final class ConsoleScrollState: ObservableObject {
    @Published var text = ""
    @Published var follow = true
    @Published var focusRequest = 0
}

private struct ConsoleScrollTestView: View {
    @ObservedObject var state: ConsoleScrollState
    var body: some View {
        TerminalOutputView(text: state.text, follow: state.follow, running: true, waitingForInput: true,
                           focusRequest: state.focusRequest, onInput: { _ in })
    }
}

@MainActor
private final class ConsoleScrollFixture {
    let state: ConsoleScrollState
    let window: NSWindow
    let host: NSHostingView<ConsoleScrollTestView>

    init(text: String) {
        _ = NSApplication.shared
        state = ConsoleScrollState()
        state.text = text
        host = NSHostingView(rootView: ConsoleScrollTestView(state: state))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 140), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    var scrollView: TerminalScrollView? {
        func find(in view: NSView) -> TerminalScrollView? {
            if let scroll = view as? TerminalScrollView { return scroll }
            for child in view.subviews { if let scroll = find(in: child) { return scroll } }
            return nil
        }
        return find(in: host)
    }

    var isAtLatestOutput: Bool {
        guard let scroll = scrollView, let document = scroll.documentView,
              document.bounds.height > scroll.contentView.bounds.height else { return false }
        return scroll.contentView.bounds.maxY >= document.bounds.maxY - 2
    }
}
