import XCTest
@testable import ArgyllCore
@testable import ArgyllStudio

final class DirectPatchPlanTests: XCTestCase {
    @MainActor
    func testGreyscaleRunsTenNeutralLevelsInOrder() async throws {
        let expected = [100, 75, 50, 25, 10, 5, 3, 2, 1, 0]
        var samples: [Int] = []
        try await DirectPatchPlan.greyscale.run { step, number, count in
            XCTAssertEqual(count, expected.count)
            XCTAssertEqual(number, samples.count + 1)
            XCTAssertEqual(step.rgb, SIMD3(repeating: Double(expected[number - 1]) / 100))
            return number
        } accept: { step, number in
            XCTAssertEqual(number, samples.count + 1)
            samples.append(Int(step.percent))
        }
        XCTAssertEqual(samples, expected)
    }

    @MainActor
    func testCancelledReadIsNotSavedAndNoLaterPatchesRun() async {
        let task = Task { @MainActor () -> ([Int], [Int]) in
            var attempts: [Int] = []
            var saved: [Int] = []
            do {
                try await DirectPatchPlan.greyscale.run { step, _, _ in
                    attempts.append(Int(step.percent))
                    if step.percent == 25 { withUnsafeCurrentTask { $0?.cancel() } }
                    return Int(step.percent)
                } accept: { _, sample in saved.append(sample) }
                XCTFail("Cancellation was ignored")
            } catch { XCTAssertTrue(error is CancellationError) }
            return (attempts, saved)
        }
        let (attempted, accepted) = await task.value
        XCTAssertEqual(attempted, [100, 75, 50, 25])
        XCTAssertEqual(accepted, [100, 75, 50])
    }

    @MainActor
    func testMeterAndSaveFailuresStopTheSequence() async {
        enum Failure: Error { case meter, save }
        for failure in [Failure.meter, .save] {
            var attempts = 0
            var saved = 0
            do {
                try await DirectPatchPlan.greyscale.run { step, _, _ in
                    attempts += 1
                    if step.percent == 5, failure == .meter { throw Failure.meter }
                    return step.percent
                } accept: { _, percent in
                    if percent == 5 { throw Failure.save }
                    saved += 1
                }
                XCTFail("Sequence continued after failure")
            } catch { XCTAssertEqual(error as? Failure, failure) }
            XCTAssertEqual(attempts, 6)
            XCTAssertEqual(saved, 5)
        }
    }

    func testSinglePatchPreservesColourAndManualLevel() {
        let manual = DirectPatchPlan.single(level: 25, colour: .cyan)
        XCTAssertEqual(manual.steps.count, 1)
        XCTAssertEqual(manual.steps.first?.rgb, SIMD3(0, 0.25, 0.25))
        XCTAssertEqual(manual.steps.first?.percent, 25)
    }

    func testGreyscaleHistoryAndCSVKeepBlackAndWhiteDistinct() throws {
        let dark = NativeMeterReading(x: 0, y: 0, z: 0, spectrum: [], minimumChromaticityLuminance: 0.2)
        let record = WhiteReading(native: dark, instrument: "Meter", calibrationCurvesBypassed: true)
        let black = GreyscaleReading(percent: 0, reading: record).reading
        let white = GreyscaleReading(percent: 100, reading: record).reading
        XCTAssertEqual(black.chromaticityReliable, false)
        XCTAssertNil(black.cct)
        XCTAssertEqual(black.method, "Direct USB · Curves bypassed · Greyscale 0%")
        XCTAssertFalse(WhiteReading.csv([record]).contains("Greyscale %"))
        let data = try JSONEncoder().encode([white, black, record])
        let decoded = try JSONDecoder().decode([WhiteReading].self, from: data)
        XCTAssertEqual(decoded.map(\.greyscalePercent), [100, 0, nil])
        let lines = WhiteReading.csv(decoded).components(separatedBy: "\n")
        XCTAssertTrue(lines[0].hasSuffix(",Greyscale %"))
        XCTAssertTrue(lines[1].hasSuffix(",100"))
        XCTAssertTrue(lines[2].hasSuffix(",0"))
        XCTAssertTrue(lines[3].hasSuffix(","))
    }
}

extension DirectPatchPlanTests {
    @MainActor
    func testGreyscaleRejectsChangedDisplayPresetOrProfileDuringRead() async {
        let initial = DirectDisplaySetup(display: "XDR", preset: "SDR", profileHash: "A")
        for replacement in [
            DirectDisplaySetup(display: "Other", preset: "SDR", profileHash: "A"),
            DirectDisplaySetup(display: "XDR", preset: "P3", profileHash: "A"),
            DirectDisplaySetup(display: "XDR", preset: "SDR", profileHash: "B")
        ] {
            var current = initial
            var saved: [Double] = []
            do {
                try await DirectPatchPlan.greyscale.run(verify: { try initial.validate(current) }) { step, _, _ in
                    if step.percent == 50 { current = replacement }
                    return step.percent
                } accept: { _, sample in saved.append(sample) }
                XCTFail("Mixed display configurations")
            } catch {
                XCTAssertEqual(saved, [100, 75])
            }
        }
    }

    @MainActor
    func testGreyscaleChecksSetupBeforeStartingNextPatch() async {
        let initial = DirectDisplaySetup(display: "XDR", preset: "SDR", profileHash: "A")
        var current = initial
        var measured: [Double] = []
        do {
            try await DirectPatchPlan.greyscale.run(verify: { try initial.validate(current) }) { step, _, _ in
                measured.append(step.percent)
            } accept: { _, _ in
                current = DirectDisplaySetup(display: "XDR", preset: "SDR", profileHash: "B")
            }
            XCTFail("Profile change ignored")
        } catch {
            XCTAssertEqual(measured, [100])
        }
    }

    func testSharedSlitCorrectionKeepsRangeFallback() throws {
        let json: [String: Any] = [
            "version": 1, "meterSerial": 42, "offsetStepNanometers": 10.0 / 3.0,
            "lines": [
                ["wavelengthNanometers": 380, "response": [0.10, 0.45, 0.45]],
                ["wavelengthNanometers": 730, "response": [0.20, 0.60, 0.20]]
            ]
        ]
        let slit = try SlitFunction(data: JSONSerialization.data(withJSONObject: json))
        var spectrum = Array(repeating: 0.0, count: NativeSpectralGrid.fine.sampleCount)
        let dark = try SlitFunctionComparison(spectrum: spectrum, slit: slit)
        XCTAssertEqual(dark.corrected.slitCorrectionApplied, false)
        XCTAssertEqual(dark.primaryLabel, "Baseline below meter range")
        XCTAssertEqual(dark.corrected.xyz, dark.baseline.xyz)
        spectrum[20] = 1.2
        spectrum[21] = 4.8
        spectrum[22] = 4
        let pair = try SlitFunctionComparison(spectrum: spectrum, slit: slit)
        XCTAssertNotEqual(pair.corrected.xyz, pair.baseline.xyz)
        XCTAssertEqual(pair.primaryLabel, "Slit corrected")
        XCTAssertEqual(pair.corrected.xyz, try slit.emissiveReading(spectrum: spectrum).xyz)
        XCTAssertEqual(pair.baseline.xyz, try CIE1931.reading(spectrum: spectrum, grid: .fine).xyz)
        let bright = try SlitFunctionComparison(spectrum: Array(repeating: 100, count: spectrum.count), slit: slit)
        XCTAssertEqual(bright.primaryLabel, "Baseline above meter range")
        XCTAssertNil(bright.corrected.chromaticityX)
    }
}

extension DirectPatchPlanTests {
    func testPatchIdentifiersAndGreyscaleMetadata() throws {
        XCTAssertEqual(NativePatchProtocol.identifier, "L10_BLACK_300MS")
        XCTAssertEqual(NativePatchProtocol.settlingTime, .milliseconds(300))
        XCTAssertEqual(NativePatchProtocol.windowAreaFraction, 0.1)
        XCTAssertNil(DirectPatchProtocol(id: "L50_BLACK_0MS"))
        XCTAssertNil(DirectPatchProtocol(id: "L100_BLACK_300MS"))
        var ids = Set<String>()
        for area in DirectPatchProtocol.Area.allCases {
            for delay in DirectPatchProtocol.Delay.allCases {
                let config = DirectPatchProtocol(area: area, delay: delay)
                XCTAssertTrue(ids.insert(config.id).inserted)
                XCTAssertEqual(DirectPatchProtocol(id: config.id), config)
            }
        }
        let sample = NativeMeterReading(x: 30, y: 32, z: 33, spectrum: [], minimumChromaticityLuminance: 0.2)
        var row = WhiteReading(native: sample, instrument: "Meter")
        let unknown = row
        row.patchProtocolID = DirectPatchProtocol(area: .full, delay: .extended).id
        let labelled = GreyscaleReading(percent: 50, reading: row).reading
        let restored = try JSONDecoder().decode([WhiteReading].self, from: JSONEncoder().encode([unknown, labelled]))
        XCTAssertNil(restored.first?.recordedPatch)
        XCTAssertEqual(restored.last?.recordedPatch?.id, "L100_FULL_10000MS")
        let csv = WhiteReading.csv(restored).components(separatedBy: "\n")
        XCTAssertTrue(csv[1].hasSuffix(",,,"))
        XCTAssertTrue(csv[2].hasSuffix(",100,10000,50"))
    }
}
