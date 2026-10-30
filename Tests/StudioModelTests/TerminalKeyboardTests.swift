import XCTest
import AppKit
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
