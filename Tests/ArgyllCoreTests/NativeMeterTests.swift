import XCTest
@testable import ArgyllCore

final class NativeMeterTests: XCTestCase {
    func testCIEObserverConvertsEqualEnergySpectrumToAbsoluteXYZ() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: 1, count: 36))
        XCTAssertEqual(reading.y, 72.98, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityX), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityY), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(reading.spectrum.count, 36)
    }

    func testBelowRangeSpectrumRetainsSignedLuminanceAndWithholdsChromaticity() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: -0.001, count: 36))
        XCTAssertEqual(reading.y, -0.07298, accuracy: 0.00005)
        XCTAssertNil(reading.chromaticityX)
        XCTAssertNil(reading.chromaticityY)
        let stored = WhiteReading(native: reading, instrument: "X-Rite i1Pro3 Plus")
        XCTAssertEqual(stored.chromaticityReliable, false)
        XCTAssertEqual(stored.luminance, reading.y)
        let csv = WhiteReading.csv([stored])
        XCTAssertTrue(csv.contains(",cd/m²,,,,X-Rite i1Pro3 Plus,"))
    }

    func testInvalidCalibrationMemoryAndSpectrumAreRejected() {
        XCTAssertThrowsError(try I1Pro3Factory(data: Data(repeating: 0, count: 16_384)))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: [1, 2, 3]))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: Array(repeating: .infinity, count: 36)))
    }
}
