import XCTest
@testable import ArgyllCore

final class I1ProfilerMeasurementTests: XCTestCase {
    func testDisplayReferencePairsNumberedTargetsAcrossBothGroups() throws {
        let data = xml([
            measurement("OptMeasurement1", values: (1, 0.15, 0.8)),
            measurement("OptMeasurement2", values: (82, 80, 98)),
            target("Target1", codes: (255, 255, 255)),
            target("OptTarget1", codes: (127, 127, 127)),
            target("OptTarget2", codes: (255, 255, 255)),
            measurement("Measurement1", values: (98, 100, 106))
        ])
        let reference = try I1ProfilerDisplayReference(data: data)
        XCTAssertEqual(reference.patches.count, 3)
        let white = MonitorPatchReading(rgb: SIMD3(repeating: 1), xyz: SIMD3(99, 101, 108))
        let darkGray = MonitorPatchReading(rgb: SIMD3(repeating: 0.498), xyz: SIMD3(0.9, 0.18, 0.8))
        let unmatched = MonitorPatchReading(rgb: SIMD3(1, 0, 0), xyz: SIMD3(20, 10, 2))
        let matches = reference.compare([white, darkGray, unmatched], luminanceRange: 0.2...5000)
        XCTAssertEqual(matches.map(\.reference.xyz), [SIMD3(98, 100, 106), SIMD3(1, 0.15, 0.8)])
        XCTAssertEqual(matches[0].luminanceDifference, 1)
        XCTAssertNotNil(matches[0].chromaticityDifference)
        XCTAssertNil(matches[1].chromaticityDifference)
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data: xml([target("Target1", codes: (0, 0, 0))])))
    }

    func testReferenceRequiresNamedObjectsAndOneVectorPerObject() throws {
        let rgb = target("Target1", codes: (255, 255, 255))
        let xyz = measurement("Measurement1", values: (90, 100, 105))
        let splitXYZ = xyz.replacingOccurrences(of: "</cc:X>", with: "</cc:X></cc:ColorCIEXYZ><cc:ColorCIEXYZ>")
        let splitRGB = rgb.replacingOccurrences(of: "</cc:R>", with: "</cc:R></cc:ColorRGB><cc:ColorRGB>")
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data: xml([rgb, splitXYZ])))
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data: xml([splitRGB, xyz])))
        let unnamed = #"<cc:Object ObjectType="Measurement"/>"#
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data: xml([rgb, xyz, unnamed])))
        let unrelated = #"<cc:Object ObjectType="Note"/>"#
        XCTAssertNoThrow(try I1ProfilerDisplayReference(data: xml([rgb, xyz, unrelated])))
    }

    func testReferenceRejectsChildElementsInsideNumericComponents() throws {
        let rgb = target("Target1", codes: (255, 255, 255))
        let xyz = measurement("Measurement1", values: (90, 100, 105))
        let nested = xyz.replacingOccurrences(of: "<cc:Y>100.0", with: "<cc:Y>1<cc:extra>9</cc:extra>0")
        XCTAssertNotEqual(nested, xyz)
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data: xml([rgb, nested])))
    }

    func testReferenceAveragesLargeFiniteRepeatsWithoutOverflow() throws {
        let reference = try I1ProfilerDisplayReference(data: xml([
            target("Target1", codes: (255, 255, 255)), measurement("Measurement1", values: (1e308, 1e308, 1)),
            target("Target2", codes: (255, 255, 255)), measurement("Measurement2", values: (-1e308, 1e308, 3))
        ]))
        let white = MonitorPatchReading(rgb: SIMD3(repeating: 1), xyz: SIMD3(90, 100, 105))
        let match = try XCTUnwrap(reference.compare([white]).first)
        XCTAssertEqual(match.reference.xyz, SIMD3(0, 1e308, 2))
        XCTAssertTrue(match.luminanceDifference.isFinite)
    }

    func testClosestReferenceChecksAdjacentCodesAndRejectsTies() throws {
        let reference = try I1ProfilerDisplayReference(data: xml([
            target("Target1", codes: (127, 127, 127)), measurement("Measurement1", values: (20, 21, 22)),
            target("Target2", codes: (128, 128, 128)), measurement("Measurement2", values: (30, 31, 32))
        ]))
        let samples = [127.4, 127.5, 127.6, 128.6, Double.greatestFiniteMagnitude].map {
            MonitorPatchReading(rgb: SIMD3(repeating: $0 / 255), xyz: SIMD3(90, 100, 105))
        }
        let matches = reference.compare(samples)
        XCTAssertEqual(matches.map(\.id), [0, 2])
        XCTAssertEqual(matches.map(\.reference.xyz.y), [21, 31])
    }

    func testPaperRelativeDensityUsesTheMatchingReference() throws {
        func swatch(_ reflectance: Double, condition: ReflectiveCondition = .m2, slit: String? = nil) throws -> ReflectiveSwatchReading {
            try ReflectiveSwatchReading(spectrum: Array(repeating: reflectance, count: 36), condition: condition, slitFunctionID: slit)
        }

        let paper = try swatch(0.8)
        let sample = try swatch(0.08)
        let density = try XCTUnwrap(ReflectiveDensity(swatch: sample, paper: paper))
        XCTAssertEqual(density.cyan, 1, accuracy: 1e-12)
        XCTAssertEqual(density.magenta, 1, accuracy: 1e-12)
        XCTAssertEqual(density.yellow, 1, accuracy: 1e-12)
        XCTAssertEqual(density.visual, 1, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(ReflectiveDensity(swatch: paper)).cyan, -log10(0.8), accuracy: 1e-12)
        XCTAssertNil(ReflectiveDensity(swatch: sample, paper: try swatch(0.8, condition: .m1)))
        XCTAssertNil(ReflectiveDensity(swatch: sample, paper: try swatch(0.8, slit: "test")))
        XCTAssertNil(ReflectiveDensity(swatch: try swatch(0)))
    }

    func testExtendedExposureLeavesBrightPatchBudgetUnchanged() {
        XCTAssertEqual(NativeDisplayExposure.standard.integrationBudget(for: 2), 1)
        XCTAssertEqual(NativeDisplayExposure.extendedDark.integrationBudget(for: 0.04), 1)
        XCTAssertEqual(NativeDisplayExposure.extendedDark.integrationBudget(for: 0.24), 6)
    }

    func testPrintedStripScanningSelectsTheI1ProAndReflectanceCondition() throws {
        let help = """
            1 = '/dev/cu.Bluetooth-Incoming-Port'
            2 = 'usb49: (X-Rite i1 Pro 3)'
            3 = 'usb55: (X-Rite i1 DisplayPro)'
            """
        let port = try PrintedStripChart.meterPort(in: help)
        XCTAssertEqual(port, 2)
        XCTAssertEqual(PrintedStripChart.scan(port: port, condition: .m1).arguments, ["-v", "-c", "2", "-F", "5", "strip"])
        XCTAssertEqual(PrintedStripChart.scan(port: port, condition: .m2, resume: true).arguments,
                       ["-v", "-c", "2", "-F", "u", "-r", "strip"])
        XCTAssertThrowsError(try PrintedStripChart.meterPort(in: help + "\n4 = 'usb50: (X-Rite i1 Pro 3)'"))
        XCTAssertThrowsError(try PrintedStripChart.meterPort(in: "1 = 'usb55: (X-Rite i1 DisplayPro)'"))
    }

    func testStripCompletionCountsOnlyMeasurableLayoutPatches() throws {
        let layout = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("ti2")
        defer { try? FileManager.default.removeItem(at: layout) }
        try """
        CTI2
        STEPS_IN_PASS "3"
        PASSES_IN_STRIPS2 "1"
        NUMBER_OF_FIELDS 2
        BEGIN_DATA_FORMAT
        SAMPLE_ID SAMPLE_LOC
        END_DATA_FORMAT
        NUMBER_OF_SETS 3
        BEGIN_DATA
        1 "A1"
        0 "A2"
        2 "A3"
        END_DATA
        """.write(to: layout, atomically: true, encoding: .utf8)

        XCTAssertEqual(try PrintedStripChart.validateLayout(at: layout), 2)
        let result = layout.deletingPathExtension().appendingPathExtension("ti3")
        defer { try? FileManager.default.removeItem(at: result) }
        for id in ["2", "3"] {
            let partial = "CTI3 NUMBER_OF_FIELDS 4 BEGIN_DATA_FORMAT SAMPLE_ID XYZ_X XYZ_Y XYZ_Z END_DATA_FORMAT NUMBER_OF_SETS 1 BEGIN_DATA \(id) 1 2 3\nEND_DATA\n"
            try partial.write(to: result, atomically: true, encoding: .utf8)
            if id == "2" { XCTAssertEqual(try PrintedStripChart.measuredPatchCount(at: result, layout: layout), 1) }
            else { XCTAssertThrowsError(try PrintedStripChart.measuredPatchCount(at: result, layout: layout)) }
        }
        let duplicate = try String(contentsOf: layout, encoding: .utf8).replacingOccurrences(of: "2 \"A3\"", with: "1 \"A3\"")
        try duplicate.write(to: layout, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try PrintedStripChart.validateLayout(at: layout))
    }

    private func xml(_ objects: [String]) -> Data {
        Data("""
        <cc:CxF xmlns:cc="http://colorexchangeformat.com/CxF3-core"><cc:Resources><cc:ObjectCollection>
        \(objects.joined())
        </cc:ObjectCollection></cc:Resources></cc:CxF>
        """.utf8)
    }

    private func measurement(_ name: String, values: (Double, Double, Double)) -> String {
        """
        <cc:Object ObjectType="\(name.dropLast())" Name="\(name)"><cc:ColorValues><cc:ColorCIEXYZ>
        <cc:X>\(values.0)</cc:X><cc:Y>\(values.1)</cc:Y><cc:Z>\(values.2)</cc:Z>
        </cc:ColorCIEXYZ></cc:ColorValues></cc:Object>
        """
    }

    private func target(_ name: String, codes: (Int, Int, Int)) -> String {
        """
        <cc:Object ObjectType="\(name.dropLast())" Name="\(name)"><cc:DeviceColorValues><cc:ColorRGB>
        <cc:R>\(codes.0)</cc:R><cc:G>\(codes.1)</cc:G><cc:B>\(codes.2)</cc:B>
        </cc:ColorRGB></cc:DeviceColorValues></cc:Object>
        """
    }
}
