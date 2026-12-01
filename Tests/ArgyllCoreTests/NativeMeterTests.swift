import XCTest
@testable import ArgyllCore

final class NativeMeterTests: XCTestCase {
    func testWavelengthCalibrationRequiresThreeConsistentReferences() throws {
        XCTAssertEqual(try NativeI1Pro3Plus.stableWavelengthShift([-0.02, -0.06, -0.04]), -0.04, accuracy: 1e-12)
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04, 0.46]))
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04, .nan]))
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04]))
    }

    func testUSBColorimeterSerialComesFromTheConnectedUnit() {
        var reply = [UInt8](repeating: 0, count: 64)
        let serial = Array("CB123456".utf8)
        reply.replaceSubrange(16..<(16 + serial.count), with: serial)
        XCTAssertEqual(NativeI1DisplayPro.serialNumber(in: reply), "CB123456")
        let dotted = Array("MODEL.1234.AB.005678".utf8)
        reply.replaceSubrange(16..<(16 + dotted.count), with: dotted)
        XCTAssertEqual(NativeI1DisplayPro.serialNumber(in: reply), "MODEL.1234.AB.005678")
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: Array(repeating: 0x2e, count: 64)))
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: Array(repeating: 0x30, count: 64)))
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: [0, 8]))
    }
    func testCIEObserverConvertsEqualEnergySpectrumToAbsoluteXYZ() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: 1, count: 36))
        XCTAssertEqual(reading.y, 72.98, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityX), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityY), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(reading.spectrum.count, 36)
    }

    func testFineGridPreservesTheCIEScaleAndRecordsItsSampling() throws {
        let standard = try CIE1931.reading(spectrum: Array(repeating: 1, count: NativeSpectralGrid.standard.sampleCount))
        let fine = try CIE1931.reading(spectrum: Array(repeating: 1, count: NativeSpectralGrid.fine.sampleCount), grid: .fine)
        XCTAssertEqual(fine.x, standard.x, accuracy: 1e-10)
        XCTAssertEqual(fine.y, standard.y, accuracy: 1e-10)
        XCTAssertEqual(fine.z, standard.z, accuracy: 1e-10)
        XCTAssertEqual(fine.spectrum.count, 106)
        XCTAssertEqual(fine.spectralGrid, .fine)
        XCTAssertEqual(WhiteReading(native: fine, instrument: "i1Pro 3 Plus").method, "Direct USB · 3.33 nm")
        let encoded = try JSONEncoder().encode(fine)
        XCTAssertEqual(try JSONDecoder().decode(NativeMeterReading.self, from: encoded).spectralGrid, .fine)
        let legacy = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        var untagged = try XCTUnwrap(legacy)
        untagged.removeValue(forKey: "spectralGrid")
        let legacyData = try JSONSerialization.data(withJSONObject: untagged)
        XCTAssertNil(try JSONDecoder().decode(NativeMeterReading.self, from: legacyData).spectralGrid)
    }

    func testFineGridReconstructsTheDetectorCurveAndUsesFactoryCorrections() {
        let wavelength = (0..<128).map { 351 + Double($0) * 3.5 }
        let standardCount = NativeSpectralGrid.standard.sampleCount
        let flat = Array(repeating: 2.0, count: wavelength.count)
        let gains = (0..<standardCount).map { 1 + Double($0) / 100 }
        var stray = Array(repeating: 0.0, count: standardCount * standardCount)
        for band in 0..<standardCount {
            stray[band * standardCount + (band + 1) % standardCount] = Double(band) / 1000
        }
        let calibrated = I1Pro3Factory.reconstructSpectra(detector: flat, wavelengths: wavelength,
                                                           gains: gains, strayLight: stray, includeFine: true)
        let standardIndex = 15
        let expectedStandard = (2 + 2 * Double(standardIndex) / 1000) * gains[standardIndex]
        XCTAssertEqual(calibrated.standard[standardIndex], expectedStandard, accuracy: 1e-10)
        let fineIndex = 46
        let coarsePosition = Double(fineIndex) / 3
        let expectedFine = (2 + 2 * coarsePosition / 1000) * (1 + coarsePosition / 100)
        XCTAssertEqual(calibrated.fine[fineIndex], expectedFine, accuracy: 1e-10)

        let peak = wavelength.map { exp(-pow(($0 - 533.3) / 4, 2)) }
        let unityGains = Array(repeating: 1.0, count: standardCount)
        let zeroStray = Array(repeating: 0.0, count: stray.count)
        let spectra = I1Pro3Factory.reconstructSpectra(detector: peak, wavelengths: wavelength,
                                                        gains: unityGains, strayLight: zeroStray, includeFine: true)
        let standardOnly = I1Pro3Factory.reconstructSpectra(detector: peak, wavelengths: wavelength,
                                                             gains: unityGains, strayLight: zeroStray, includeFine: false)
        XCTAssertEqual(spectra.standard, standardOnly.standard)
        XCTAssertTrue(standardOnly.fine.isEmpty)
        XCTAssertGreaterThan(spectra.fine[fineIndex], max(spectra.standard[15], spectra.standard[16]))
    }

    func testBelowRangeSpectrumRetainsSignedLuminanceAndWithholdsChromaticity() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: -0.001, count: 36))
        XCTAssertEqual(reading.y, -0.07298, accuracy: 0.00005)
        XCTAssertNil(reading.chromaticityX)
        XCTAssertNil(reading.chromaticityY)
        let stored = WhiteReading(native: reading, instrument: "X-Rite i1Pro3 Plus")
        XCTAssertEqual(stored.chromaticityReliable, false)
        XCTAssertEqual(stored.luminance, reading.y)
        XCTAssertNil(stored.cct)
        let csv = WhiteReading.csv([stored])
        XCTAssertTrue(csv.contains(",cd/m²,,,,X-Rite i1Pro3 Plus,"))
    }

    func testNativeWhiteReadoutUsesAbsoluteYAndCIEColorTemperature() throws {
        let whitePoints: [(x: Double, y: Double, kelvin: Double)] = [
            (0.31271, 0.32902, 6504), // CIE D65
            (0.44757, 0.40745, 2856)  // CIE illuminant A
        ]
        for point in whitePoints {
            for luminance in [1.0, 120.0] {
                let total = luminance / point.y
                let raw = NativeMeterReading(x: point.x * total, y: luminance, z: (1 - point.x - point.y) * total,
                                             spectrum: [], minimumChromaticityLuminance: 0)
                let reading = WhiteReading(native: raw, instrument: "Direct USB meter")
                XCTAssertEqual(reading.luminance, luminance)
                XCTAssertEqual(reading.luminanceUnit, "cd/m²")
                XCTAssertEqual(reading.x, point.x, accuracy: 1e-12)
                XCTAssertEqual(reading.y, point.y, accuracy: 1e-12)
                XCTAssertEqual(try XCTUnwrap(reading.cct), point.kelvin, accuracy: 2)
            }
        }
    }

    func testNativeReadoutWithholdsCCTForSaturatedColorAndChromaticityForInvalidXYZ() {
        let green = NativeMeterReading(x: 0.265, y: 0.690, z: 0.045,
                                       spectrum: [], minimumChromaticityLuminance: 0)
        let greenReading = WhiteReading(native: green, instrument: "Direct USB meter")
        XCTAssertEqual(greenReading.chromaticityReliable, true)
        XCTAssertNil(greenReading.cct)

        for xyz in [SIMD3<Double>(-0.01, 0.1, 0.1), SIMD3(0.1, 0, 0.1), SIMD3(.infinity, 1, 1)] {
            let raw = NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z,
                                         spectrum: [], minimumChromaticityLuminance: 0)
            let reading = WhiteReading(native: raw, instrument: "Direct USB meter")
            XCTAssertEqual(reading.chromaticityReliable, false)
            XCTAssertNil(reading.cct)
        }
    }

    func testInvalidCalibrationMemoryAndSpectrumAreRejected() {
        XCTAssertThrowsError(try I1Pro3Factory(data: Data(repeating: 0, count: 16_384)))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: [1, 2, 3]))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: Array(repeating: .infinity, count: 36)))
    }
}
