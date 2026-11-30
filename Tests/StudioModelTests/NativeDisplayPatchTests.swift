import AppKit
import XCTest
@testable import ArgyllStudio

final class NativeDisplayPatchTests: XCTestCase {
    @MainActor
    func testAlignmentTargetIsCenteredAndLeavesUniformMeasurementPatches() throws {
        let patch = NativePatchView(frame: NSRect(x: 0, y: 0, width: 121, height: 101))
        patch.showsAlignmentTarget = true
        let whiteTarget = try render(patch)
        XCTAssertLessThan(try red(whiteTarget, x: 60, y: 50), 0.1)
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
