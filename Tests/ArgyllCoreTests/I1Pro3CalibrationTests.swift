import XCTest
@testable import ArgyllCore

final class I1Pro3CalibrationTests: XCTestCase {
    private let limits = I1Pro3DarkLimits(fixed: 30, variable: 100, saturation: 50_000)

    private func frame(_ delta: Double, shield: Double = 11_000) -> [Double] {
        [shield] + Array(repeating: shield + delta, count: 128)
    }

    func testShieldClippingPrecedesAveragingAndIgnoresUnusedWord() throws {
        var bytes = [UInt8](repeating: 0, count: 268)
        for channel in 0..<5 { bytes[2 * channel] = UInt8(10 + channel) }
        bytes[10] = 255
        bytes[11] = 255
        bytes[12] = 42
        let decoded = try NativeI1Pro3Plus.decodeSensorFrame(bytes, offset: 0)
        XCTAssertEqual(decoded.count, 129)
        XCTAssertEqual(decoded[0], 12)
        XCTAssertEqual(decoded[1], 42)
        for channel in 0..<5 {
            var clipped = bytes
            clipped[2 * channel] = 255
            clipped[2 * channel + 1] = 255
            XCTAssertThrowsError(try NativeI1Pro3Plus.decodeSensorFrame(clipped, offset: 0))
        }
    }

    func testIncompleteDetectorFrameAndInvalidOffsets() {
        let bytes = [UInt8](repeating: 0, count: 267)
        for offset in [-1, 0, Int.max] {
            XCTAssertThrowsError(try NativeI1Pro3Plus.decodeSensorFrame(bytes, offset: offset))
        }
    }

    func testReflectivePacketsRejectClippedVisibleAndUVShields() {
        for offset in [12, 284] {
            var packet = Data(repeating: 0, count: 564)
            packet[offset] = 255
            packet[offset + 1] = 255
            XCTAssertThrowsError(try NativeI1Pro3Plus.decodeReflectiveBurst(packet, count: 1))
        }
    }

    func testDarkFrameUsesOwnShieldAndPreservesValidMean() throws {
        let burst = [frame(20), frame(-2, shield: 11_200)]
        let mean = try limits.average(burst, exposure: 0.003, placement: "")
        XCTAssertEqual(mean, frame(9, shield: 11_100))
    }

    func testIsolatedBrightDarkFramesCannotHideInBurstMean() {
        // In each case the combined mean would pass the exposure limit.
        var short = Array(repeating: frame(0), count: 138)
        short[67] = frame(3_000)
        XCTAssertThrowsError(try limits.average(short, exposure: 0.0025, placement: ""))
        XCTAssertThrowsError(try limits.average([frame(310), frame(110)], exposure: 2, placement: ""))
        let reference = [frame(0), frame(0), frame(0), frame(40)]
        XCTAssertThrowsError(try limits.average(reference, exposure: 0.1, placement: ""))
    }

    func testDarkPixelSaturationAfterShieldSubtractionAndAtADCMaximum() {
        // Allow a high mean to isolate the two pixel limits.
        let permissive = I1Pro3DarkLimits(fixed: 600, variable: 0, saturation: 50_000)
        var dark = frame(0)
        dark[128] = 60_999
        XCTAssertNoThrow(try permissive.average([dark], exposure: 2, placement: ""))
        for value in [61_000.0, 63_000.0] {
            dark[128] = value
            XCTAssertThrowsError(try permissive.average([frame(0), dark], exposure: 2, placement: ""))
        }
        var clipped = frame(0, shield: 16_000)
        clipped[1] = 65_535
        XCTAssertThrowsError(try permissive.average([clipped], exposure: 2, placement: ""))
    }

    func testMissingOrInvalidDarkData() {
        for burst in [[], [[]], [Array(frame(0).dropLast())], [frame(.nan)], [frame(0, shield: .infinity)]] {
            XCTAssertThrowsError(try limits.average(burst, exposure: 2, placement: ""))
        }
        for duration in [0.0, -1, .nan, .infinity] {
            XCTAssertThrowsError(try limits.average([frame(0)], exposure: duration, placement: ""))
        }
    }

    private let wavelengths = (0..<128).map { 350.0 + Double($0) * 3 }

    private func peak(radius: Double) -> [Double] {
        (0..<128).map { max(0, 1_000 * (1 - abs(Double($0) - 65) / radius)) }
    }

    func testReferenceWidthInterpolatesCrossingsAndIncludesToleranceEndpoints() {
        for radius in [9.5, 10, 10.5] {
            XCTAssertNoThrow(try I1Pro3Factory.validateReferenceWidth(
                peak(radius: radius), wavelengths: wavelengths, nominal: 30, tolerance: 1.5))
        }
        for radius in [9.4, 10.6] {
            XCTAssertThrowsError(try I1Pro3Factory.validateReferenceWidth(
                peak(radius: radius), wavelengths: wavelengths, nominal: 30, tolerance: 1.5))
        }
    }

    func testReferenceWidthRequiresTwoCrossingsAndOrderedWavelengths() {
        var damaged = wavelengths
        damaged[20] = damaged[19]
        XCTAssertThrowsError(try I1Pro3Factory.validateReferenceWidth(
            peak(radius: 10), wavelengths: damaged, nominal: 30, tolerance: 1))
        for signal in [[], [Double](repeating: 1_000, count: 128), [Double](repeating: .nan, count: 128)] {
            XCTAssertThrowsError(try I1Pro3Factory.validateReferenceWidth(
                signal, wavelengths: wavelengths, nominal: 30, tolerance: 1))
        }
    }
}
