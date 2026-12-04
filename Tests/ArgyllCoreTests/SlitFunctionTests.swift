import Foundation
import XCTest
@testable import ArgyllCore

final class SlitFunctionTests: XCTestCase {
    func testWavelengthDependentAsymmetricResponseImprovesSyntheticLineBeforeObserver() throws {
        let slit = try profile(short: [0.10, 0.45, 0.45], long: [0.20, 0.60, 0.20])
        let band = 21  // 450 nm on the fine grid.
        let fraction = (450.0 - 380.0) / (730.0 - 380.0)
        let intensity = 10.0
        var truth = Array(repeating: 0.0, count: NativeSpectralGrid.fine.sampleCount)
        truth[band] = intensity
        var measured = truth
        measured[band - 1] = intensity * (0.10 + 0.10 * fraction)
        measured[band] = intensity * (0.45 + 0.15 * fraction)
        measured[band + 1] = intensity * (0.45 - 0.25 * fraction)

        let expected = try CIE1931.reading(spectrum: truth, grid: .fine)
        let pair = try SlitFunctionComparison(spectrum: measured, slit: slit)
        XCTAssertEqual(pair.baseline.spectrum, measured)
        XCTAssertEqual(pair.corrected.spectralGrid, .fine)
        XCTAssertEqual(pair.corrected.slitFunctionID, slit.identifier)
        XCTAssertEqual(pair.corrected.slitCorrectionApplied, true)
        XCTAssertNil(pair.baseline.slitFunctionID)
        XCTAssertEqual(pair.profileSHA256, slit.sha256)
        XCTAssertGreaterThan(pair.corrected.spectrum[band], 0.9 * intensity)
        XCTAssertTrue(pair.corrected.spectrum.allSatisfy { $0.isFinite && $0 >= 0 })
        XCTAssertLessThan(chromaticityError(pair.corrected, expected),
                          0.35 * chromaticityError(pair.baseline, expected))
        XCTAssertLessThan(abs(pair.corrected.y - expected.y), abs(pair.baseline.y - expected.y))
    }

    func testIdentityProfilePreservesSpectrumAndDarkReading() throws {
        let slit = try profile(short: [0, 1, 0], long: [0, 1, 0])
        let samples = (0..<NativeSpectralGrid.fine.sampleCount).map { Double($0) / 500 }
        let pair = try SlitFunctionComparison(spectrum: samples, slit: slit)
        for (actual, expected) in zip(pair.corrected.spectrum, samples) {
            XCTAssertEqual(actual, expected, accuracy: 1e-14)
        }
        let dark = try SlitFunctionComparison(spectrum: Array(repeating: 0, count: samples.count), slit: slit)
        XCTAssertEqual(dark.corrected.y, 0)
        XCTAssertNil(dark.corrected.chromaticityX)
        XCTAssertEqual(dark.corrected.slitCorrectionApplied, false)
    }

    func testSignedDarkNoiseCannotCrossTheEmissiveMeterFloor() throws {
        let slit = try profile(short: [0.2, 0.6, 0.2], long: [0.2, 0.6, 0.2])
        let noise = (0..<NativeSpectralGrid.fine.sampleCount).map { $0.isMultiple(of: 2) ? 0.02 : -0.02 }
        let unconstrainedByFloor = try CIE1931.reading(spectrum: slit.corrected(noise), grid: .fine)
        XCTAssertGreaterThan(unconstrainedByFloor.y, unconstrainedByFloor.minimumChromaticityLuminance)

        let pair = try SlitFunctionComparison(spectrum: noise, slit: slit)
        XCTAssertLessThan(pair.baseline.y, pair.baseline.minimumChromaticityLuminance)
        let calibrated = try slit.emissiveReading(spectrum: noise)
        for reading in [pair.corrected, calibrated] {
            XCTAssertEqual(reading.y, pair.baseline.y)
            XCTAssertEqual(reading.spectrum, noise)
            XCTAssertNil(reading.chromaticityX)
            XCTAssertEqual(reading.slitFunctionID, slit.identifier)
            XCTAssertEqual(reading.slitCorrectionApplied, false)
        }
    }

    func testSignedDarkNoiseCannotCrossTheAmbientColourFloor() throws {
        let slit = try profile(short: [0.2, 0.6, 0.2], long: [0.2, 0.6, 0.2], mode: .ambient)
        let noise = (0..<NativeSpectralGrid.fine.sampleCount).map { $0.isMultiple(of: 2) ? 0.1 : -0.1 }
        let baseline = try CIE1931.tristimulus(spectrum: noise, grid: .fine)
        XCTAssertGreaterThan(try CIE1931.tristimulus(spectrum: slit.corrected(noise), grid: .fine).y, 1)

        let reading = try NativeAmbientReading(spectrum: noise, slitFunction: slit)
        XCTAssertEqual(reading.illuminanceLux, baseline.y)
        XCTAssertTrue(reading.isBelowColourReportingFloor)
        XCTAssertNil(reading.chromaticityX)
        XCTAssertEqual(reading.spectralIrradiance, noise)
        XCTAssertEqual(reading.slitCorrectionApplied, false)
    }

    func testFlatSwatchStaysFlatAtBothSpectralBoundaries() throws {
        let slit = try profile(short: [0.2, 0.6, 0.2], long: [0.1, 0.6, 0.3], spacing: 10, mode: .m2)
        let neutral = Array(repeating: 0.5, count: NativeSpectralGrid.standard.sampleCount)
        let corrected = try slit.corrected(neutral)
        for value in corrected { XCTAssertEqual(value, 0.5, accuracy: 1e-12) }
        let swatch = try ReflectiveSwatchReading(spectrum: corrected, condition: .m2)
        XCTAssertEqual(swatch.lab.y, 0, accuracy: 1e-12)
        XCTAssertEqual(swatch.lab.z, 0, accuracy: 1e-12)
        XCTAssertThrowsError(try profile(short: [0, 0, 1], long: [0, 0, 1], spacing: 10, mode: .m2))
    }

    func testRejectsWrongMeterInvalidProfilesAndInvalidSpectra() throws {
        let slit = try profile(short: [0.1, 0.8, 0.1], long: [0.2, 0.6, 0.2])
        XCTAssertNoThrow(try slit.validate(meterSerial: 42))
        XCTAssertThrowsError(try slit.validate(meterSerial: 43))
        XCTAssertThrowsError(try slit.corrected([1]))
        XCTAssertThrowsError(try slit.corrected(Array(repeating: .nan, count: 106)))
        XCTAssertThrowsError(try profile(short: [0, 1, 0], long: [0, -1, 2]))
        XCTAssertThrowsError(try profile(short: [0, 1, 0], long: [0, 0, 0]))
        XCTAssertThrowsError(try profile(short: [0, 1], long: [0, 1]))
        XCTAssertThrowsError(try profile(short: [0, 1, 0], long: [0, 0, 1, 0, 0]))
        XCTAssertThrowsError(try profile(short: [0, 1, 0], long: [0, 1, 0], end: 729))
        XCTAssertThrowsError(try profile(short: [0, 1, 0], long: [0, 1, 0], spacing: 10))
    }

    func testAmbientAndSwatchProfilesRequireTheirOwnMeasurementPath() throws {
        let ambient = try profile(short: [0.1, 0.7, 0.2], long: [0.1, 0.7, 0.2], mode: .ambient)
        XCTAssertNoThrow(try ambient.validate(meterSerial: 42, mode: .ambient))
        XCTAssertThrowsError(try ambient.validate(meterSerial: 42))
        let irradiance = Array(repeating: 1.0, count: NativeSpectralGrid.fine.sampleCount)
        let ambientReading = try NativeAmbientReading(spectrum: irradiance, slitFunction: ambient)
        XCTAssertEqual(ambientReading.spectralIrradiance.count, 106)
        XCTAssertEqual(ambientReading.slitFunctionID, ambient.identifier)
        XCTAssertEqual(ambientReading.slitCorrectionApplied, true)

        for condition in ReflectiveCondition.allCases {
            let mode = SlitFunction.Mode(condition: condition)
            let swatch = try profile(short: [0.1, 0.7, 0.2], long: [0.1, 0.7, 0.2], spacing: 10, mode: mode)
            XCTAssertNoThrow(try swatch.validate(meterSerial: 42, mode: mode))
            XCTAssertThrowsError(try swatch.validate(mode: .ambient))
            XCTAssertThrowsError(try swatch.corrected(irradiance))
            let reflectance = Array(repeating: 0.5, count: NativeSpectralGrid.standard.sampleCount)
            let reading = try ReflectiveSwatchReading(spectrum: swatch.corrected(reflectance), condition: condition,
                                                      slitFunctionID: swatch.identifier)
            XCTAssertEqual(reading.reflectance.count, 36)
            XCTAssertEqual(reading.slitFunctionID, swatch.identifier)
            XCTAssertTrue(reading.lab.x.isFinite)
        }
    }

    private func profile(short: [Double], long: [Double], end: Double = 730,
                         spacing: Double = 10.0 / 3.0, mode: SlitFunction.Mode? = nil) throws -> SlitFunction {
        var json: [String: Any] = [
            "version": 1, "meterSerial": 42, "offsetStepNanometers": spacing,
            "lines": [
                ["wavelengthNanometers": 380, "response": short],
                ["wavelengthNanometers": end, "response": long]
            ]
        ]
        if let mode { json["mode"] = mode.rawValue }
        return try SlitFunction(data: JSONSerialization.data(withJSONObject: json))
    }

    private func chromaticityError(_ reading: NativeMeterReading, _ reference: NativeMeterReading) -> Double {
        func uv(_ value: NativeMeterReading) -> SIMD2<Double> {
            SIMD2(4 * value.x, 9 * value.y) / (value.x + 15 * value.y + 3 * value.z)
        }
        let delta = uv(reading) - uv(reference)
        return hypot(delta.x, delta.y)
    }
}
