import AppKit
import ArgyllCore
import XCTest
@testable import ArgyllStudio

final class NativeDisplayPatchTests: XCTestCase {
    @MainActor
    func testAlignmentTargetIsCenteredAndLeavesUniformMeasurementPatches() throws {
        let patch = NativePatchView(frame: NSRect(x: 0, y: 0, width: 121, height: 101))
        patch.showsAlignmentTarget = true
        let whiteTarget = try render(patch)
        XCTAssertLessThan(try red(whiteTarget, x: 60, y: 50), 0.1)
        XCTAssertLessThan(try red(whiteTarget, x: 65, y: 50), 0.1)
        XCTAssertLessThan(try red(whiteTarget, x: 60, y: 55), 0.1)
        XCTAssertGreaterThan(try red(whiteTarget, x: 65, y: 55), 0.9)
        XCTAssertGreaterThan(try red(whiteTarget, x: 45, y: 50), 0.9)

        patch.rgb = .zero
        let darkTarget = try render(patch)
        XCTAssertGreaterThan(try red(darkTarget, x: 20, y: 50), 0.7)
        XCTAssertGreaterThan(try red(darkTarget, x: 100, y: 50), 0.7)

        patch.showsAlignmentTarget = false
        for level in [0.0, 0.06, 1.0] {
            patch.rgb = SIMD3(repeating: level)
            let measurement = try render(patch)
            for point in [(60, 50), (20, 50), (100, 50), (60, 10), (60, 90), (0, 0)] {
                XCTAssertEqual(try red(measurement, x: point.0, y: point.1), level, accuracy: 0.005)
            }
        }
        patch.showsAlignmentTarget = true
        XCTAssertLessThan(try red(render(patch), x: 60, y: 50), 0.1)
    }

    @MainActor
    func testL10WindowUsesTenPercentOfTheSelectedDisplayAtItsCenter() {
        for display in [NSRect(x: -2560, y: 90, width: 2560, height: 1440),
                        NSRect(x: 1700, y: -600, width: 900, height: 1600)] {
            let patch = NativeDisplayPatch.centeredPatch(in: display)
            XCTAssertEqual(patch.width * patch.height / (display.width * display.height), 0.1, accuracy: 1e-12)
            XCTAssertEqual(patch.midX, display.midX, accuracy: 1e-9)
            XCTAssertEqual(patch.midY, display.midY, accuracy: 1e-9)
            XCTAssertEqual(patch.width / patch.height, display.width / display.height, accuracy: 1e-12)
        }
    }

    @MainActor
    func testMeasurementKeepsTheCenterUniformAndTheSurroundBlackAcrossPatchChanges() throws {
        let patch = NativePatchView(frame: NSRect(x: 0, y: 0, width: 360, height: 200))
        patch.showsSurround = true
        let patches: [SIMD3<Double>] = [SIMD3(1, 1, 1), SIMD3(0.4, 0, 0), SIMD3(repeating: 0.06), .zero]
        for rgb in patches {
            patch.rgb = rgb
            let measurement = try render(patch)
            for (x, y) in [(180, 100), (140, 80), (218, 124)] {
                XCTAssertEqual(try red(measurement, x: x, y: y), rgb.x, accuracy: 0.005)
            }
            for (x, y) in [(0, 0), (120, 100), (240, 100), (180, 65), (180, 135), (359, 199)] {
                XCTAssertEqual(try red(measurement, x: x, y: y), 0, accuracy: 0.005)
            }
        }
    }

    @MainActor
    func testInterruptedPresentationStaysInvalidAfterVisibilityReturnsAndRestoresCursorOnce() throws {
        var hidden = 0
        var restored = 0
        let presentation = NativePatchPresentation(hideCursor: { hidden += 1 }, restoreCursor: { restored += 1 })
        try presentation.begin()
        try presentation.begin()
        XCTAssertEqual(hidden, 1)
        XCTAssertNoThrow(try presentation.check(isVisible: true))
        XCTAssertThrowsError(try presentation.check(isVisible: false))

        XCTAssertTrue(presentation.interrupt())
        XCTAssertThrowsError(try presentation.check(isVisible: true))
        XCTAssertFalse(presentation.interrupt())
        presentation.end()
        XCTAssertEqual(restored, 1)

        try presentation.begin()
        XCTAssertNoThrow(try presentation.check(isVisible: true))
        presentation.end()
        presentation.end()
        XCTAssertEqual(hidden, 2)
        XCTAssertEqual(restored, 2)
    }


    @MainActor
    func testInterruptAndCloseWakeSettlingAndRestoreBypassOnce() async throws {
        for close in [false, true] {
            var balance = 0, restores = 0, reads = 0
            let target = NativePatchPresentation(hideCursor: { balance += 1 }, restoreCursor: { balance -= 1 })
            let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in },
                                           verifyTable: { _ in }, restore: { restores += 1 })
            try target.begin()
            let start = ContinuousClock.now
            do {
                try await bypass.measure(gray: { _ in
                    Task { @MainActor in
                        if close { target.end() } else { _ = target.interrupt() }
                    }
                    try await target.settle(for: .seconds(60))
                    reads += 1
                    return 10
                }, { reads += 1 })
                XCTFail("An interrupted delay must abort the read")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("interrupted"))
            }
            target.end()
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
            XCTAssertEqual(restores, 1)
            XCTAssertEqual(balance, 0)
            XCTAssertEqual(reads, 0)
        }
    }

    @MainActor
    func testQuitInterruptsSettlingAndRestoresBypassBeforeAnyRead() async throws {
        var restores = 0, hidden = false
        let presentation = NativePatchPresentation(hideCursor: {}, restoreCursor: {})
        let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in },
                                       verifyTable: { _ in }, restore: { restores += 1 })
        try presentation.begin { hidden = true }
        do {
            try await bypass.measure(gray: { _ in
                Task { @MainActor in presentation.setQuitPending(true) }
                try await presentation.settle(for: .seconds(5))
                XCTFail("Quit should interrupt the settling delay")
                return 10
            }, { XCTFail("Do not publish a reading") })
            XCTFail("Interrupted measurement succeeded")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("interrupted"))
        }
        XCTAssertTrue(hidden)
        XCTAssertEqual(restores, 1)
        presentation.end()
        XCTAssertThrowsError(try presentation.begin())
        presentation.setQuitPending(false)
        XCTAssertNoThrow(try presentation.begin())
        presentation.end()
    }

    @MainActor
    func testParentCancellationStillCancelsSettling() async throws {
        let target = NativePatchPresentation(hideCursor: {}, restoreCursor: {})
        try target.begin()
        defer { target.end() }
        let task = Task { @MainActor in try await target.settle(for: .seconds(60)) }
        await Task.yield()
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor
    private func render(_ patch: NativePatchView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(patch.bounds.width),
                                                   pixelsHigh: Int(patch.bounds.height), bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        patch.draw(patch.bounds)
        return bitmap
    }

    private func red(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> Double {
        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        return Double(color.redComponent)
    }
}

extension NativeDisplayPatchTests {
    @MainActor
    func testCrosshairClearsBeforeSamplingAtEveryArea() throws {
        let view = NativePatchView(frame: NSRect(x: 0, y: 0, width: 401, height: 201))
        for area in DirectPatchProtocol.Area.allCases {
            view.area = area
            view.showsSurround = false
            view.showsAlignmentTarget = true
            let guide = try render(view)
            for (dx, dy) in [(0, 0), (6, 0), (-6, 0), (0, 6), (0, -6)] {
                XCTAssertLessThan(try red(guide, x: 200 + dx, y: 100 + dy), 0.1)
            }
            view.showsAlignmentTarget = false
            view.showsSurround = true
            let sample = try render(view)
            for y in 88...112 {
                for x in 188...212 {
                    XCTAssertGreaterThan(try red(sample, x: x, y: y), 0.99)
                }
            }
        }
    }

    @MainActor
    func testMeasurementAreaChangesWithoutChangingLevelOrPosition() throws {
        let frame = NSRect(x: -1920, y: 300, width: 1920, height: 1080)
        let view = NativePatchView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.showsSurround = true
        view.rgb = SIMD3(repeating: 0.6)
        for area in DirectPatchProtocol.Area.allCases {
            view.area = area
            let rect = NativeDisplayPatch.centeredPatch(in: frame, area: area)
            XCTAssertEqual(rect.midX, frame.midX, accuracy: 1e-9)
            XCTAssertEqual(rect.midY, frame.midY, accuracy: 1e-9)
            XCTAssertEqual(rect.width * rect.height / (frame.width * frame.height), area.fraction, accuracy: 1e-10)
            let image = try render(view)
            for x in [0, 40, 75, 120, 150, 200, 250, 280, 325, 360, 399] {
                let inside = abs(Double(x) + 0.5 - 200) < 200 * sqrt(area.fraction)
                XCTAssertEqual(try red(image, x: x, y: 100), inside ? 0.6 : 0, accuracy: 0.005)
            }
        }
    }
}
