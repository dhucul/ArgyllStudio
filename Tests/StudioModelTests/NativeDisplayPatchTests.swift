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
        var presentation = NativePatchPresentation(hideCursor: { hidden += 1 }, restoreCursor: { restored += 1 })
        presentation.begin()
        presentation.begin()
        XCTAssertEqual(hidden, 1)
        XCTAssertNoThrow(try presentation.check(isVisible: true))
        XCTAssertThrowsError(try presentation.check(isVisible: false))

        XCTAssertTrue(presentation.interrupt())
        XCTAssertThrowsError(try presentation.check(isVisible: true))
        XCTAssertFalse(presentation.interrupt())
        presentation.end()
        XCTAssertEqual(restored, 1)

        presentation.begin()
        XCTAssertNoThrow(try presentation.check(isVisible: true))
        presentation.end()
        presentation.end()
        XCTAssertEqual(hidden, 2)
        XCTAssertEqual(restored, 2)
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
