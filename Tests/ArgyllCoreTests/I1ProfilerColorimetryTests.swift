import XCTest
@testable import ArgyllCore

final class I1ProfilerColorimetryTests: XCTestCase {
    func testIdenticalSpectrumKeepsBothXYZCalculations() throws {
        let spectrum = (0..<36).map { band -> Double in
            let wavelength = Double(380 + band * 10)
            func peak(_ center: Double, width: Double) -> Double {
                let offset = (wavelength - center) / width
                return exp(-0.5 * offset * offset)
            }
            return 0.0357417396848954 * peak(615, width: 10)
                + 0.03412338834015947 * peak(535, width: 14)
                + 0.05093060772379587 * peak(450, width: 7)
        }
        let direct = try CIE1931.reading(spectrum: spectrum)
        let white = WhiteReading(native: direct, instrument: "i1Pro 3 Plus")
        let comparison = try XCTUnwrap(white.i1ProfilerComparison)
        XCTAssertEqual(white.luminance, 1, accuracy: 0.000001)
        XCTAssertEqual(white.x, 0.31270, accuracy: 0.000001)
        XCTAssertEqual(white.y, 0.32900, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(white.cct), 6504.37, accuracy: 0.02)
        XCTAssertEqual(comparison.directXYZ, direct.xyz)
        XCTAssertEqual(comparison.modeledXYZ.y, 0.93810546, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(comparison.modeledXY).x, 0.31239, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(comparison.chromaticityDifference), 0.0005411, accuracy: 0.000001)
        XCTAssertEqual(try JSONDecoder().decode(WhiteReading.self, from: JSONEncoder().encode(white)), white)

        var previousReading = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(white)) as? [String: Any])
        previousReading.removeValue(forKey: "i1ProfilerComparison")
        let previousData = try JSONSerialization.data(withJSONObject: previousReading)
        XCTAssertNil(try JSONDecoder().decode(WhiteReading.self, from: previousData).i1ProfilerComparison)
    }

    func testRobertsonAndSpectrumRequirements() throws {
        let d65 = SIMD2(0.3127, 0.3290)
        XCTAssertEqual(try XCTUnwrap(I1ProfilerColorimetry.correlatedColorTemperature(xy: d65)), 6503.7072, accuracy: 0.001)
        XCTAssertNil(I1ProfilerColorimetry.correlatedColorTemperature(xy: SIMD2(0.9, 0.9)))
        let flat = Array(repeating: 1.0, count: 36)
        XCTAssertEqual(try XCTUnwrap(I1ProfilerColorimetry.emissiveXYZ(spectrum: flat)).y, 68.3, accuracy: 0.000001)
        XCTAssertNil(I1ProfilerColorimetry.emissiveXYZ(spectrum: Array(flat.dropLast())))
        let fine = try CIE1931.reading(spectrum: Array(repeating: 1.0, count: 106), grid: .fine)
        XCTAssertNil(WhiteReading(native: fine, instrument: "i1Pro 3 Plus").i1ProfilerComparison)
        let dim = try CIE1931.reading(spectrum: flat.map { $0 / 1000 })
        XCTAssertNil(WhiteReading(native: dim, instrument: "i1Pro 3 Plus").i1ProfilerComparison)
    }

    func testOptionalTargetOnlyChangesTheWhitePointInput() throws {
        var settings = CalibrationSettings()
        settings.workflow = .detailed
        let original = try settings.plan(base: "monitor")
        XCTAssertTrue(original[0].arguments.contains("-t6500"))

        settings.i1ProfilerWhitePoint = .d65
        let selected = try settings.plan(base: "monitor")
        XCTAssertEqual(selected[0].arguments, original[0].arguments.map { argument in
            argument == "-t6500" ? "-w0.312711000,0.329008000" : argument
        })
        XCTAssertEqual(selected.dropFirst().map(\.arguments), original.dropFirst().map(\.arguments))

        let target = MonitorCalibrationTarget(luminance: 120, i1ProfilerWhitePoint: .d65, tone: .gamma22)
        XCTAssertEqual(target.whitePoint, .d65)
        XCTAssertEqual(Chromaticity.xy(target.unitWhiteXYZ(measured: .zero))?.x ?? 0, 0.312711, accuracy: 1e-10)
        XCTAssertNotEqual(I1ProfilerWhitePoint.d65.calibrationChromaticity, I1ProfilerWhitePoint.daylight6500.calibrationChromaticity)

        settings.observer = "2015_2"
        XCTAssertThrowsError(try settings.plan(base: "monitor"))
        settings.i1ProfilerWhitePoint = .native
        XCTAssertFalse(try settings.plan(base: "monitor")[0].arguments.contains { $0.hasPrefix("-w") || $0.hasPrefix("-t") })
    }
}
