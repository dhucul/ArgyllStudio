import XCTest
import simd
@testable import ArgyllCore

final class MonitorCorrelationTests: XCTestCase {
    func testRecoversMatrixFromAbsoluteXYZAndWithholdsNearBlack() throws {
        let samples: [(Double, Double, Double, SIMD3<Double>)] = [
            (100, 0, 0, SIMD3(10, 2, 1)), (0, 100, 0, SIMD3(1, 15, 2)),
            (0, 0, 100, SIMD3(1, 2, 20)), (100, 100, 100, SIMD3(12, 19, 23)),
            (6, 6, 6, SIMD3(0.37, 0.38, 0.39)), (0, 0, 0, SIMD3(0.001, 0.001, 0.001)),
            (0, 0, 0, SIMD3(0.003, 0.003, 0.003))
        ]
        func corrected(_ v: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(1.05 * v.x + 0.02 * v.y, 0.01 * v.x + 0.94 * v.y + 0.03 * v.z, 1.08 * v.z - 0.01 * v.x)
        }
        let rawRows = samples.map { ($0.0, $0.1, $0.2, $0.3) }
        let referenceRows = samples.reversed().map { r, g, b, xyz in
            (r, g, b, r == 0 && g == 0 && b == 0 ? xyz * 25 : corrected(xyz))
        }
        let reference = try MonitorMeasurements(text: table(referenceRows, reference: true, whiteY: 37))
        let colorimeter = try MonitorMeasurements(text: table(rawRows, reference: false, whiteY: nil))
        let result = try MonitorCorrelation(reference: reference, colorimeter: colorimeter)
        XCTAssertEqual(result.fitPatchCount, 4)
        XCTAssertEqual(result.validation.count, 2)
        XCTAssertEqual(result.validationCount, 1)
        let black = try XCTUnwrap(result.validation.first)
        XCTAssertEqual(black.referenceCount, 2)
        XCTAssertTrue(black.isBelowReferenceRange)
        XCTAssertNil(black.correctedChromaticityError)
        XCTAssertGreaterThan(try XCTUnwrap(black.referenceYDeviation), 0.03)
        let errors = try XCTUnwrap(result.nearBlackLuminanceError)
        XCTAssertGreaterThan(errors.raw, 0.001)
        XCTAssertEqual(errors.corrected, 0, accuracy: 1e-12)
        let xyz = SIMD3(3.0, 4.0, 5.0)
        XCTAssertLessThan(distance(result.corrected(xyz), corrected(xyz)), 1e-11)
        let ccmx = try result.ccmx(name: "Test", display: "LCD", technology: "LCD", refresh: "n",
                                   reference: reference, colorimeter: colorimeter)
        let document = try CorrectionDocument(text: ccmx)
        XCTAssertEqual(document.metadata["DISPLAY_TYPE_BASE_ID"], "1")
        XCTAssertEqual(document.metadata["DISPLAY_TYPE_REFRESH"], "NO")
        XCTAssertEqual(try XCTUnwrap(document.matrix)[1][2], 0.03, accuracy: 1e-12)
        XCTAssertTrue(result.validationCSV.contains("Below reference range"))
    }

    func testRejectsMismatchedAndRankDeficientCharts() throws {
        let rows = (1...4).map { index -> (Double, Double, Double, SIMD3<Double>) in
            let code = Double(index * 25)
            return (code, code, code, SIMD3(repeating: Double(index)))
        }
        let reference = try MonitorMeasurements(text: table(rows, reference: true, whiteY: nil))
        let colorimeter = try MonitorMeasurements(text: table(rows, reference: false, whiteY: nil))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: colorimeter)) {
            XCTAssertTrue($0.localizedDescription.contains("independent color channels"))
        }
        let incomplete = try MonitorMeasurements(text: table(Array(rows.dropLast()), reference: false, whiteY: nil))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: incomplete)) {
            XCTAssertTrue($0.localizedDescription.contains("same RGB patches"))
        }
    }

    private func table(_ rows: [(Double, Double, Double, SIMD3<Double>)], reference: Bool, whiteY: Double?) -> String {
        let scale = whiteY.map { 100 / $0 } ?? 1
        let body = rows.map { r, g, b, xyz in
            "\(r) \(g) \(b) \(xyz.x * scale) \(xyz.y * scale) \(xyz.z * scale)"
        }.joined(separator: "\n")
        return """
        CTI3
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB_XYZ"
        TARGET_INSTRUMENT "\(reference ? "X-Rite i1 Pro 3" : "i1Display Pro")"
        NORMALIZED_TO_Y_100 "\(whiteY == nil ? "NO" : "YES")"
        \(whiteY.map { "LUMINANCE_XYZ_CDM2 \"0 \($0) 0\"" } ?? "")
        DISPLAY_TYPE_BASE_ID "1"
        NUMBER_OF_FIELDS 6
        BEGIN_DATA_FORMAT
        RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS \(rows.count)
        BEGIN_DATA
        \(body)
        END_DATA
        """
    }
}
