import XCTest
@testable import ArgyllCore

final class SpectroKitComparisonTests: XCTestCase {
    private let meter = SpectroKitSpot.Meter(serial: "HL1", edr: "typeA.edr")

    private func reference(_ y: Double) -> NativeMeterReading {
        NativeMeterReading(x: y, y: y, z: y, spectrum: Array(repeating: 1, count: 36), spectralGrid: .standard,
                           minimumChromaticityLuminance: 0.2)
    }

    private func hl(_ y: Double, ratio: Double = 1) -> NativeMeterReading {
        NativeMeterReading(x: ratio * y, y: y, z: y, spectrum: [], minimumChromaticityLuminance: 0,
                           observer: NativeObserver.standard.identity)
    }

    private func pass(_ readings: [NativeMeterReading], chart: SpectroKitComparison.Chart = .quick) throws -> SpectroKitComparison.Reference {
        try .init(chart: chart, readings: readings, displayUUID: "XDR", preset: "preset", profileSHA256: "profile",
                  presentation: .automatic(displayName: "Studio Display XDR"), serial: 1234)
    }

    func testBothChartsPreserveOrderRepeatedWhitesAndFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for chart in SpectroKitComparison.Chart.allCases {
            let points = chart.patches
            XCTAssertEqual(points.count, chart == .quick ? 12 : 43)
            let first = try pass(points.indices.map { reference(100 + Double($0) / 20) }, chart: chart)
            let report = try SpectroKitComparison(reference: first, meter: meter,
                                                 readings: points.indices.map { hl(102 + Double($0) / 20) })
            XCTAssertNil(report.direct.whiteWarning)
            XCTAssertEqual(report.direct.rows.map(\.rgb), points)
            XCTAssertEqual(report.direct.rows.map(\.id), Array(1...points.count))
            XCTAssertEqual(report.direct.rows.first?.rgb, report.direct.rows.last?.rgb)
            XCTAssertNotEqual(report.direct.rows.first?.referenceXYZ?.y, report.direct.rows.last?.referenceXYZ?.y)
            XCTAssertEqual(report.direct.rows.first?.percent, 2)
            XCTAssertEqual(try XCTUnwrap(report.direct.white?.deltaY), 2, accuracy: 1e-10)
            XCTAssertEqual(try XCTUnwrap(report.direct.white?.deltaUV), 0, accuracy: 1e-12)
            let csv = try report.save(in: directory)
            let lines = try String(contentsOf: csv, encoding: .utf8).split(separator: "\n")
            XCTAssertEqual(lines.count, points.count + 1)
            XCTAssertTrue(lines.allSatisfy { $0.split(separator: ",", omittingEmptySubsequences: false).count == 34 })
            XCTAssertTrue(lines[1].contains("typeA.edr,CIE 1931 2°,L25_BLACK_5000MS"))
            let json = try Data(contentsOf: directory.appendingPathComponent("comparison.json"))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            let metadata = try XCTUnwrap(object["reference"] as? [String: Any])
            XCTAssertEqual(metadata["serial"] as? Int, 1234)
            XCTAssertEqual((metadata["readings"] as? [Any])?.count, points.count)
            XCTAssertEqual((object["meter"] as? [String: String])?["edr"], "typeA.edr")
            XCTAssertEqual((object["readings"] as? [Any])?.count, points.count)
        }
    }

    func testOpposingWhiteErrorsSuppressMeanAndIdentifyUnstableMeterInBothExports() throws {
        let values = Array(repeating: reference(100), count: 12)
        var samples = Array(repeating: hl(100), count: 12)
        samples[0] = hl(80)
        samples[11] = hl(120)
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples)
        XCTAssertNil(report.direct.white)
        XCTAssertEqual(report.direct.whiteWarning, "Display Plus HL white is unstable")
        XCTAssertEqual(report.direct.rows.first?.percent, -20)
        XCTAssertEqual(report.direct.rows.last?.percent, 20)
        XCTAssertEqual(report.csv.split(separator: "\n").filter { $0.contains("HL white is unstable") }.count, 2)
        let json = try JSONEncoder().encode(report)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["referenceWhite"] as? String, "stable")
        XCTAssertEqual(object["hlWhite"] as? String, "unstable")
    }

    func testReferenceAndColourDriftAreCheckedIndependentlyIncludingInteriorWhites() throws {
        let count = SpectroKitComparison.Chart.full.patches.count
        var values = Array(repeating: reference(100), count: count)
        var samples = Array(repeating: hl(100), count: count)
        values[1] = reference(110)
        let first = try pass(values, chart: .full)
        let referenceDrift = try SpectroKitComparison(reference: first, meter: meter, readings: samples)
        XCTAssertEqual(referenceDrift.direct.whiteWarning, "i1Pro 3 Plus white is unstable")
        XCTAssertNil(referenceDrift.direct.white)
        samples[2] = hl(100, ratio: 1.1)
        let both = try SpectroKitComparison(reference: first, meter: meter, readings: samples)
        XCTAssertEqual(both.referenceWhite, .unstable)
        XCTAssertEqual(both.hlWhite, .unstable)
        values[1] = reference(0.1)
        samples[2] = hl(0)
        let missing = try SpectroKitComparison(reference: pass(values, chart: .full), meter: meter, readings: samples)
        XCTAssertEqual(missing.referenceWhite, .unavailable)
        XCTAssertEqual(missing.hlWhite, .unavailable)
        XCTAssertTrue(missing.direct.rows[1].status.contains("Below range"))
        XCTAssertNil(missing.direct.white)
    }

    func testSignedLuminanceColourAndRangeExclusions() throws {
        var values = Array(repeating: reference(100), count: 12)
        values[1] = reference(-0.01)
        values[2] = reference(5001)
        values[3] = reference(0.2)
        var samples = Array(repeating: hl(98, ratio: 1.1), count: 12)
        samples[4] = hl(0)
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples)
        let rows = report.direct.rows
        XCTAssertEqual(rows[0].percent, -2)
        XCTAssertEqual(try XCTUnwrap(rows[0].deltaUV), hypot(4.4/19.1 - 4.0/19, 9.0/19.1 - 9.0/19), accuracy: 1e-12)
        XCTAssertEqual(rows[1].status, "Below range")
        XCTAssertEqual(rows[2].status, "Over range")
        XCTAssertNil(rows[1].deltaY)
        XCTAssertNil(rows[2].percent)
        XCTAssertNil(rows[2].deltaUV)
        XCTAssertNotNil(rows[3].percent)
        XCTAssertNil(rows[4].deltaUV)
        XCTAssertEqual(rows[4].percent, -100)
        XCTAssertTrue(report.csv.contains(",,,,Below range,"))
    }

    func testModelUsesSpotMathAndKeepsTheSamePairsAndMeasuredRange() throws {
        var values = Array(repeating: reference(100), count: 12)
        values[1] = reference(0.1)
        values[2] = reference(5001)
        values[3] = reference(0.2)
        let samples = (0..<12).map { hl(80 + Double($0)) }
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples,
                                             selectedReference: .i1ProfilerModel)
        let model = report.evaluation(.i1ProfilerModel)
        XCTAssertEqual(model.rows.map(\.rgb), report.direct.rows.map(\.rgb))
        XCTAssertEqual(model.rows.map(\.hl.xyz), samples.map(\.xyz))
        let expected = try XCTUnwrap(I1ProfilerWhiteComparison(reading: values[0], directCCT: nil))
        XCTAssertEqual(model.rows[0].referenceXYZ, expected.modeledXYZ)
        XCTAssertEqual(try XCTUnwrap(model.rows[0].percent), 100 * (80 - expected.modeledXYZ.y) / expected.modeledXYZ.y, accuracy: 1e-8)
        XCTAssertEqual(report.direct.rows[0].percent, -20)
        XCTAssertEqual(model.summary.luminanceCount, 10)
        XCTAssertNil(model.rows[1].deltaUV)
        XCTAssertNil(model.rows[2].percent)
        XCTAssertNotNil(model.rows[3].percent)
        let columns = report.csv.split(separator: "\n")[1].split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(Double(columns[5]), 100)
        XCTAssertEqual(Double(columns[22]), expected.modeledXYZ.y)
        XCTAssertEqual(Double(columns[27]), model.rows[0].percent)
        XCTAssertEqual(columns[31], "i1Profiler model")
    }

    func testAnalysisSeparatesDirectionMagnitudeGroupsAndUnscoredPairs() throws {
        var values = Array(repeating: reference(100), count: 12)
        values[4] = reference(0.1)
        var samples = Array(repeating: hl(100), count: 12)
        samples[1] = hl(90)
        samples[2] = hl(110)
        samples[4] = hl(900)
        samples[5] = hl(100, ratio: 2)
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples)
        let stats = report.direct.summary
        XCTAssertEqual(stats.biasPercent, 0)
        XCTAssertEqual(stats.meanAbsolutePercent, 20.0 / 11)
        XCTAssertEqual(stats.meanAbsoluteY, 20.0 / 11)
        XCTAssertEqual(stats.largestPercentPatch, 2)
        XCTAssertEqual(stats.largestUVPatch, 6)
        XCTAssertEqual(report.direct.groups.map(\.count), [2, 3, 1, 6])
        let shadow = try XCTUnwrap(report.direct.groups.first { $0.group == .shadow })
        XCTAssertEqual(shadow.luminanceCount, 0)
        XCTAssertNil(shadow.meanDeltaUV)
        XCTAssertNil(shadow.largestUVPatch)
        XCTAssertNil(shadow.meanAbsolutePercent)
    }

    func testAgreementUsesOnlyMatchingScorablePatchesAndChecksModeledWhites() throws {
        var values = Array(repeating: reference(100), count: 12)
        func spectrum(_ power: Double) -> NativeMeterReading {
            NativeMeterReading(x: 100, y: 100, z: 100, spectrum: Array(repeating: power, count: 36),
                               spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
        }
        values[1] = spectrum(0)
        values[11] = spectrum(1.2)
        var samples = Array(repeating: hl(100), count: 12)
        samples[1] = hl(500)
        samples[2] = hl(0)
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples)
        XCTAssertNotNil(report.direct.white)
        XCTAssertNil(report.modeled.white)
        XCTAssertEqual(report.modeled.whiteWarning, "i1Profiler model white is unstable")
        XCTAssertEqual(report.modeled.rows[1].status, "Reference unavailable")
        XCTAssertEqual(report.direct.rows[1].status, "Other reference unavailable")
        for evaluation in [report.direct, report.modeled] {
            XCTAssertEqual(evaluation.summary.luminanceCount, 11)
            XCTAssertEqual(evaluation.summary.colourCount, 10)
            XCTAssertEqual(evaluation.summary.excludedLuminanceCount, 1)
            XCTAssertEqual(evaluation.summary.excludedColourCount, 2)
            let grey = try XCTUnwrap(evaluation.groups.first { $0.group == .grey })
            XCTAssertEqual(grey.luminanceCount, 2)
            XCTAssertEqual(grey.colourCount, 1)
        }
        XCTAssertEqual(report.direct.summary.largestPercentPatch, 3)
        XCTAssertEqual(report.agreement.direct.meanAbsolutePercent, 100.0 / 11)
        XCTAssertEqual(report.agreement.direct.meanAbsolutePercent, report.direct.summary.meanAbsolutePercent)
        XCTAssertEqual(report.agreement.modeled.meanDeltaUV, report.modeled.summary.meanDeltaUV)
    }

    func testSaturatedRedKeepsModeledLuminanceAndSharesOnlyUsableColourPairs() throws {
        let flat = try CIE1931.reading(spectrum: Array(repeating: 1, count: 36))
        var values = Array(repeating: flat, count: 12)
        var spectrum = Array(repeating: 0.0, count: 36)
        spectrum[28] = 1 // Single 660 nm band. Sprague integration gives a slightly negative Z.
        values[5] = try CIE1931.reading(spectrum: spectrum)
        var samples = Array(repeating: hl(flat.y), count: 12)
        samples[5] = hl(2 * values[5].y)
        let report = try SpectroKitComparison(reference: pass(values), meter: meter, readings: samples)
        let red = report.modeled.rows[5]
        let xyz = try XCTUnwrap(red.referenceXYZ)
        XCTAssertLessThan(xyz.z, 0)
        XCTAssertEqual(xyz.y, 0.38942886, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(red.deltaY), samples[5].y - xyz.y, accuracy: 1e-10)
        XCTAssertNil(red.deltaUV)
        XCTAssertEqual(red.status, "No colour")
        XCTAssertNotNil(report.direct.rows[5].deltaUV)
        XCTAssertEqual(report.direct.rows[5].status, "Colour excluded")
        for evaluation in [report.direct, report.modeled] {
            XCTAssertEqual(evaluation.summary.luminanceCount, 12)
            XCTAssertEqual(evaluation.summary.colourCount, 11)
            XCTAssertEqual(evaluation.summary.largestPercentPatch, 6)
            XCTAssertNotEqual(evaluation.summary.largestUVPatch, 6)
        }
        XCTAssertEqual(try XCTUnwrap(report.direct.summary.meanAbsolutePercent), 100.0 / 12, accuracy: 1e-10)
        XCTAssertLessThan(try XCTUnwrap(report.agreement.direct.meanAbsolutePercent),
                          try XCTUnwrap(report.agreement.modeled.meanAbsolutePercent))
        XCTAssertEqual(report.agreement.modeled.meanAbsolutePercent, report.modeled.summary.meanAbsolutePercent)
        let cells = report.csv.split(separator: "\n")[6].split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(Double(cells[22]), xyz.y)
        XCTAssertEqual(Double(cells[27]), red.percent)
        XCTAssertTrue(cells[28].isEmpty)
        XCTAssertEqual(Array(cells.suffix(2)), ["Yes", "No"])
    }

    func testMissingColourDoesNotRemoveLuminanceComparison() throws {
        let report = try SpectroKitComparison(reference: pass(Array(repeating: reference(100), count: 12)),
                                             meter: meter, readings: Array(repeating: hl(0), count: 12))
        for summary in [report.agreement.direct, report.agreement.modeled] {
            XCTAssertEqual(summary.luminanceCount, 12)
            XCTAssertEqual(summary.meanAbsolutePercent, 100)
            XCTAssertEqual(summary.excludedColourCount, 12)
            XCTAssertNil(summary.meanDeltaUV)
            XCTAssertNil(summary.largestUVPatch)
        }
    }

    func testComparisonRejectsOversizedReportBeforeDecoding() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 16_777_217)
        try handle.close()
        XCTAssertThrowsError(try SpectroKitComparison.load(from: url)) { error in
            XCTAssertTrue(error.localizedDescription.contains("16777216"))
        }
    }

    func testReopenLegacyReportRecomputesFromSpectraAndValidatesChart() throws {
        let report = try SpectroKitComparison(reference: pass(Array(repeating: reference(100), count: 12)),
                                             meter: meter, readings: Array(repeating: hl(98), count: 12),
                                             selectedReference: .i1ProfilerModel)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try JSONEncoder().encode(report)
        try data.write(to: url)
        let restored = try SpectroKitComparison.load(from: url)
        XCTAssertEqual(restored.selectedReference, .i1ProfilerModel)
        XCTAssertEqual(restored.csv, report.csv)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["modeled"] = nil
        old["direct"] = nil
        old["selectedReference"] = nil
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        let legacy = try SpectroKitComparison.load(from: url)
        XCTAssertEqual(legacy.selectedReference, .directUSB)
        XCTAssertEqual(legacy.modeled.summary.biasPercent, report.modeled.summary.biasPercent)
        var source = try XCTUnwrap(old["reference"] as? [String: Any])
        source["patches"] = [[0.0, 0.0, 0.0]]
        old["reference"] = source
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        XCTAssertThrowsError(try SpectroKitComparison.load(from: url))
    }

    func testRejectsIncompleteOrWrongMeterPass() throws {
        let values = Array(repeating: reference(100), count: 12)
        let first = try pass(values)
        XCTAssertThrowsError(try pass(Array(values.dropLast())))
        XCTAssertThrowsError(try pass(Array(repeating: hl(100), count: 12)))
        XCTAssertThrowsError(try SpectroKitComparison(reference: first, meter: meter, readings: []))
        let wrong = SpectroKitSpot.Meter(serial: "HL1", edr: "RG_Phosphor_Family_25Jul12")
        XCTAssertThrowsError(try SpectroKitComparison(reference: first, meter: wrong, readings: Array(repeating: hl(100), count: 12)))
    }
}
