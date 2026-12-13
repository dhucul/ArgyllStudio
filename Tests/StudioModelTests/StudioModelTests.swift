import simd
import XCTest
import AppKit
import Foundation
@testable import ArgyllCore
@testable import ArgyllStudio

final class StudioModelTests: XCTestCase {
    private func pairedReferenceFixture() throws -> SpectroKitComparison.Reference {
        let values = SpectroKitComparison.Chart.full.patches.indices.map { i in
            NativeMeterReading(x: 100, y: 100, z: 100, spectrum: Array(repeating: Double(i + 1), count: 36),
                               spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
        }
        return try .init(chart: .full, readings: values, displayUUID: "XDR", preset: "preset",
                         profileSHA256: "profile", presentation: .automatic(displayName: "Studio Display XDR"), serial: 1234)
    }

    @MainActor
    func testReferenceSaveRecoveryKeepsAllSpectraAndResumesAtMeterSwap() async throws {
        let pass = try pairedReferenceFixture()
        for relocate in [false, true] {
            let f = try fixture(); defer { f.cleanup() }
            let model = f.model
            model.running = true
            model.currentDirectory = f.output
            let blocker = f.output.appendingPathComponent("reference.json")
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
            model.completePairedReference(pass, in: f.output)
            XCTAssertEqual(model.nativeCorrelationStage, .referenceSaveFailed)
            XCTAssertNotNil(model.referenceSaveError)
            XCTAssertTrue(model.unsavedMeasurementURLs.contains(blocker))
            XCTAssertEqual(model.pairedReference?.pass.readings.count, 43)
            model.retryPairedReferenceSave()
            XCTAssertEqual(model.nativeCorrelationStage, .referenceSaveFailed)
            model.stop()
            XCTAssertTrue(model.confirmingReferenceDiscard)
            XCTAssertTrue(model.running)
            model.confirmingReferenceDiscard = false
            if relocate {
                model.retryPairedReferenceSave(in: f.root)
            } else {
                try FileManager.default.removeItem(at: blocker)
                model.retryPairedReferenceSave()
            }
            XCTAssertEqual(model.nativeCorrelationStage, .betweenMeters)
            XCTAssertNil(model.referenceSaveError)
            XCTAssertTrue(model.unsavedMeasurementURLs.isEmpty)
            let directory = try XCTUnwrap(model.pairedReference?.directory)
            XCTAssertEqual(directory, model.currentDirectory)
            XCTAssertEqual(directory != f.output, relocate)
            let saved = try JSONDecoder().decode(SpectroKitComparison.Reference.self,
                from: Data(contentsOf: directory.appendingPathComponent("reference.json")))
            XCTAssertEqual(saved.readings.map(\.spectrum), pass.readings.map(\.spectrum))
            XCTAssertEqual(saved.captured, pass.captured)
            if relocate {
                XCTAssertEqual(model.sessionLogURL?.deletingLastPathComponent().path, directory.path)
                XCTAssertTrue(try model.completeSessionLog.contains("Saved reference.json"))
            }
            model.stop()
            try await waitUntil { !model.running }
            XCTAssertNil(model.pairedReference)
        }
    }

    @MainActor
    func testReferenceFailureWhileQuitPromptIsOpenDoesNotDiscardPass() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let pass = try pairedReferenceFixture()
        let model = f.model
        model.running = true
        let delegate = AppDelegate()
        delegate.model = model
        let reply = delegate.requestTermination(confirmStop: {
            model.completePairedReference(pass, in: f.root.appendingPathComponent("missing"))
            return true
        }, reportRestoreFailure: { _ in XCTFail() }, resume: {}, terminate: { XCTFail() })
        XCTAssertEqual(reply, .terminateCancel)
        try await waitUntil { model.quitState == .idle }
        XCTAssertEqual(model.nativeCorrelationStage, .referenceSaveFailed)
        XCTAssertTrue(model.referenceSaveError?.contains("session folder") == true)
        XCTAssertEqual(model.pairedReference?.pass.readings.count, 43)
        XCTAssertEqual(model.page, .measure)
        model.stop(discardUnsavedReference: true)
        try await waitUntil { !model.running }
        XCTAssertNil(model.pairedReference)
        XCTAssertNil(model.referenceSaveError)
    }

    @MainActor
    func testPairedExportRecoversFromJSONAndCSVFailureWithoutRemeasuring() async throws {
        let count = SpectroKitComparison.Chart.full.patches.count
        let reference = NativeMeterReading(x: 100, y: 100, z: 100, spectrum: Array(repeating: 1, count: 36),
                                           spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
        let first = try SpectroKitComparison.Reference(chart: .full, readings: Array(repeating: reference, count: count),
            displayUUID: "XDR", preset: "preset", profileSHA256: "profile",
            presentation: .automatic(displayName: "Studio Display XDR"), serial: 1234)
        let hl = NativeMeterReading(x: 102, y: 102, z: 102, spectrum: [], minimumChromaticityLuminance: 0,
                                    observer: NativeObserver.standard.identity)
        let report = try SpectroKitComparison(reference: first, meter: .init(serial: "HL1", edr: "typeA.edr"),
                                             readings: Array(repeating: hl, count: count))
        for file in ["comparison.json", "comparison.csv"] {
            let f = try fixture(); defer { f.cleanup() }
            let model = f.model
            model.currentDirectory = f.output
            let blocker = f.output.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
            model.completePairedComparison(report, in: f.output)
            XCTAssertTrue(model.hasPendingComparison)
            model.clearPairedComparison()
            XCTAssertTrue(model.hasPendingComparison)
            XCTAssertNil(model.pairedResult?.csv)
            XCTAssertEqual(model.pairedResult?.report.csv, report.csv)
            XCTAssertEqual(model.page, .measure)
            XCTAssertFalse(model.log.contains("Saved comparison.csv"))
            model.measurementMode = .direct
            model.directInstrument = .displayPlusHL
            model.useSpectroKit = true
            model.startSpectroKitComparison()
            XCTAssertFalse(model.running)
            XCTAssertTrue(model.error?.contains("previous comparison") == true)
            let delegate = AppDelegate()
            delegate.model = model
            XCTAssertEqual(delegate.requestTermination(confirmStop: { false }, reportRestoreFailure: { _ in },
                                                        resume: {}, terminate: { XCTFail() }), .terminateCancel)
            try await waitUntil { model.quitState == .idle }
            XCTAssertTrue(model.hasPendingComparison)
            if file == "comparison.csv" {
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.output.appendingPathComponent("comparison.json").path))
                try FileManager.default.removeItem(at: blocker)
                model.retryPairedExport()
            } else {
                model.retryPairedExport(in: f.root)
            }
            let csv = try XCTUnwrap(model.pairedResult?.csv)
            XCTAssertEqual(csv.deletingLastPathComponent().path == f.output.path, file == "comparison.csv")
            XCTAssertEqual(try String(contentsOf: csv, encoding: .utf8), report.csv)
            let data = try Data(contentsOf: csv.deletingLastPathComponent().appendingPathComponent("comparison.json"))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual((object["readings"] as? [Any])?.count, count)
            XCTAssertTrue(model.unsavedMeasurementURLs.isEmpty)
            XCTAssertFalse(model.hasPendingComparison)
            XCTAssertEqual(model.status, "Complete")
            XCTAssertTrue(model.currentTitle.contains("Saved 43 paired readings"))
            let json = csv.deletingLastPathComponent().appendingPathComponent("comparison.json")
            model.clearPairedComparison()
            XCTAssertNil(model.pairedResult)
            XCTAssertEqual(try Data(contentsOf: json), data)
            model.openPairedComparison(json)
            XCTAssertTrue(model.loadingComparison)
            try await waitUntil { !model.loadingComparison }
            XCTAssertEqual(model.pairedResult?.report.csv, report.csv)
            model.comparisonReference = .i1ProfilerModel
            XCTAssertNotNil(model.pairedResult?.report.evaluation(model.comparisonReference).white)
            model.clearPairedComparison()
            XCTAssertNil(model.pairedResult)
            XCTAssertEqual(try Data(contentsOf: json), data)
        }
    }

    @MainActor
    func testPairedPatchRetriesOnlyInvalidSamplesAndChecksSetupBeforeEachRetry() async throws {
        let meter = SpectroKitSpot.Meter(serial: "HL1", edr: "typeA.edr")
        func decode(_ json: String) throws -> NativeMeterReading {
            try SpectroKitSpot.decodeReading(Data(json.utf8), expected: meter, correction: .studioDisplayXDR)
        }
        let bad = #"{"serial":"HL1","edr":"typeA.edr","L":0.12,"x":0.68,"y":0.320001}"#
        let incomplete = #"{"serial":"HL1","edr":"typeA.edr","L":0.12}"#
        let good = #"{"serial":"HL1","edr":"typeA.edr","L":0.12,"x":0.3,"y":0.4}"#
        var replies = [bad, incomplete, good]
        var checks = 0
        let reading = try await NativeCorrelationCapture.readPairedPatch(verify: { checks += 1 }) {
            try decode(replies.removeFirst())
        }
        XCTAssertEqual(checks, 2)
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(reading.y, 0.12)

        for reply in [bad, good.replacingOccurrences(of: "HL1", with: "HL2"),
                      good.replacingOccurrences(of: "typeA.edr", with: "other.edr"), #"{"error":"Meter disconnected"}"#] {
            var attempts = 0
            do {
                _ = try await NativeCorrelationCapture.readPairedPatch(verify: {}) {
                    attempts += 1
                    return try decode(reply)
                }
                XCTFail("An invalid reading must never be accepted")
            } catch {
                XCTAssertEqual(error is SpectroKitSpot.InvalidSample, reply == bad)
                XCTAssertEqual(attempts, reply == bad ? 3 : 1)
            }
        }
        var attempts = 0
        do {
            _ = try await NativeCorrelationCapture.readPairedPatch(verify: { throw ArgumentError.invalid("Display changed") }) {
                attempts += 1
                return try decode(bad)
            }
            XCTFail("Setup change must stop the pass")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Display changed")
            XCTAssertEqual(attempts, 1)
        }
        let cancelled = Task { @MainActor in
            try await NativeCorrelationCapture.readPairedPatch(verify: { XCTFail("Cancelled patch retried") }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return try decode(bad)
            }
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled patch returned a reading")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testSpectroKitOptInOnlyAffectsDisplayPlusHLSpots() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.directInstrument = .displayPlusHL
        XCTAssertFalse(model.spectroKitSpot)
        model.automaticGreyscale = true
        model.bypassDirectCalibration = true
        model.directPatchLevel = 42
        model.useSpectroKit = true
        XCTAssertEqual(model.directPatchSettings.plan, .single(level: 42, colour: .neutral))
        XCTAssertFalse(model.directPatchSettings.bypass)

        // The calibration workflow must still validate its own CCMX.
        model.settings.correction = fixture.root.appendingPathComponent("missing.ccmx").path
        model.nativeWorkflowKind = .greyscale
        model.startNativeCalibration()
        XCTAssertTrue(model.error?.contains("missing.ccmx") == true)
        XCTAssertFalse(model.running)
        model.directInstrument = .spectrometer
        XCTAssertFalse(model.spectroKitSpot)
        XCTAssertEqual(model.directPatchPlan, .greyscale)
        XCTAssertTrue(model.directPatchSettings.bypass)
        model.directInstrument = .displayPlusHL
        XCTAssertFalse(model.useSpectroKit)
    }

    @MainActor
    func testGreyscaleIsIndependentOfExposureAndProfileTargets() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.directPatchLevel = 15
        model.nativeDisplayExposure = .extendedDark
        XCTAssertEqual(model.directPatchPlan, .single(level: 15, colour: .neutral))
        model.automaticGreyscale = true
        XCTAssertEqual(model.directPatchPlan, .greyscale)
        model.nativeDisplayExposure = .standard
        XCTAssertEqual(model.directPatchPlan, .greyscale)
        model.automaticGreyscale = false
        model.nativeWorkflowKind = .greyscale
        model.bypassProfileCalibration = true
        XCTAssertFalse(model.useProfileCurveBypass)
        XCTAssertFalse(model.nativeWorkflowKind.includesCalibration)
        XCTAssertFalse(model.nativeWorkflowKind.includesProfile)
        XCTAssertEqual(model.directPatchPlan, .single(level: 15, colour: .neutral))
        XCTAssertTrue(NativeMonitorWorkflowKind.calibrateAndProfile.includesCalibration)
        XCTAssertTrue(NativeMonitorWorkflowKind.calibrateAndProfile.includesProfile)
    }

    @MainActor
    func testCalibrationGreyscaleSessionRestoresManualModeOnStop() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.directInstrument = .spectrometer
        model.nativeWorkflowKind = .greyscale
        model.directPatchLevel = 8
        model.settings.name = ""
        model.settings.luminance = "unrelated calibration target"
        model.startNativeCalibration()
        XCTAssertTrue(model.nativeWorkflowActive)
        XCTAssertTrue(model.calibrationGreyscaleActive)
        XCTAssertEqual(model.directPatchPlan, .greyscale)
        // Stop on the same main actor turn before the opening task accesses USB.
        model.stop()
        try await waitUntil { !model.running }
        XCTAssertFalse(model.calibrationGreyscaleActive)
        XCTAssertFalse(model.nativeWorkflowActive)
        XCTAssertEqual(model.directPatchPlan, .single(level: 8, colour: .neutral))
        XCTAssertTrue(model.greyscaleReadings.isEmpty)
    }

    @MainActor
    func testCurveBypassSelectionsAreIndependentAndProfileOnly() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        XCTAssertFalse(model.bypassCorrectionCalibration)
        XCTAssertFalse(model.bypassProfileCalibration)
        XCTAssertFalse(model.bypassDirectCalibration)
        model.nativeWorkflowKind = .profile
        model.bypassCorrectionCalibration = true
        XCTAssertFalse(model.useProfileCurveBypass)
        XCTAssertFalse(model.bypassDirectCalibration)
        model.bypassCorrectionCalibration = false
        model.bypassProfileCalibration = true
        XCTAssertTrue(model.useProfileCurveBypass)
        XCTAssertFalse(model.bypassCorrectionCalibration)
        XCTAssertFalse(model.bypassDirectCalibration)
        for kind in [NativeMonitorWorkflowKind.calibrate, .calibrateAndProfile] {
            model.nativeWorkflowKind = kind
            XCTAssertFalse(model.useProfileCurveBypass)
        }
        model.nativeWorkflowKind = .profile
        XCTAssertTrue(model.useProfileCurveBypass)
    }

    func testNativeColorimeterCorrectionsStayWithTheirInstrumentModel() {
        let hl = "Calibrite Display Plus HL"
        let legacy = "X-Rite i1 DisplayPro, ColorMunki Display"
        XCTAssertTrue(DirectInstrument.displayPlusHL.matchesCorrectionInstrument(hl))
        XCTAssertTrue(DirectInstrument.colorimeter.matchesCorrectionInstrument(legacy))
        XCTAssertFalse(DirectInstrument.displayPlusHL.matchesCorrectionInstrument(legacy))
        XCTAssertFalse(DirectInstrument.displayPlusHL.matchesCorrectionInstrument("i1Display3"))
        XCTAssertFalse(DirectInstrument.displayPlusHL.matchesCorrectionInstrument("Calibrite Display Pro HL"))
        XCTAssertFalse(DirectInstrument.colorimeter.matchesCorrectionInstrument(hl))
        XCTAssertFalse(DirectInstrument.spectrometer.matchesCorrectionInstrument(hl))
        XCTAssertEqual(DirectInstrument.correctionMeterLabel("hid33: (\(legacy))"), "i1Display Pro / Display Plus HL / ColorMunki Display")
        XCTAssertEqual(DirectInstrument.correctionMeterLabel("i1Display3"), "i1Display Pro / Display Plus HL / ColorMunki Display")
        XCTAssertEqual(DirectInstrument.correctionMeterLabel("X-Rite i1 Pro 3 Plus"), DirectInstrument.spectrometer.rawValue)
        XCTAssertEqual(DirectInstrument.correctionMeterLabel("X-Rite i1 Pro 2"), "X-Rite i1 Pro 2")
    }

    @MainActor
    func testPairedCaptureStartsOnTileAndCancelsWithoutCorrectionOrMeterAccess() async throws {
        guard ProcessInfo.processInfo.environment["ARGYLL_TEST_XDR_PREFLIGHT"] == "1" else {
            throw XCTSkip("Requires Studio Display XDR for read-only setup.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.localizedName == "Studio Display XDR" })
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        model.directDisplayID = NativeDisplayPatch.id(of: screen)
        model.directInstrument = .displayPlusHL
        model.settings.correction = "absent.ccmx"
        model.bypassCorrectionCalibration = true
        model.settings.observer = "2015_2"
        model.startSpectroKitComparison()
        XCTAssertFalse(model.running)
        model.useSpectroKit = true
        model.comparisonChart = .full
        model.directPatchDelay = .minute
        model.startSpectroKitComparison()
        XCTAssertFalse(model.running)
        XCTAssertTrue(model.error?.contains("30-minute") == true)
        model.comparisonChart = .quick
        model.directPatchDelay = nil
        model.startSpectroKitComparison()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.comparingMeters)
        XCTAssertEqual(model.nativeCorrelationStage, .tile)
        XCTAssertTrue(model.currentDirectory?.path.contains("Meter Comparisons") == true)
        XCTAssertNil(model.correlationChartsURL)
        model.stop()
        try await waitUntil { !model.running }
        XCTAssertNil(model.pairedResult)
        XCTAssertNil(model.nativeCorrelationStage)
        XCTAssertFalse(model.comparingMeters)
        XCTAssertEqual(model.settings.correction, "absent.ccmx")
        XCTAssertTrue(model.bypassCorrectionCalibration)
        XCTAssertNil(model.correctionDocument)
    }

    @MainActor
    func testXDRProfileTimingWarningBeforeColorimeterCapture() throws {
        guard ProcessInfo.processInfo.environment["ARGYLL_TEST_XDR_PREFLIGHT"] == "1" else {
            throw XCTSkip("Requires a connected Studio Display XDR for read-only preflight.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.localizedName == "Studio Display XDR" })
        let f = try fixture()
        defer { f.cleanup() }
        let model = f.model
        model.directDisplayID = NativeDisplayPatch.id(of: screen)
        XCTAssertTrue(model.spectroKitUsesXDR)
        model.nativeWorkflowKind = .calibrateAndProfile
        model.directInstrument = .colorimeter
        model.nativeWhitePoint = .d65
        XCTAssertNil(model.profileTimingWarning)
        model.directPatchDelay = .minute
        XCTAssertTrue(model.profileTimingWarning?.contains("30-minute") == true)
        model.nativeWhitePoint = .native
        XCTAssertNil(model.profileTimingWarning)
        model.useI1ProfilerWhiteTarget = true
        model.i1ProfilerWhiteTarget = .d65
        XCTAssertNotNil(model.profileTimingWarning)
        model.directPatchDelay = .long
        XCTAssertNil(model.profileTimingWarning)
        model.directPatchDelay = .minute
        model.nativeWorkflowKind = .profile
        XCTAssertNil(model.profileTimingWarning)
        model.nativeWorkflowKind = .calibrateAndProfile
        model.directInstrument = .spectrometer
        XCTAssertNil(model.profileTimingWarning)
        XCTAssertFalse(model.running)
    }

    @MainActor
    func testPatchWarningFollowsAppliedCCMXAndCurrentSelection() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let model = f.model
        model.directInstrument = .colorimeter
        model.directPatchArea = .quarter
        model.directPatchDelay = .long
        func write(_ name: String, _ id: String?) throws -> URL {
            let url = f.root.appendingPathComponent(name + ".ccmx")
            let tag = id.map { "ARGYLLSTUDIO_PATCH_PROTOCOL \"\($0)\"" } ?? ""
            try reviewFixtureCorrection(engine: tag).write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let old = try write("old", "L10_BLACK_300MS")
        let matched = try write("matched", "L25_BLACK_5000MS")
        try model.loadCorrection(old, apply: true)
        let warning = try XCTUnwrap(model.correctionPatchWarning)
        XCTAssertTrue(warning.contains("10% area · 300 ms"))
        XCTAssertTrue(warning.contains("25% area · 5 s"))
        try model.loadCorrection(matched)
        XCTAssertEqual(model.correctionPatchWarning, warning)
        let restored = StudioModel(defaults: f.defaults)
        restored.directInstrument = .colorimeter
        XCTAssertEqual(restored.correctionPatchWarning, warning)
        model.directPatchArea = .ten
        XCTAssertNotNil(model.correctionPatchWarning)
        model.directPatchDelay = .brief
        XCTAssertNil(model.correctionPatchWarning)
        model.directPatchArea = .quarter
        XCTAssertNotNil(model.correctionPatchWarning)
        model.directInstrument = .spectrometer
        XCTAssertNil(model.correctionPatchWarning)
        model.directInstrument = .displayPlusHL
        model.directPatchDelay = .long
        XCTAssertNotNil(model.correctionPatchWarning)
        try model.loadCorrection(matched, apply: true)
        XCTAssertNil(model.correctionPatchWarning)
        try model.loadCorrection(try write("matched", "L10_BLACK_300MS"), apply: true)
        XCTAssertNotNil(model.correctionPatchWarning)
        model.settings.correction = ""
        XCTAssertNil(model.correctionPatchWarning)
        try model.loadCorrection(try write("untagged", nil), apply: true)
        XCTAssertNil(model.correctionPatchWarning)
        try model.loadCorrection(try write("unsupported", "UNKNOWN"), apply: true)
        XCTAssertNil(model.correctionPatchWarning)
    }

    @MainActor
    func testGuidedArgyllMeasurementBlocksNativeCorrectionsAndKeepsArgyllCorrectionsAvailable() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.available = [.spotread, .dispcal]
        model.showWhitePatch = false
        let matrix = fixture.root.appendingPathComponent("engine-check.ccmx")
        for engine in ["", "COLORIMETER_MEASUREMENT_ENGINE \"Direct USB\""] {
            try reviewFixtureCorrection(engine: engine).write(to: matrix, atomically: true, encoding: .utf8)
            try model.loadCorrection(matrix, apply: true)
            XCTAssertTrue(model.calibrationPreviewError?.contains("requires Direct USB") == true)
            XCTAssertFalse(model.canStart)
            for measurement in [DisplayMeasurementMode.spot, .native, .calibrated] {
                model.measurementMode = measurement
                XCTAssertTrue(model.measurementPreviewError?.contains("requires Direct USB") == true)
                model.startWhiteMeasurement()
                XCTAssertFalse(model.running)
                XCTAssertTrue(model.error?.contains("requires Direct USB") == true)
            }
        }
        try reviewFixtureCorrection(engine: "COLORIMETER_MEASUREMENT_ENGINE \"ArgyllCMS\"").write(to: matrix, atomically: true, encoding: .utf8)
        try model.loadCorrection(matrix, apply: true)
        model.measurementMode = .spot
        XCTAssertNil(model.calibrationPreviewError)
        XCTAssertTrue(model.measurementCommand?.arguments.contains(matrix.path) == true)
    }

    func testNativeSerialAllowsAnAlternateLabelOnlyForSupportedFamilyCorrections() throws {
        let native = try CorrectionDocument(text: reviewFixtureCorrection(engine: "COLORIMETER_MEASUREMENT_ENGINE \"Direct USB\""))
        XCTAssertEqual(native.declaredInstrumentSerial, "Fixture.42")
        XCTAssertTrue(DirectInstrument.displayPlusHL.acceptsNativeCorrectionInstrument(native))
        XCTAssertFalse(DirectInstrument.spectrometer.acceptsNativeCorrectionInstrument(native))
        let unidentified = try CorrectionDocument(text: reviewFixtureCorrection(engine: "COLORIMETER_MEASUREMENT_ENGINE \"Direct USB\"", serial: " "))
        XCTAssertFalse(DirectInstrument.displayPlusHL.acceptsNativeCorrectionInstrument(unidentified))
        let legacy = try CorrectionDocument(text: reviewFixtureCorrection(engine: "COLORIMETER_MEASUREMENT_ENGINE \"ArgyllCMS\""))
        XCTAssertFalse(DirectInstrument.displayPlusHL.acceptsNativeCorrectionInstrument(legacy))
    }

    private func reviewFixtureCorrection(engine: String, serial: String = "Fixture.42") -> String {
        """
        CCMX
        ORIGINATOR "ArgyllStudio native correlation"
        INSTRUMENT "X-Rite i1Display Pro"
        INSTRUMENT_SERIAL "\(serial)"
        DISPLAY "Studio Display XDR"
        DISPLAY_TYPE_BASE_ID "1"
        DISPLAY_TYPE_REFRESH "NO"
        \(engine)
        NUMBER_OF_FIELDS 3
        BEGIN_DATA_FORMAT
        XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS 3
        BEGIN_DATA
        1 0 0
        0 1 0
        0 0 1
        END_DATA
        """
    }

    @MainActor
    func testStripResumeRejectsAnotherMeterAndAcceptsOriginalAfterReconnect() async throws {
        var connections: Set<UInt64> = [1]
        var serial: UInt32 = 3000011
        let fixture = try Fixture(i1Pro3Connections: { connections }, readPrintedStripMeterSerial: { serial })
        defer { fixture.cleanup() }
        let model = fixture.model
        model.available = [.targen, .printtarg, .chartread]
        let layout = """
        CTI2
        STEPS_IN_PASS "2"
        PASSES_IN_STRIPS2 "1"
        BEGIN_DATA_FORMAT
        SAMPLE_ID SAMPLE_LOC
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        1 "A1"
        2 "A2"
        END_DATA
        """
        try fixture.executable("targen", "from pathlib import Path\nPath('strip.ti1').write_text('target')")
        try fixture.executable("printtarg", """
        from pathlib import Path
        Path('strip.ti2').write_text(\(String(reflecting: layout)))
        Path('strip.tif').write_text('image')
        """)
        try fixture.executable("chartread", """
        from pathlib import Path
        import sys
        if '-?' in sys.argv:
            print("1 = 'usb49: (X-Rite i1 Pro 3)'")
            sys.exit(1)
        resume = '-r' in sys.argv
        output = Path('strip.ti3')
        assert output.exists() == resume
        rows = ['1 20 20 20', '2 30 30 30'] if resume else ['1 20 20 20']
        if resume and Path('../drop-first-id').exists():
            rows = rows[1:]
        output.write_text('CTI3\\nNUMBER_OF_FIELDS 4\\nBEGIN_DATA_FORMAT\\nSAMPLE_ID XYZ_X XYZ_Y XYZ_Z\\nEND_DATA_FORMAT\\n'
                          + f'NUMBER_OF_SETS {len(rows)}\\nBEGIN_DATA\\n'
                          + '\\n'.join(rows) + '\\nEND_DATA\\n')
        """)

        model.createPrintedStripChart(letter: true)
        try await waitUntil { !model.running }
        model.scanPrintedStripChart()
        try await waitUntil { !model.running }
        let partial = try XCTUnwrap(model.printedStripResult)
        XCTAssertEqual(partial.measured, 1)
        XCTAssertEqual(partial.meterSerial, serial)

        connections = [2]
        serial = 3000022
        model.scanPrintedStripChart(resume: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.status, "Failed")
        XCTAssertTrue(model.error?.contains("Reconnect the original meter (serial 3000011)") == true)
        XCTAssertEqual(model.printedStripResult?.url, partial.url)
        let rejectedFolder = try XCTUnwrap(model.currentDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejectedFolder.appendingPathComponent("strip.ti3").path))

        connections = [3]
        serial = partial.meterSerial
        let dropFirstID = fixture.output.appendingPathComponent("drop-first-id")
        try Data().write(to: dropFirstID)
        model.scanPrintedStripChart(resume: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.status, "Failed")
        XCTAssertTrue(model.error?.contains("previously measured patches") == true)
        XCTAssertEqual(model.printedStripResult?.url, partial.url)
        try FileManager.default.removeItem(at: dropFirstID)
        model.scanPrintedStripChart(resume: true)
        try await waitUntil { !model.running }
        XCTAssertEqual(model.status, "Complete")
        XCTAssertEqual(model.printedStripResult?.measured, 2)
        XCTAssertEqual(model.printedStripResult?.meterSerial, serial)
        XCTAssertEqual(try PrintedStripChart.measuredPatchCount(at: partial.url), 1)
    }

    @MainActor
    func testDirectCalibrationRemainsAvailableWithoutArgyll() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.useNativeCalibration = true
        XCTAssertTrue(fixture.model.available.isEmpty)
        XCTAssertTrue(fixture.model.canStartNativeCalibration)
        XCTAssertFalse(fixture.model.canStart)
    }

    @MainActor
    func testI1ProfilerWhiteTargetRequiresStandardObserverOnlyForDisplayCalibration() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.useI1ProfilerWhiteTarget = true
        model.i1ProfilerWhiteTarget = .d65
        model.settings.observer = "2015_2"

        XCTAssertTrue(model.canStartNativeMeasurement)
        XCTAssertFalse(model.canStartNativeCalibration)
        model.nativeWorkflowKind = .profile
        XCTAssertTrue(model.canStartNativeCalibration)

        model.nativeWorkflowKind = .calibrate
        model.settings.observer = "1931_2"
        XCTAssertTrue(model.canStartNativeCalibration)
    }

    @MainActor
    func testSharedDirectUSBSpectrumGridRestoresTheLastSelection() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        XCTAssertEqual(fixture.model.directSpectralGrid, .standard)
        fixture.model.directSpectralGrid = .fine
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).directSpectralGrid, .fine)
        fixture.model.directSpectralGrid = .standard
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).directSpectralGrid, .standard)
    }

    func testDirectSpotRangeAppliesOnlyToTheSupportedMeter() {
        let meter = DirectInstrument.spectrometer
        XCTAssertEqual(meter.displayLuminanceRange?.upperBound, 5_000)
        XCTAssertTrue(meter.whiteReadoutNotice(photometricY: 0.19, chromaticityReliable: false)?.contains("0.2 cd/m²") == true)
        XCTAssertNil(meter.whiteReadoutNotice(photometricY: 0.2, chromaticityReliable: true))
        XCTAssertNil(DirectInstrument.displayPlusHL.displayLuminanceRange)
        XCTAssertNil(DirectInstrument.colorimeter.displayLuminanceRange)
        XCTAssertEqual(DirectInstrument.colorimeter.whiteReadoutNotice(photometricY: 0.19, chromaticityReliable: false),
                       "Chromaticity is unavailable for this reading.")
    }

    @MainActor
    func testDirectUSBCorrectionCanStartWithoutArgyllOrImportedCharts() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        model.page = .corrections
        model.correctionSettings.kind = .ccmx
        model.correctionSettings.source = .direct
        model.settings.observer = "1964_10"
        model.correlationColorimeter = .displayPlusHL
        XCTAssertTrue(model.available.isEmpty)
        XCTAssertTrue(model.usesNativeToolsOnCurrentPage)
        XCTAssertTrue(model.canStartCorrection)
        XCTAssertNil(model.correctionCommand)
        XCTAssertEqual(model.measurementChartsDirectory.path, model.outputURL.appendingPathComponent("Corrections/Measurement Charts").path)
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).correlationColorimeter, .displayPlusHL)
        model.correctionSettings.kind = .ccss
        XCTAssertFalse(model.canStartCorrection)
    }

    @MainActor
    func testAllNativeColorimeterWorkflowsHonorThePersistedCorrection() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let missing = fixture.root.appendingPathComponent("selected.ccmx")
        fixture.model.settings.correction = missing.path
        let model = StudioModel(defaults: fixture.defaults)
        XCTAssertNil(model.nativeCorrectionURL, "The spectrometer uses its own calibration")
        model.directInstrument = .colorimeter
        XCTAssertEqual(model.nativeCorrectionURL, missing)

        for workflow in NativeMonitorWorkflowKind.allCases {
            model.error = nil
            model.nativeWorkflowKind = workflow
            model.startNativeCalibration()
            XCTAssertTrue(model.error?.contains("selected.ccmx") == true, workflow.rawValue)
            XCTAssertFalse(model.running, workflow.rawValue)
        }
        model.error = nil
        model.measurementMode = .direct
        model.startWhiteMeasurement()
        XCTAssertTrue(model.error?.contains("selected.ccmx") == true)
        XCTAssertFalse(model.running)
        model.settings.correction = ""
        XCTAssertNil(model.nativeCorrectionURL)
    }

    @MainActor
    func testUnreadableNativeProfileReportPreventsGenericInstallation() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let profile = fixture.root.appendingPathComponent("monitor.icc")
        let report = fixture.root.appendingPathComponent("monitor-report.json")
        try Data("{".utf8).write(to: report)
        for native in [true, false] {
            fixture.model.useNativeCalibration = native
            fixture.model.runProfile(profile, action: "install")
            XCTAssertFalse(fixture.model.running)
            XCTAssertTrue(fixture.model.error?.contains("session report") == true)
        }
    }

    @MainActor
    func testNativeICCUsesItsMeasuredDisplayWithLegacyCalibrationSelected() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let profile = fixture.root.appendingPathComponent("monitor.icc")
        try Data().write(to: profile)
        var report = NativeMonitorReport(
            displayName: "Offline review display", displayUUID: "fixture-offline-display",
            startingProfileHash: nil, meter: "i1Pro3 Plus", correction: nil,
            requested: MonitorCalibrationTarget(luminance: 120, whitePoint: .d65, tone: .gamma22),
            calibrationUnavailable: nil, calibrated: true, targetsMet: true, targetY: 120,
            white: SIMD3(114, 120, 131), black: .zero, whiteError: nil, maximumToneError: nil,
            maximumProfileYError: 0, meanProfileChromaticityError: nil,
            calibrationChart: [], profileChart: [], holdout: [], shadow: nil
        )
        report.profileSHA256 = NativeProfileAssignment.fingerprint(Data())
        try JSONEncoder().encode(report).write(to: fixture.root.appendingPathComponent("monitor-report.json"))
        try fixture.executable("dispwin", "print('Legacy assignment', flush=True)")
        fixture.model.useNativeCalibration = false
        fixture.model.settings.display = 2
        let trial = try JSONDecoder().decode(MonitorShadowCalibration.Report.self,
            from: Data(#"{"outcome":"applied","baseline":[],"candidate":[]}"#.utf8))
        let check = try JSONDecoder().decode(MonitorShadowCalibration.InstalledCheck.self,
            from: Data(#"{"readings":[],"white":[1,1,1],"passed":true}"#.utf8))
        let verification = NativeInstalledProfileReport(displayName: report.displayName, trial: trial,
                                                        verification: check, measuredSession: report)
        let refined = fixture.root.appendingPathComponent("monitor-shadow-refined.icc")
        try Data().write(to: refined)
        try JSONEncoder().encode(verification).write(to: fixture.root.appendingPathComponent("post-activation-shadow.json"))
        for file in [profile, refined] {
            fixture.model.showProfileInLibrary(file)
            try await waitUntil { fixture.model.selectedProfileMeasuredDisplay != nil }
            XCTAssertEqual(fixture.model.selectedProfileMeasuredDisplay, "Offline review display")
            fixture.model.runProfile(file, action: "install")
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.error, "The profiled display is disconnected.")
            XCTAssertFalse(fixture.model.log.contains("Legacy assignment"))
            try Data("different profile".utf8).write(to: file)
            fixture.model.runProfile(file, action: "install")
            XCTAssertFalse(fixture.model.running)
            XCTAssertTrue(fixture.model.error?.contains("does not match") == true)
        }
    }

    @MainActor
    func testRefinedProfileCannotUseGenericTargetWithoutMeasurementMetadata() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let profile = fixture.root.appendingPathComponent("monitor-shadow-refined.icc")
        for native in [true, false] {
            fixture.model.useNativeCalibration = native
            fixture.model.runProfile(profile, action: "install")
            XCTAssertFalse(fixture.model.running)
            XCTAssertTrue(fixture.model.error?.contains("verified display identity") == true)
        }
    }

    func testSavedCCMXSetupRequiresTheSamePhysicalDisplayAndPreset() throws {
        let setup = NativeCorrectionSetup(display: "display-a", preset: "factory-slot:1")
        let saved = try JSONDecoder().decode(NativeCorrectionSetup.self, from: JSONEncoder().encode(setup))
        XCTAssertNoThrow(try saved.validate(current: setup))
        XCTAssertThrowsError(try saved.validate(current: .init(display: "display-b", preset: setup.preset)))
        XCTAssertThrowsError(try saved.validate(current: .init(display: setup.display, preset: "factory-slot:2")))
    }

    @MainActor
    func testSidebarReportsTheWorkflowAndUsesAFriendlyLegacyFallback() throws {
        let fixture = try fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        model.page = .calibration
        model.useNativeCalibration = true
        XCTAssertTrue(model.usesNativeToolsOnCurrentPage)
        model.page = .measure
        model.measurementMode = .direct
        XCTAssertTrue(model.usesNativeToolsOnCurrentPage)
        model.measurementMode = .spot
        XCTAssertFalse(model.usesNativeToolsOnCurrentPage)
        XCTAssertEqual(model.legacyToolStatus, "ArgyllCMS unavailable")
        model.available = [.dispcal]
        XCTAssertEqual(model.legacyToolStatus, "ArgyllCMS available")
        model.discovery = Discovery(help: "Version 3.5.0")
        XCTAssertEqual(model.legacyToolStatus, "ArgyllCMS 3.5.0")
    }

    @MainActor
    func testFixturePreferencesAreIsolatedAndRestoreSettingsAcrossModelRecreation() async throws {
        let first = try fixture(); defer { first.cleanup() }
        let second = try fixture(); defer { second.cleanup() }
        first.model.settings.instrument = 7
        first.model.correctionSettings.name = "Fixture correction"
        first.model.outputPath = first.root.appendingPathComponent("custom sessions").path
        try first.model.addProfile(first.externalProfile)

        let restored = StudioModel(defaults: first.defaults)
        XCTAssertEqual(restored.settings.instrument, 7)
        XCTAssertEqual(restored.correctionSettings.name, "Fixture correction")
        XCTAssertEqual(restored.outputPath, first.model.outputPath)
        try await waitUntil { !restored.refreshingProfiles && !second.model.refreshingProfiles }
        XCTAssertEqual(restored.profiles.map(\.url), [first.externalProfile])
        XCTAssertNotEqual(second.model.settings.instrument, 7)
        XCTAssertNotEqual(second.model.correctionSettings.name, "Fixture correction")
        XCTAssertEqual(second.model.outputPath, second.output.path)
        XCTAssertTrue(second.model.profiles.isEmpty)
    }

    private var correctionSpectra: String {
        """
        CCSS
        DESCRIPTOR "Synthetic workflow fixture"
        SPECTRAL_BANDS "4"
        SPECTRAL_START_NM "380"
        SPECTRAL_END_NM "410"
        SPECTRAL_NORM "100"
        NUMBER_OF_FIELDS 5
        BEGIN_DATA_FORMAT
        SAMPLE_ID SPEC_380 SPEC_390 SPEC_400 SPEC_410
        END_DATA_FORMAT
        NUMBER_OF_SETS 1
        BEGIN_DATA
        1 10.0 20.0 30.0 40.0
        END_DATA
        """
    }

    @MainActor
    func testCorrectionFromFilesCopiesInputsValidatesOutputAndRequiresExplicitApplication() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let reference = fixture.root.appendingPathComponent("reference, measurements.ti3")
        try "measurement fixture".write(to: reference, atomically: true, encoding: .utf8)
        fixture.model.available = [.ccxxmake]
        fixture.model.correctionSettings.source = .files
        fixture.model.correctionSettings.referenceFile = reference.path
        fixture.model.correctionSettings.name = "My correction"
        try fixture.executable("ccxxmake", "import sys,pathlib\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nassert pathlib.Path('reference.ti3').read_text()=='measurement fixture'\npathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: correctionSpectra)))")
        XCTAssertTrue(fixture.model.canStartCorrection)
        fixture.model.startCorrection()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete"); XCTAssertNil(fixture.model.error)
        XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccss)
        let savedURL = try XCTUnwrap(fixture.model.savedCorrectionURL)
        XCTAssertEqual(savedURL, fixture.model.inspectedCorrectionURL)
        XCTAssertTrue(fixture.model.notice?.contains(savedURL.path) == true)
        XCTAssertTrue(try fixture.model.completeSessionLog.contains("[Saved correction: \(savedURL.path)]"))
        XCTAssertTrue(fixture.model.log.contains("-f|reference.ti3"))
        XCTAssertTrue(fixture.model.settings.correction.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.model.currentDirectory!.appendingPathComponent("commands.txt").path))
        try fixture.model.loadCorrection(try XCTUnwrap(fixture.model.inspectedCorrectionURL), apply: true)
        XCTAssertEqual(fixture.model.settings.correction, fixture.model.inspectedCorrectionURL?.path)
        let restored = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restored.correctionDocument?.kind, .ccss)
        XCTAssertEqual(restored.correctionSettings.name, "My correction")
        XCTAssertEqual(restored.savedCorrectionURL, savedURL)
        fixture.defaults.removeObject(forKey: "lastSavedCorrectionPath")
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).savedCorrectionURL, savedURL, "Recover the location saved by earlier app versions")
    }

    @MainActor
    func testNativeCorrelationFromFilesNeedsNoArgyllAndSavesHoldoutReport() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let rows = """
            100 0 0 10 2 1
            0 100 0 1 15 2
            0 0 100 1 2 20
            5 5 5 0.5 0.5 0.5
            """
        for (file, instrument) in [("reference", "X-Rite i1 Pro 3"), ("target", "i1Display Pro")] {
            let data = """
                CTI3
                DEVICE_CLASS "DISPLAY"
                COLOR_REP "RGB_XYZ"
                TARGET_INSTRUMENT "\(instrument)"
                DISPLAY_TYPE_BASE_ID "1"
                NORMALIZED_TO_Y_100 "NO"
                NUMBER_OF_FIELDS 6
                BEGIN_DATA_FORMAT
                RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z
                END_DATA_FORMAT
                NUMBER_OF_SETS 4
                BEGIN_DATA
                \(rows)
                END_DATA
                """
            try data.write(to: fixture.root.appendingPathComponent(file + ".ti3"), atomically: true, encoding: .utf8)
        }
        fixture.model.correctionSettings.kind = .ccmx
        fixture.model.correctionSettings.source = .files
        fixture.model.correctionSettings.referenceFile = fixture.root.appendingPathComponent("reference.ti3").path
        fixture.model.correctionSettings.colorimeterFile = fixture.root.appendingPathComponent("target.ti3").path
        XCTAssertTrue(fixture.model.available.isEmpty)
        XCTAssertTrue(fixture.model.canStartCorrection)
        fixture.model.startCorrection()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
        XCTAssertEqual(fixture.model.correlationResult?.validationCount, 1)
        let csv = try String(contentsOf: XCTUnwrap(fixture.model.correlationReportURL), encoding: .utf8)
        XCTAssertTrue(csv.contains("Within reference range"))
        XCTAssertEqual(fixture.model.correctionDocument?.metadata["ORIGINATOR"], "ArgyllStudio native correlation")
        XCTAssertEqual(fixture.model.correctionDocument?.metadata["OBSERVER"], "1931_2")
        XCTAssertTrue(fixture.model.settings.correction.isEmpty)
        let target = fixture.root.appendingPathComponent("target.ti3")
        let wrongObserver = try String(contentsOf: target, encoding: .utf8)
            .replacingOccurrences(of: "CTI3\n", with: "CTI3\nOBSERVER \"1964_10\"\n")
        try wrongObserver.write(to: target, atomically: true, encoding: .utf8)
        fixture.model.startCorrection()
        try await waitUntil { !fixture.model.running }
        XCTAssertTrue(fixture.model.error?.contains("CIE 1931") == true)
    }

    @MainActor
    func testI1ProfilerChartImportRequiresClearingArgyllFlags() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        let mode = NativeCorrelationReferenceColorimetry.i1ProfilerModel
        let measured = try NativeCorrelationChart.patches.map { rgb in
            var spectrum = Array(repeating: 0.0, count: NativeSpectralGrid.standard.sampleCount)
            spectrum[23] = 10 * rgb.x
            spectrum[15] = 10 * rgb.y
            spectrum[7] = 10 * rgb.z
            return try CIE1931.reading(spectrum: spectrum)
        }
        let modeled = try measured.map(mode.referenceReading)
        let raw = measured.map {
            NativeMeterReading(x: $0.x, y: $0.y, z: $0.z, spectrum: [], minimumChromaticityLuminance: 0)
        }
        let referenceURL = fixture.root.appendingPathComponent("reference.ti3")
        let targetURL = fixture.root.appendingPathComponent("target.ti3")
        let reference = try NativeCorrelationChart.ti3(
            readings: modeled, meter: "X-Rite i1Pro3 Plus", serial: nil, display: "Fixture",
            displayUUID: "display", presetID: "preset", spectral: true, referenceColorimetry: mode)
        let target = try NativeCorrelationChart.ti3(
            readings: raw, meter: "i1Display Pro", serial: "123", display: "Fixture",
            displayUUID: "display", presetID: "preset", spectral: false)
        try reference.write(to: referenceURL, atomically: true, encoding: .utf8)
        try target.write(to: targetURL, atomically: true, encoding: .utf8)
        model.settings.observer = CIEObserver.cie2015Two.rawValue
        model.correctionSettings.kind = .ccmx
        model.correctionSettings.source = .files
        model.correctionSettings.extra = "-D 1"
        model.correctionSettings.referenceFile = referenceURL.path
        model.correctionSettings.colorimeterFile = targetURL.path

        XCTAssertTrue(model.usesNativeCorrelation)
        XCTAssertTrue(model.hasAdditionalCorrectionFlags)
        XCTAssertFalse(model.canStartCorrection)
        XCTAssertTrue(model.correctionPreviewError?.contains("Clear Additional ccxxmake flags") == true)
        model.startCorrection()
        XCTAssertNil(model.currentDirectory)
        XCTAssertEqual(model.correctionSettings.extra, "-D 1")

        model.correctionSettings.extra = ""
        XCTAssertTrue(model.canStartCorrection)
        model.startCorrection()
        try await waitUntil { !model.running }
        XCTAssertEqual(model.status, "Complete")
        XCTAssertEqual(model.correctionDocument?.referenceColorimetry, mode)
    }

    @MainActor
    func testMissingOrInvalidCorrectionOutputNeverReportsSuccess() async throws {
        for content in [Optional<String>.none, "CCSS\n"] {
            let fixture = try fixture(); defer { fixture.cleanup() }
            fixture.model.available = [.ccxxmake]
            let script = content.map { "import pathlib,sys\npathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: $0)))" } ?? "pass"
            try fixture.executable("ccxxmake", script)
            fixture.model.startCorrection()
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Failed")
            XCTAssertNotNil(fixture.model.error); XCTAssertNil(fixture.model.correctionDocument)
            XCTAssertFalse(fixture.model.correctionSession)
            XCTAssertNil(fixture.model.savedCorrectionURL)
        }
    }

    @MainActor
    func testCorrectionMenuButtonsDoNotSendChoicesDuringCalibrationPrompts() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.available = [.ccxxmake]
        let script = """
        import os,sys,tty,pathlib
        tty.setraw(0)
        def menu(ready):
            print('Press 1 .. 4:',flush=True)
            print('1) Select an instrument',flush=True)
            print('2) Measure test patches',flush=True)
            print('3) Save Colorimeter Calibration Spectral Set' if ready else '3) [ Save Colorimeter Calibration Spectral Set ]',flush=True)
            print('4) Exit',flush=True)
        menu(False)
        assert os.read(0,1)==b'2'
        print('Place on the reflective white reference, then hit any key to continue:',flush=True)
        assert os.read(0,1)==b' '
        menu(True)
        assert os.read(0,1)==b'3'
        pathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: correctionSpectra)))
        print('Fixture saved',flush=True)
        menu(True)
        assert os.read(0,1)==b'4'
        """
        try fixture.executable("ccxxmake", script)
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady }
        XCTAssertFalse(fixture.model.correctionCanSave)
        fixture.model.sendCorrectionChoice(3) // Not enabled until reference readings exist.
        fixture.model.sendCorrectionChoice(2)
        try await waitUntil { fixture.model.log.contains("reflective white reference") && fixture.model.waitingForInput }
        XCTAssertFalse(fixture.model.correctionMenuReady)
        fixture.model.sendCorrectionChoice(3) // Must not consume the tile prompt's key.
        fixture.model.send(" ")
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
        fixture.model.sendCorrectionChoice(3)
        try await waitUntil { fixture.model.log.contains("Fixture saved") && fixture.model.correctionMenuReady }
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccss)
    }

    @MainActor
    func testCCMXGuidesTheHandoffFromReferenceToColorimeterThenSaveAndExit() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.available = [.ccxxmake]
        fixture.model.correctionSettings.kind = .ccmx
        let matrix = """
        CCMX
        DESCRIPTOR "Synthetic CCMX workflow fixture"
        NUMBER_OF_FIELDS 3
        BEGIN_DATA_FORMAT
        XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS 3
        BEGIN_DATA
        1 0 0
        0 1 0
        0 0 1
        END_DATA
        """
        let script = """
        import os,sys,tty,pathlib
        tty.setraw(0)
        def menu(reference=False,target=False,device=2):
            if reference: print('[Got spectrometer readings]',flush=True)
            if target: print('[Got colorimeter readings]',flush=True)
            print('Press 1 .. 4:',flush=True)
            name='usb49: (X-Rite i1 Pro 3)' if device==2 else 'hid33: (X-Rite i1 DisplayPro, ColorMunki Display)'
            print("1) Select an instrument, Currently %d ( '%s')"%(device,name),flush=True)
            print('2) Measure test patches with current instrument',flush=True)
            print('3) Compute Colorimeter Correction Matrix & save it' if reference and target else '3) [ Compute Colorimeter Correction Matrix & save it ]',flush=True)
            print('4) Exit',flush=True)
        menu()
        assert os.read(0,1)==b'2'
        print('Place the instrument on its reflective white reference, then hit any key to continue:',flush=True)
        assert os.read(0,1)==b' '
        print('patch 19 of 19',flush=True)
        menu(reference=True)
        assert os.read(0,1)==b'1'
        print("    1 = 'hid33: (X-Rite i1 DisplayPro, ColorMunki Display)'",flush=True)
        print("    2 = 'usb49: (X-Rite i1 Pro 3)'",flush=True)
        print('Select device 1 - 2:',flush=True)
        assert os.read(0,1)==b'1'
        menu(reference=True,device=1)
        assert os.read(0,1)==b'2'
        print('Place instrument on test window. Hit any key to continue:',flush=True)
        assert os.read(0,1)==b' '
        menu(reference=True,target=True,device=1)
        assert os.read(0,1)==b'3'
        pathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: matrix)))
        menu(reference=True,target=True,device=1)
        assert os.read(0,1)==b'4'
        """
        try fixture.executable("ccxxmake", script)
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady }
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("First use the i1Pro3 Plus"))
        fixture.model.sendCorrectionChoice(2)
        fixture.model.showConsole = false
        try await waitUntil { fixture.model.waitingForInput }
        XCTAssertFalse(fixture.model.showConsole, "Keep the console closed while the meter is still in use")
        fixture.model.send(" ")
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionProgress.referenceMeasured }
        XCTAssertTrue(fixture.model.showConsole, "Bring back Select meter after the reference pass")
        XCTAssertNil(fixture.model.patchProgress)
        XCTAssertFalse(fixture.model.correctionCanSave)
        XCTAssertFalse(fixture.model.correctionProgress.colorimeterMeasured)
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("select the i1Display Pro"))
        fixture.model.sendCorrectionChoice(3) // Save must wait for the second meter.
        fixture.model.clearOutput()
        XCTAssertTrue(fixture.model.correctionProgress.referenceMeasured)
        fixture.model.sendCorrectionChoice(1)
        try await waitUntil { !fixture.model.correctionInstrumentChoices.isEmpty }
        let colorimeter = try XCTUnwrap(fixture.model.correctionInstrumentChoices.first { $0.id == 1 })
        fixture.model.selectCorrectionInstrument(colorimeter)
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionProgress.selectedInstrument?.id == 1 }
        fixture.model.sendCorrectionChoice(2)
        fixture.model.showConsole = false
        try await waitUntil { fixture.model.waitingForInput }
        fixture.model.selectCorrectionInstrument(colorimeter) // A stale device button must not answer the placement prompt.
        fixture.model.send(" ")
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
        XCTAssertTrue(fixture.model.showConsole, "Bring back Save correction after the colorimeter pass")
        XCTAssertTrue(fixture.model.correctionProgress.colorimeterMeasured)
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("Both meters have finished"))
        fixture.model.sendCorrectionChoice(3)
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved }
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("Choose Finish / Exit"))
        let savedURL = try XCTUnwrap(fixture.model.savedCorrectionURL)
        XCTAssertEqual(savedURL, fixture.model.correctionsDirectory.appendingPathComponent("display-correction.ccmx"))
        XCTAssertEqual(fixture.model.visibleSavedCorrectionURL, savedURL, "Show the location immediately after Save, before Exit")
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccmx)
        XCTAssertEqual(fixture.model.correctionDocument?.metadata["OBSERVER"], "1931_2")
        XCTAssertTrue(fixture.model.settings.correction.isEmpty)
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady }
        XCTAssertFalse(fixture.model.correctionProgress.referenceMeasured)
        XCTAssertFalse(fixture.model.correctionProgress.colorimeterMeasured)
        XCTAssertFalse(fixture.model.correctionSaved)
        XCTAssertNil(fixture.model.visibleSavedCorrectionURL, "Do not present an earlier file as the new session's result")
        fixture.model.stop()
        try await waitUntil { !fixture.model.running }
    }

    @MainActor
    func testSavedCorrectionCopyKeepsExactDataAndRestoresItsLocationWithoutChangingTheActiveFile() async throws {
        let fixture = try readyCCMXFixture(); defer { fixture.cleanup() }
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
        fixture.model.sendCorrectionChoice(3)
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved }
        let original = try XCTUnwrap(fixture.model.savedCorrectionURL)
        let originalData = try Data(contentsOf: original)
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertEqual(fixture.model.page, .corrections)
        try fixture.model.loadCorrection(original, apply: true)
        XCTAssertEqual(fixture.model.settings.correction, original.path)

        let copy = fixture.root.appendingPathComponent("My display correction.ccmx")
        try fixture.model.saveCorrectionCopy(to: copy)
        XCTAssertEqual(try Data(contentsOf: copy), originalData)
        XCTAssertEqual(try Data(contentsOf: original), originalData)
        XCTAssertEqual(fixture.model.savedCorrectionURL, copy)
        XCTAssertEqual(fixture.model.settings.correction, original.path)
        let restored = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restored.savedCorrectionURL, copy)
        XCTAssertEqual(restored.inspectedCorrectionURL, original)
        XCTAssertEqual(restored.settings.correction, original.path)
        try restored.loadCorrection(copy, apply: true)
        XCTAssertEqual(restored.settings.correction, copy.path)
        XCTAssertEqual(restored.inspectedCorrectionURL, copy)
    }

    @MainActor
    func testOpeningRecoveredCorrectionRestoresFileActionsBeforeAndAfterRelaunch() throws {
        for moveWhileOpen in [false, true] {
            let fixture = try fixture(); defer { fixture.cleanup() }
            let original = fixture.root.appendingPathComponent("original.ccss")
            let recovered = fixture.root.appendingPathComponent("recovered.ccss")
            try correctionSpectra.write(to: original, atomically: true, encoding: .utf8)
            fixture.defaults.set(original.path, forKey: "lastSavedCorrectionPath")
            fixture.defaults.set(original.path, forKey: "lastCorrectionPath")

            let model: StudioModel
            if moveWhileOpen {
                model = StudioModel(defaults: fixture.defaults)
                XCTAssertEqual(model.savedCorrectionURL, original)
                try FileManager.default.moveItem(at: original, to: recovered)
            } else {
                try FileManager.default.moveItem(at: original, to: recovered)
                model = StudioModel(defaults: fixture.defaults)
                XCTAssertNil(model.savedCorrectionURL)
            }
            try model.loadCorrection(recovered)
            XCTAssertEqual(model.savedCorrectionURL, recovered)
            XCTAssertEqual(model.visibleSavedCorrectionURL, recovered)
            XCTAssertTrue(model.settings.correction.isEmpty, "Opening the recovered file must not automatically apply it")

            let copy = fixture.root.appendingPathComponent("recovered-copy.ccss")
            try model.saveCorrectionCopy(to: copy)
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: recovered))
            XCTAssertEqual(model.savedCorrectionURL, copy)
            try model.loadCorrection(copy, apply: true)
            XCTAssertEqual(model.settings.correction, copy.path)
            XCTAssertEqual(StudioModel(defaults: fixture.defaults).visibleSavedCorrectionURL, copy)
        }
    }

    @MainActor
    func testCorrectionCopyDestinationsPersistInCompletedSessionLogAfterClearingOutput() async throws {
        let fixture = try readyCCMXFixture(); defer { fixture.cleanup() }
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
        fixture.model.sendCorrectionChoice(3)
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved }
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        let logURL = try XCTUnwrap(fixture.model.sessionLogURL)
        let originalLog = try String(contentsOf: logURL, encoding: .utf8)

        fixture.model.clearOutput()
        let firstCopy = fixture.root.appendingPathComponent("first-copy.ccmx")
        try fixture.model.saveCorrectionCopy(to: firstCopy)
        let firstLog = try fixture.model.completeSessionLog
        XCTAssertTrue(firstLog.hasPrefix(originalLog), "Appending a copy event must preserve the measurement log")
        XCTAssertTrue(firstLog.contains("[Saved correction: \(firstCopy.path)]"))
        XCTAssertEqual(firstLog, try String(contentsOf: logURL, encoding: .utf8))

        fixture.model.clearOutput()
        XCTAssertEqual(try fixture.model.completeSessionLog, firstLog)
        let secondCopy = fixture.root.appendingPathComponent("second-copy.ccmx")
        try fixture.model.saveCorrectionCopy(to: secondCopy)
        let fullLog = try fixture.model.completeSessionLog
        XCTAssertTrue(fullLog.hasPrefix(firstLog))
        XCTAssertTrue(fullLog.contains("[Saved correction: \(secondCopy.path)]"))
        XCTAssertEqual(fullLog, try String(contentsOf: logURL, encoding: .utf8))
        fixture.model.clearOutput()
        XCTAssertEqual(try fixture.model.completeSessionLog, fullLog)
    }

    @MainActor
    func testCorrectionLineInputTracksSavedReadingsAcrossRemeasurement() async throws {
        let fixture = try readyCCMXFixture(); defer { fixture.cleanup() }
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }

        fixture.model.input = "3"
        fixture.model.sendInput() // The menu-choice field's Return / Send line path.
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved }
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("Choose Finish / Exit"))

        fixture.model.input = "2"
        fixture.model.sendInput()
        XCTAssertFalse(fixture.model.correctionSaved, "Remeasuring must immediately invalidate the saved-reading status")
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.log.contains("Measured reading 1") }
        XCTAssertFalse(fixture.model.correctionSaved)
        XCTAssertTrue(fixture.model.correctionNextInstruction.contains("Choose Save correction"))

        fixture.model.send("3\r\n") // Also accept CRLF without changing the bytes sent to Argyll.
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved && fixture.model.log.contains("Saved reading 1") }
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertEqual(fixture.model.correctionDocument?.title, "Read 1")
    }

    @MainActor
    func testChangingCorrectionKindOrSourceClearsCompletionWithoutUnloadingFile() async throws {
        for changeSource in [false, true] {
            let fixture = try readyCCMXFixture(); defer { fixture.cleanup() }
            fixture.model.startCorrection()
            try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
            fixture.model.sendCorrectionChoice(3)
            try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionSaved }
            fixture.model.sendCorrectionChoice(4)
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Complete")
            XCTAssertTrue(fixture.model.correctionProgress.referenceMeasured)
            XCTAssertTrue(fixture.model.correctionProgress.colorimeterMeasured)
            let correctionURL = try XCTUnwrap(fixture.model.inspectedCorrectionURL)
            try fixture.model.loadCorrection(correctionURL, apply: true)

            fixture.model.correctionSettings.name = "Another description"
            XCTAssertTrue(fixture.model.correctionSaved, "Editing metadata alone must not reset the completed session")
            if changeSource { fixture.model.correctionSettings.source = .files }
            else { fixture.model.correctionSettings.kind = .ccss }
            XCTAssertEqual(fixture.model.correctionProgress, CorrectionProgress())
            XCTAssertFalse(fixture.model.correctionSaved)
            XCTAssertFalse(fixture.model.correctionCanSave)
            XCTAssertTrue(fixture.model.correctionInstrumentChoices.isEmpty)
            XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccmx)
            XCTAssertEqual(fixture.model.inspectedCorrectionURL, correctionURL)
            XCTAssertEqual(fixture.model.settings.correction, correctionURL.path)
        }
    }

    @MainActor
    func testCustomObserverImportPersistsAndReportKeepsTheObserverUsedAtStart() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        // Synthetic data tests the import/command path; it is not Apple CMF data.
        let source = fixture.root.appendingPathComponent("Generic fixture.csv")
        try "wavelength_nm,x_bar,y_bar,z_bar\n380,0.1,0.2,0.3\n390,0.2,0.3,0.4\n400,0.3,0.4,0.5\n410,0.2,0.1,0.3\n".write(to: source, atomically: true, encoding: .utf8)
        fixture.model.measurementMode = .native
        fixture.model.available = [.dispcal]
        fixture.model.settings.observer = ObserverFile.appleSelection
        XCTAssertFalse(fixture.model.canStartMeasurement)
        XCTAssertNotNil(fixture.model.measurementPreviewError)
        try fixture.model.importObserver(source, apple: true, directory: fixture.root.appendingPathComponent("Imported observers"))
        let file = try XCTUnwrap(fixture.model.settings.appleObserver)
        try FileManager.default.removeItem(at: source)
        XCTAssertTrue(fixture.model.canStartMeasurement)
        let restored = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restored.settings.appleObserver, file)
        XCTAssertEqual(restored.settings.observer, ObserverFile.appleSelection)
        try fixture.executable("dispcal", "import sys,time\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\ntime.sleep(0.1)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        fixture.model.settings.observer = "1931_2"
        try await waitUntil { !fixture.model.running }
        let reading = try XCTUnwrap(fixture.model.latestReading)
        XCTAssertEqual(reading.observer, ObserverFile.appleSelection)
        XCTAssertEqual(reading.observerSHA256, file.sha256)
        XCTAssertTrue(fixture.model.log.contains("-Q|\(file.path)"))
        XCTAssertTrue(try fixture.model.completeSessionLog.contains(file.sha256))
    }

    @MainActor
    private func fixture() throws -> Fixture { try Fixture() }

    @MainActor
    private func readyCCMXFixture() throws -> Fixture {
        let fixture = try Fixture()
        fixture.model.available = [.ccxxmake]
        fixture.model.correctionSettings.kind = .ccmx
        let matrix = """
        CCMX
        DESCRIPTOR "Workflow fixture"
        NUMBER_OF_FIELDS 3
        BEGIN_DATA_FORMAT
        XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS 3
        BEGIN_DATA
        1 0 0
        0 1 0
        0 0 1
        END_DATA
        """
        try fixture.executable("ccxxmake", """
        import os,sys,tty,pathlib
        tty.setraw(0)
        readings=0
        matrix=\(String(reflecting: matrix))
        def menu():
            print('[Got spectrometer readings]\\n[Got colorimeter readings]',flush=True)
            print('Press 1 .. 4:',flush=True)
            print('1) Select an instrument',flush=True)
            print('2) Measure test patches',flush=True)
            print('3) Compute Colorimeter Correction Matrix & save it',flush=True)
            print('4) Exit',flush=True)
        menu()
        while True:
            key=os.read(0,1)
            if not key or key==b'4': break
            if key==b'2':
                readings+=1
                print('Measured reading %d'%readings,flush=True)
            elif key==b'3':
                pathlib.Path(sys.argv[-1]).write_text(matrix.replace('Workflow fixture','Read %d'%readings))
                print('Saved reading %d'%readings,flush=True)
            menu()
        """)
        return fixture
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for the session state")
    }

    private var displayReport: String {
        """
        Uncalibrated response:
        Black level = 0.1200 cd/m^2
        50%   level = 26.40 cd/m^2
        White level = 123.45 cd/m^2
        Aprox. gamma = 2.20
        Contrast ratio = 1029:1
        White chromaticity coordinates 0.3127, 0.3290
        White    Correlated Color Temperature = 6504K, DE 2K to locus = 0.1
        White Correlated Daylight Temperature = 6500K, DE 2K to locus = 0.1
        """
    }

    @MainActor
    func testNativeMonitorReportIsDefaultAndRunsDispcalWithoutSpotreadOrExtraPatch() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).measurementMode, .native)
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "import sys\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
        XCTAssertTrue(fixture.model.log.contains("ARGS:-R|-v"))
        XCTAssertFalse(fixture.model.log.contains("spotread"))
        XCTAssertFalse(fixture.model.log.contains("[white patch]"))
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
        XCTAssertEqual(fixture.model.latestReading?.cct, 6504)
        XCTAssertEqual(fixture.model.readings.count, 1)
        XCTAssertEqual(fixture.model.readings.first?.method, "Native display · -R")
    }

    @MainActor
    func testCurrentCalibrationMonitorReportUsesLowercaseR() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .calibrated
        try fixture.executable("dispcal", "import sys\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertTrue(fixture.model.log.contains("ARGS:-r|-v"))
        XCTAssertEqual(fixture.model.latestReading?.method, "Current calibration · -r")
        XCTAssertEqual(fixture.model.status, "Complete")
    }

    @MainActor
    func testClearOutputDuringAReportPreservesCommandParsingAndTheCompleteLog() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "import os,tty\ntty.setraw(0)\nprint('before-clear\\nHit any key to continue:',flush=True)\nos.read(0,1)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { fixture.model.waitingForInput }
        fixture.model.clearOutput()
        XCTAssertTrue(fixture.model.log.isEmpty)
        XCTAssertTrue(fixture.model.running)
        fixture.model.send("a")
        try await waitUntil { !fixture.model.running }
        XCTAssertFalse(fixture.model.log.contains("before-clear"))
        XCTAssertTrue(try fixture.model.completeSessionLog.contains("before-clear"))
        XCTAssertTrue(try fixture.model.completeSessionLog.contains("White level = 123.45"))
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
        let url = try XCTUnwrap(fixture.model.sessionLogURL)
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try fixture.model.completeSessionLog)
        fixture.model.clearOutput()
        XCTAssertEqual(fixture.model.readings.count, 1)
    }

    @MainActor
    func testIncompleteMonitorReportCannotBecomeASuccessfulReading() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "print('White level = 123.45 cd/m^2',flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.readings.isEmpty)
        XCTAssertTrue(fixture.model.error?.contains("complete monitor report") == true)
    }

    @MainActor
    func testNativeBypassWarningIsPreservedInReadoutAndReadingProvenance() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        let output = "Warning: Unable to access to VideoLUTs so can't be sure colors are native\n" + displayReport
        try fixture.executable("dispcal", "print(\(String(reflecting: output)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNotNil(fixture.model.whiteReadoutNotice)
        XCTAssertEqual(fixture.model.latestReading?.method, "Native requested · bypass unconfirmed")
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
    }

    @MainActor
    func testExplicitHelpRequestIsNotReportedAsACommandFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("iccdump", "import sys\nprint('Diagnostic: Usage requested',flush=True)\nsys.exit(1)")
        fixture.model.expertTool = .iccdump
        fixture.model.expertArguments = "-?"
        fixture.model.expertDirectory = fixture.root.path
        fixture.model.runExpert()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
    }

    @MainActor
    func testInvalidArgumentsBeforeAHelpFlagStillReportFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("iccdump", "import sys\nprint('Diagnostic: Flag -Z not recognised',flush=True)\nsys.exit(1)")
        fixture.model.expertTool = .iccdump
        fixture.model.expertArguments = "-Z -?"
        fixture.model.expertDirectory = fixture.root.path
        fixture.model.runExpert()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertNotNil(fixture.model.error)
    }

    @MainActor
    func testRelativeAndAmbientReadingsStayInConsoleAndOutOfAbsoluteHistory() async throws {
        for mode in ["-eb", "-a", "-ew"] {
            let fixture = try fixture(); defer { fixture.cleanup() }
            try fixture.executable("spotread", "print('Result is XYZ: 95.05 100 108.88, Yxy: 100 0.31271 0.32902',flush=True)")
            fixture.model.showWhitePatch = false
            fixture.model.whiteExtra = mode
            fixture.model.startWhiteMeasurement()
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Complete")
            XCTAssertNil(fixture.model.latestReading)
            XCTAssertTrue(fixture.model.readings.isEmpty)
            XCTAssertNotNil(fixture.model.whiteReadoutNotice)
            XCTAssertTrue(fixture.model.log.contains("Yxy: 100"))
        }
    }

    @MainActor
    func testSpotStreamKeepsBatchedReadingsAndCompletesSplitFieldsAtEOF() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", """
        import os,time
        os.write(1, b'Instrument Type: Fixture meter\\nResult is Yxy: 10 .3 .3\\nCCT = 5000\\nResult is Yxy: 20 .3 .')
        time.sleep(0.05)
        os.write(1, b'32\\nCCT = 65')
        time.sleep(0.05)
        os.write(1, b'04')
        """)
        fixture.model.showWhitePatch = false
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        let readings = fixture.model.readings
        XCTAssertEqual(readings.map(\.luminance), [10, 20])
        XCTAssertEqual(readings.map(\.cct), [5000, 6504])
        XCTAssertEqual(readings.last?.y, 0.32)
        XCTAssertTrue(readings.allSatisfy { $0.instrumentName == "Fixture meter" })
        let directory = try XCTUnwrap(fixture.model.currentDirectory)
        let data = try Data(contentsOf: directory.appendingPathComponent("readings.json"))
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: data), readings)
    }

    @MainActor
    func testDeletingWhiteReadingsPersistsHistoryAndKeepsLateTemperatureInTheArchive() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        try fixture.executable("spotread", """
        import os
        print('Result is Yxy: 110 .31 .33', flush=True)
        print('Result is Yxy: 120 .31 .33', flush=True)
        print('Result is Yxy: 130 .31 .33', flush=True)
        os.read(0, 1)
        print('CCT = 6504', flush=True)
        """)
        model.showWhitePatch = false
        model.startWhiteMeasurement()
        try await waitUntil { model.readings.count == 3 }
        let original = model.readings
        let first = try XCTUnwrap(original.first)
        let middle = try XCTUnwrap(original.dropFirst().first)
        let last = try XCTUnwrap(original.last)

        model.deleteWhiteReadings([middle.id])
        XCTAssertEqual(model.latestReading?.id, last.id)
        model.deleteWhiteReadings([last.id])
        XCTAssertEqual(model.latestReading?.id, first.id)
        model.send("\n")
        try await waitUntil { !model.running }

        let reopened = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(reopened.readings, [first])
        let csv = WhiteReading.csv(reopened.readings)
        XCTAssertTrue(csv.contains(",110.0,"))
        XCTAssertFalse(csv.contains(",120.0,"))
        XCTAssertFalse(csv.contains(",130.0,"))

        let directory = try XCTUnwrap(model.currentDirectory)
        let data = try Data(contentsOf: directory.appendingPathComponent("readings.json"))
        let archive = try JSONDecoder().decode([WhiteReading].self, from: data)
        XCTAssertEqual(archive.map(\.id), original.map(\.id))
        XCTAssertEqual(archive.last?.cct, 6504)

        model.deleteWhiteReadings([first.id])
        XCTAssertNil(model.latestReading)
        XCTAssertTrue(StudioModel(defaults: fixture.defaults).readings.isEmpty)
    }

    @MainActor
    func testDeletingAllWhiteReadingsUsesTheConfirmedIDs() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let model = fixture.model
        try fixture.executable("spotread", """
        import os
        print('Result is Yxy: 110 .31 .33', flush=True)
        print('Result is Yxy: 120 .31 .33', flush=True)
        os.read(0, 1)
        print('Result is Yxy: 130 .31 .33', flush=True)
        """)
        model.showWhitePatch = false
        model.startWhiteMeasurement()
        try await waitUntil { model.readings.count == 2 }
        let confirmedIDs = Set(model.readings.map(\.id))
        model.send("\n")
        try await waitUntil { !model.running }
        let newest = try XCTUnwrap(model.latestReading)
        XCTAssertEqual(newest.luminance, 130)

        model.deleteWhiteReadings(confirmedIDs)
        XCTAssertEqual(model.readings, [newest])
        XCTAssertEqual(model.latestReading, newest)
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).readings, [newest])

        model.deleteWhiteReadings(Set(model.readings.map(\.id)))
        XCTAssertTrue(model.readings.isEmpty)
        XCTAssertNil(model.latestReading)
        XCTAssertTrue(StudioModel(defaults: fixture.defaults).readings.isEmpty)
        XCTAssertEqual(WhiteReading.csv(model.readings).split(separator: "\n").count, 1)
    }

    @MainActor
    func testNonfiniteOutputPreservesValidHistoryAndSessionArchive() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", """
        for i in range(1, 103):
            print(f'Result is Yxy: {i} .31 .33')
        print('Result is Yxy: 1e309 .31 .33')
        print('CCT = 6500')
        """)
        fixture.model.showWhitePatch = false
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        let recent = StudioModel(defaults: fixture.defaults).readings
        XCTAssertEqual(recent.map(\.luminance), (3...102).map(Double.init))
        XCTAssertNil(recent.last?.cct)
        let directory = try XCTUnwrap(fixture.model.currentDirectory)
        let data = try Data(contentsOf: directory.appendingPathComponent("readings.json"))
        let archive = try JSONDecoder().decode([WhiteReading].self, from: data)
        XCTAssertEqual(archive.map(\.luminance), (1...102).map(Double.init))
        XCTAssertEqual(archive.last?.id, recent.last?.id)
    }

    @MainActor
    func testAbsoluteMeasurementStillCreatesAReading() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "print('Result is XYZ: 114.2 120.8 131.5, Yxy: 120.8 0.31271 0.32902\\nCCT = 6504K',flush=True)")
        fixture.model.showWhitePatch = false
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNil(fixture.model.whiteReadoutNotice)
        XCTAssertEqual(fixture.model.latestReading?.luminance, 120.8)
        XCTAssertEqual(fixture.model.readings.count, 1)
    }

    @MainActor
    func testUSBErrorFloodEndsDisplayReportAndAllowsRetry() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", """
            import signal, sys, time
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            sys.stdout.write("icoms_usb_transaction: ReadPipeAsync failed with 0xe0000")
            sys.stdout.flush()
            time.sleep(0.1)
            print("2c0", flush=True)
            while True:
                print("icoms_usb_transaction: ReadPipeAsync failed with 0xe00002c0", flush=True)
            """)
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("The instrument disconnected") == true)
        XCTAssertTrue(fixture.model.log.contains("dispcal exited with status 137"))
        XCTAssertLessThan(try fixture.model.completeSessionLog.utf8.count, 16_384)

        let correction = fixture.root.appendingPathComponent("test matrix.ccmx")
        fixture.model.settings.correction = correction.path
        let report = "Product Name: i1Display3\n" + displayReport
        try fixture.executable("dispcal", "print(\(String(reflecting: report)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNil(fixture.model.error)
        let reading = try XCTUnwrap(fixture.model.latestReading)
        XCTAssertEqual(reading.instrumentName, "i1Display3")
        XCTAssertEqual(reading.correctionPath, correction.path)
        XCTAssertTrue(WhiteReading.csv([reading]).contains(correction.path))
    }

    @MainActor
    func testI1Pro3ReconnectEndsSpotSessionEvenWithoutTerminalErrors() async throws {
        var connections: Set<UInt64> = [123]
        let fixture = try Fixture(i1Pro3Connections: { connections }); defer { fixture.cleanup() }
        fixture.model.available = [.spotread, .dispwin]
        try fixture.executable("spotread", "import time\nprint('Instrument Type: X-Rite i1 Pro 3 Plus',flush=True)\ntime.sleep(30)")
        try fixture.executable("dispwin", "import time\nprint('Patch no 1 color 1 1 1', flush=True)\ntime.sleep(30)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { fixture.model.log.contains("Instrument Type:") }
        connections = [456]
        try await waitUntil { !fixture.model.running && fixture.model.canStartMeasurement }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("Reconnect it") == true)
        XCTAssertTrue(fixture.model.readings.isEmpty)
    }

    @MainActor
    func testWhitePatchFailureStopsAndReapsMeasurementProcess() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\nprint('Waiting for instrument',flush=True)\ntime.sleep(30)")
        try fixture.executable("dispwin", "import sys\nprint('Error: invalid display number',flush=True)\nsys.exit(1)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertFalse(fixture.model.whiteSession)
        XCTAssertTrue(fixture.model.error?.contains("white patch closed") == true)
        XCTAssertFalse(fixture.model.log.contains("spotread exited with status"))
    }

    @MainActor
    func testMissingWhitePatchExecutableFailsTheSession() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("Executable not found") == true)
    }

    @MainActor
    func testUnexpectedCleanWhitePatchExitAlsoStopsMeasurement() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        try fixture.executable("dispwin", "print('Patch closed',flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("exit 0") == true)
    }

    @MainActor
    func testManualPatchStartsAndUserStopDoesNotBecomeAFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let marker = fixture.root.appendingPathComponent("patch-started")
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        try fixture.executable("dispwin", "import sys,time,pathlib\nprint('Hit return to start',flush=True)\nsys.stdin.readline()\npathlib.Path(\(String(reflecting: marker.path))).write_text('started')\ntime.sleep(30)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertTrue(fixture.model.running)
        fixture.model.stop()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Stopped")
        XCTAssertNil(fixture.model.error)
    }

    @MainActor
    func testVerificationMismatchFailsEvenWithZeroExitStatus() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("dispwin", "import sys,time\nsys.stdout.write(\"Verify: 'external.icc' is NOT \" );sys.stdout.flush()\ntime.sleep(0.05)\nprint('loaded (discrepancy 12.0%)',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("Verification failed") == true)
        XCTAssertNil(fixture.model.notice)
    }

    @MainActor
    func testVerificationMatchReportsSuccessAndMissingResultFails() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("dispwin", "print(\"Verify: 'external.icc' IS loaded (discrepancy 0.0%)\",flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
        XCTAssertTrue(fixture.model.notice?.contains("Verification passed") == true)
        try fixture.executable("dispwin", "print('No verification result',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("could not be confirmed") == true)
        XCTAssertNil(fixture.model.notice)
    }

    @MainActor
    func testExternalProfileSurvivesAnActionAndARelaunch() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.model.addProfile(fixture.externalProfile)
        try fixture.executable("dispwin", "print('Calibration set',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "load")
        try await waitUntil { !fixture.model.running && !fixture.model.refreshingProfiles }
        XCTAssertEqual(fixture.model.profiles.map(\.url), [fixture.externalProfile])
        let reopened = StudioModel(defaults: fixture.defaults)
        try await waitUntil { !reopened.refreshingProfiles }
        XCTAssertEqual(reopened.profiles.map(\.url), [fixture.externalProfile])
    }

    @MainActor
    func testLibraryReadRunsOffMainThreadAndCancelsInFlightDelivery() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let started = expectation(description: "Reading file")
        let gate = DispatchSemaphore(value: 0)
        let task = f.model.readInBackground({
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
            return 42
        }) { _, _ in XCTFail("A cancelled read must not publish a value or error") }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        gate.signal()
        await task.value
    }

    @MainActor
    func testProfileScanOnlyPublishesLatestFolderAndFiltersFiles() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let next = f.root.appendingPathComponent("new")
        let nested = next.appendingPathComponent("nested")
        let old = f.output.appendingPathComponent("old.icc")
        let profile = nested.appendingPathComponent("new.ICM")
        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("folder.icc"), withIntermediateDirectories: true)
        for url in [old, profile, nested.appendingPathComponent(".hidden.icc"), next.appendingPathComponent("other.json")] {
            try Data("sample".utf8).write(to: url)
        }
        let model = f.model
        model.refreshProfiles()
        XCTAssertTrue(model.refreshingProfiles)
        model.outputPath = next.path
        try await waitUntil { !model.refreshingProfiles }
        XCTAssertEqual(model.profiles.map(\.url), [profile])
        XCTAssertEqual(model.profiles.first?.size, 6)
    }

    @MainActor
    func testComparisonLoadSupersedesOldRequestsAndPreservesResultsOnError() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let sample = NativeMeterReading(x: 98, y: 100, z: 110, spectrum: [], minimumChromaticityLuminance: 0,
                                        observer: NativeObserver.standard.identity)
        let reference = try pairedReferenceFixture()
        let report = try SpectroKitComparison(reference: reference, meter: .init(serial: "HL", edr: "typeA.edr"),
                                             readings: Array(repeating: sample, count: reference.patches.count))
        let json = f.root.appendingPathComponent("comparison.json")
        let bad = f.root.appendingPathComponent("bad.json")
        try JSONEncoder().encode(report).write(to: json)
        try Data("invalid".utf8).write(to: bad)
        let model = f.model
        model.openPairedComparison(bad)
        model.openPairedComparison(json)
        try await waitUntil { !model.loadingComparison }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.pairedResult?.report.csv, report.csv)
        model.openPairedComparison(bad)
        try await waitUntil { !model.loadingComparison }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.pairedResult?.report.csv, report.csv)
        model.clearPairedComparison()
        model.openPairedComparison(json)
        model.page = .profiles
        XCTAssertFalse(model.loadingComparison)
        XCTAssertNil(model.pairedResult)
    }

    @MainActor
    func testRefreshDeduplicatesImportsAndKeepsThemWithMissingOutputFolder() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.model.addProfile(fixture.externalProfile)
        fixture.model.refreshProfiles()
        try await waitUntil { !fixture.model.refreshingProfiles }
        XCTAssertEqual(fixture.model.profiles.count, 1)
        let profile = fixture.output.appendingPathComponent("nested.icc")
        try FileManager.default.createDirectory(at: fixture.output, withIntermediateDirectories: true)
        try Data().write(to: profile)
        try fixture.model.addProfile(profile)
        try fixture.model.addProfile(profile)
        fixture.model.refreshProfiles()
        try await waitUntil { !fixture.model.refreshingProfiles }
        XCTAssertEqual(fixture.model.profiles.count, 2)
        XCTAssertEqual(Set(fixture.model.profiles.map(\.url)).count, 2)
        try FileManager.default.removeItem(at: profile)
        fixture.model.refreshProfiles()
        try await waitUntil { !fixture.model.refreshingProfiles }
        XCTAssertEqual(fixture.model.profiles.map(\.url), [fixture.externalProfile])
    }
}

@MainActor
private final class Fixture {
    let root: URL
    let output: URL
    let externalProfile: URL
    let defaults = InMemoryPreferences()
    let model: StudioModel

    init(i1Pro3Connections: @escaping () -> Set<UInt64>? = { [] },
         readPrintedStripMeterSerial: @escaping () async throws -> UInt32 = { 0 }) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgyllStudioTests-\(UUID())")
        output = root.appendingPathComponent("sessions")
        externalProfile = root.appendingPathComponent("external.icc")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: externalProfile)
        defaults.set(output.path, forKey: "outputPath")
        model = StudioModel(defaults: defaults, i1Pro3Connections: i1Pro3Connections,
                            readPrintedStripMeterSerial: readPrintedStripMeterSerial)
        model.binaryPath = bin.path
        model.measurementMode = .spot // These fixtures exercise the explicit spot workflow.
        model.useNativeCalibration = false
    }

    func executable(_ name: String, _ script: String) throws {
        let url = root.appendingPathComponent("bin").appendingPathComponent(name)
        try ("#!/usr/bin/python3\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func cleanup() {
        model.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

// Removing a UserDefaults domain clears its values but can leave an empty .plist.
// Keeping fixture preferences in memory avoids files even if a test is interrupted.
private final class InMemoryPreferences: StudioPreferences {
    private var values: [String: Any] = [:]

    func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
    func stringArray(forKey defaultName: String) -> [String]? { values[defaultName] as? [String] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values.removeValue(forKey: defaultName) }
}

extension StudioModelTests {
    @MainActor
    func testReportFailsWhenArchiveCannotBeSavedAndRetainsReadingForRetry() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .calibrated
        try fixture.executable("dispcal", "import os\nos.mkdir('readings.json')\nprint(" + String(reflecting: displayReport) + ")")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertNotNil(fixture.model.error)
        XCTAssertEqual(fixture.model.readings.count, 1)
        let archive = try XCTUnwrap(fixture.model.currentDirectory).appendingPathComponent("readings.json")
        try FileManager.default.removeItem(at: archive)
        fixture.model.retryReadingArchives()
        XCTAssertFalse(fixture.model.hasPendingReadingArchives)
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: Data(contentsOf: archive)).map(\.luminance), [123.45])
    }
    @MainActor
    func testSpotReadingRejectsMalformedNumericSuffix() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.showWhitePatch = false
        try fixture.executable("spotread", "print('Result is Yxy: 100 0.31 0.32oops')")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNil(fixture.model.latestReading)
        XCTAssertTrue(fixture.model.readings.isEmpty)
    }
    @MainActor
    func testQuickCalibrationRejectsEmptyOutput() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.available = [.dispcal]
        fixture.model.settings.workflow = .quick
        let calibration = """
        CAL
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB"
        NUMBER_OF_FIELDS 4
        BEGIN_DATA_FORMAT
        RGB_I RGB_R RGB_G RGB_B
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        0 0 0 0
        1 1 1 1
        END_DATA
        """
        for (curves, profile) in [("", ""), (calibration, ""), (calibration, "invalid ICC")] {
            try fixture.executable("dispcal", """
            from pathlib import Path
            Path('monitor.cal').write_text(\(String(reflecting: curves)))
            Path('monitor.icc').write_text(\(String(reflecting: profile)))
            """)
            fixture.model.startCalibration()
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Failed")
            XCTAssertNil(fixture.model.lastProfile)
            if profile.isEmpty {
                XCTAssertTrue(fixture.model.error?.contains(curves.isEmpty ? "monitor.cal" : "monitor.icc") == true)
            }
        }
    }

    @MainActor
    func testMalformedUTF8DoesNotHideInteractivePrompt() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.showWhitePatch = false
        try fixture.executable("spotread", "import os,pathlib,sys\nos.write(1,b'\\xffPress any key')\npathlib.Path('emitted').touch()\nsys.stdin.readline()")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { fixture.model.currentDirectory.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("emitted").path) } == true }
        try await waitUntil { fixture.model.waitingForInput }
        XCTAssertTrue(fixture.model.running)
        XCTAssertTrue(fixture.model.log.contains("�Press any key"))
        fixture.model.send("\n")
        try await waitUntil { !fixture.model.running }
        XCTAssertTrue(fixture.model.log.contains("Press any key"))
    }

    @MainActor
    func testRelaunchRecoversValidReadingsFromMixedHistory() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let old = try XCTUnwrap(WhiteReading(output: "Yxy: 90 0.31 0.32"))
        let valid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old))
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: [valid, ["luminance": "unavailable"]]), forKey: "whiteReadings")
        let restarted = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restarted.readings.map(\.luminance), [90])
        XCTAssertNotNil(fixture.defaults.data(forKey: "whiteReadingsBeforeRecovery"))
        restarted.binaryPath = fixture.model.binaryPath
        restarted.measurementMode = .spot
        restarted.showWhitePatch = false
        try fixture.executable("spotread", "print('Result is Yxy: 100 0.31 0.32')")
        restarted.startWhiteMeasurement()
        try await waitUntil { !restarted.running }
        let stored = try JSONDecoder().decode([WhiteReading].self, from: XCTUnwrap(fixture.defaults.data(forKey: "whiteReadings")))
        XCTAssertEqual(stored.map(\.luminance), [90, 100])
    }
}

extension StudioModelTests {
    @MainActor
    func testConsoleIgnoresInputDuringNativeDisplayOperation() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.performDisplayOperation("Native display operation") {
            try await Task.sleep(for: .milliseconds(80))
        }
        f.model.send(" ")
        XCTAssertFalse(f.model.acceptsTerminalInput)
        XCTAssertNil(f.model.error)
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Complete")
        XCTAssertNil(f.model.error)
    }

    @MainActor
    func testNonphysicalReportDoesNotPublishOrArchiveAReading() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.measurementMode = .calibrated
        try f.executable("dispcal", "print('White level = -12\\nWhite chromaticity coordinates 0.8, 0.7')")
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Failed")
        XCTAssertNil(f.model.latestReading)
        let archive = try XCTUnwrap(f.model.currentDirectory).appendingPathComponent("readings.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }

    @MainActor
    func testCalibrationRejectsRepeatedInputKnots() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.available = [.dispcal]
        f.model.settings.workflow = .calibration
        let cal = """
        CAL
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB"
        NUMBER_OF_FIELDS 4
        BEGIN_DATA_FORMAT
        RGB_I RGB_R RGB_G RGB_B
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        0.5 0 0 0
        0.5 1 1 1
        END_DATA
        """
        try f.executable("dispcal", "from pathlib import Path\nPath('monitor.cal').write_text(" + String(reflecting: cal) + ")")
        f.model.startCalibration()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Failed")
        XCTAssertTrue(f.model.error?.contains("increase strictly") == true)
    }

    @MainActor
    func testSpotSessionReportsAnUnparseableResult() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", "print('Result is Yxy: unavailable')")
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Failed")
        XCTAssertTrue(f.model.readings.isEmpty)
        XCTAssertTrue(f.model.error?.contains("Yxy") == true)
    }

    @MainActor
    func testWhitePointFinishDoesNotEndNativeCalibration() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.useNativeCalibration = true
        f.model.startNativeCalibration()
        XCTAssertTrue(f.model.nativeWorkflowActive)
        f.model.page = .measure
        f.model.finishDirectMeasurement()
        XCTAssertEqual(f.model.directStage, .opening)
        XCTAssertTrue(f.model.running)
        f.model.patchProgress = 0.5
        f.model.stop()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Stopped")
        XCTAssertNil(f.model.patchProgress)
    }

    @MainActor
    func testQuitHidesFullscreenPatchBeforeConfirmationAndInvalidatesPendingRead() async throws {
        var cursorBalance = 0, visible = false, resumed = false
        let presentation = NativePatchPresentation(hideCursor: { cursorBalance += 1 }, restoreCursor: { cursorBalance -= 1 })
        let model = StudioModel(defaults: InMemoryPreferences(), patchPresentation: presentation)
        let delegate = AppDelegate()
        delegate.model = model
        model.running = true
        try presentation.begin { visible = false }
        visible = true
        XCTAssertEqual(cursorBalance, 1)
        let response = delegate.requestTermination(confirmStop: {
            XCTAssertFalse(visible)
            XCTAssertTrue(presentation.interruptedForQuit)
            XCTAssertEqual(cursorBalance, 0)
            return false
        }, reportRestoreFailure: { XCTFail($0) }, resume: { resumed = true }, terminate: { XCTFail("Unexpected quit") })
        XCTAssertEqual(response, .terminateCancel)
        XCTAssertThrowsError(try presentation.check())
        XCTAssertThrowsError(try presentation.begin())
        try await waitUntil { resumed }
        XCTAssertThrowsError(try presentation.check())
        XCTAssertFalse(presentation.interruptedForQuit)
        presentation.end()
        try presentation.begin()
        XCTAssertNoThrow(try presentation.check())
        presentation.end()
        XCTAssertEqual(cursorBalance, 0)
        model.running = false
    }

    @MainActor
    func testActiveSessionQuitCoalescesRequestsAndAllowsRetryAfterKeepWorking() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let delegate = AppDelegate()
        delegate.model = f.model
        f.model.performDisplayOperation("Simulated measurement") { try await Task.sleep(for: .seconds(30)) }

        var keptWorking = false
        var didQuit = false
        var prompts = 0
        func requestQuit(confirm: Bool) -> NSApplication.TerminateReply {
            delegate.requestTermination(confirmStop: {
                prompts += 1
                return confirm
            }, reportRestoreFailure: { XCTFail($0) }, resume: { keptWorking = true }, terminate: {
                XCTAssertFalse(f.model.running)
                XCTAssertEqual(f.model.status, "Stopped")
                didQuit = true
            })
        }

        XCTAssertEqual(requestQuit(confirm: false), .terminateCancel)
        XCTAssertEqual(requestQuit(confirm: true), .terminateCancel)
        try await waitUntil { keptWorking }
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(f.model.running)
        XCTAssertFalse(didQuit)

        XCTAssertEqual(requestQuit(confirm: true), .terminateCancel)
        try await waitUntil { didQuit }
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(requestQuit(confirm: false), .terminateNow)
    }

    @MainActor
    func testDeferredQuitRepliesToOriginalRequestAfterCleanupOrCancellation() async throws {
        for confirm in [false, true] {
            let f = try fixture()
            defer { f.cleanup() }
            let delegate = AppDelegate()
            delegate.model = f.model
            var attemptedSecondSession = false
            f.model.performDisplayOperation("Simulated measurement", completion: {
                guard f.model.quitState == .pending else { return }
                attemptedSecondSession = true
                XCTAssertFalse(f.model.canStartNativeMeasurement)
                XCTAssertFalse(f.model.canStartCorrection)
                XCTAssertFalse(f.model.canPreparePrintedStrip)
                f.model.startAmbientMeasurement()
                f.model.performDisplayOperation("Second assignment") { XCTFail("Started during quit") }
                XCTAssertFalse(f.model.running)
            }) { try await Task.sleep(for: .seconds(30)) }
            var replies = [Bool]()
            var resumed = false
            let result = delegate.requestTermination(deferredReply: { replies.append($0) },
                confirmStop: { confirm }, reportRestoreFailure: { XCTFail($0) },
                resume: { resumed = true }, terminate: { XCTFail("Started a second quit request") })
            XCTAssertEqual(result, .terminateLater)
            XCTAssertTrue(replies.isEmpty)
            try await waitUntil { !replies.isEmpty }
            XCTAssertEqual(replies, [confirm])
            XCTAssertEqual(resumed, !confirm)
            XCTAssertEqual(f.model.running, !confirm)
            XCTAssertEqual(attemptedSecondSession, confirm)
            if !confirm {
                f.model.stop()
                try await waitUntil { !f.model.running }
            }
        }
    }

    @MainActor
    func testSystemQuitJoinsLocalConfirmation() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let delegate = AppDelegate()
        delegate.model = f.model
        f.model.performDisplayOperation("Measurement") { try await Task.sleep(for: .seconds(30)) }

        var decision: CheckedContinuation<Bool, Never>?
        let local = delegate.requestTermination(confirmStop: {
            await withCheckedContinuation { decision = $0 }
        }, reportRestoreFailure: { XCTFail($0) }, resume: { XCTFail("Quit cancelled") },
           terminate: { XCTFail("Started a second quit") })
        XCTAssertEqual(local, .terminateCancel)
        try await waitUntil { decision != nil }

        var replies = [Bool]()
        let system = delegate.requestTermination(deferredReply: { replies.append($0) },
            confirmStop: { XCTFail("Showed a second prompt"); return false },
            reportRestoreFailure: { XCTFail($0) }, resume: { XCTFail("Quit cancelled") },
            terminate: { XCTFail("Started a second quit") })
        XCTAssertEqual(system, .terminateLater)
        XCTAssertTrue(replies.isEmpty)
        decision?.resume(returning: true)
        try await waitUntil { !replies.isEmpty }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(f.model.status, "Stopped")
    }

    @MainActor
    func testFailedRollbackIsAcknowledgedBeforeRecoveryResumesAndQuitCanRetry() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let delegate = AppDelegate()
        delegate.model = f.model
        var started = false
        f.model.performDisplayOperation("Profile assignment") {
            started = true
            do { try await Task.sleep(for: .seconds(30)) }
            catch { throw NativeDisplayRestoreError(message: "Reconnect the original display") }
        }
        try await waitUntil { started }
        var events = [String]()
        let reply = delegate.requestTermination(deferredReply: { events.append("reply \($0)") },
            confirmStop: { true }, reportRestoreFailure: { message in
                XCTAssertFalse(f.model.running)
                XCTAssertEqual(f.model.quitState, .pending)
                delegate.recoverDisplay { XCTFail("Recovery ran before acknowledgement") }
                XCTAssertEqual(f.model.error, message)
                events.append(message)
            }, resume: { events.append("resume") }, terminate: { XCTFail("Quit after rollback failure") })
        XCTAssertEqual(reply, .terminateLater)
        try await waitUntil { events.contains("resume") }
        XCTAssertEqual(events, ["reply false", "Reconnect the original display", "resume"])
        XCTAssertNil(f.model.error)
        XCTAssertEqual(f.model.quitState, .idle)

        f.model.performDisplayOperation("Retry") { try await Task.sleep(for: .seconds(30)) }
        XCTAssertTrue(f.model.running)
        XCTAssertEqual(delegate.requestTermination(confirmStop: { true }, reportRestoreFailure: { XCTFail($0) },
            resume: { XCTFail("Previous failure blocked retry") }, terminate: { events.append("quit") }), .terminateCancel)
        try await waitUntil { events.contains("quit") }
        XCTAssertEqual(f.model.status, "Stopped")
    }

    @MainActor
    func testNativeChartProgressCountsOnlySuccessfulReadings() async throws {
        let patches = [SIMD3<Double>(repeating: 0), SIMD3<Double>(repeating: 1)]
        for failLast in [false, true] {
            var fractions: [Double] = []
            do {
                let readings = try await NativeMonitorWorkflow.chart(patches, label: "Fixture") { patch in
                    if failLast && patch == patches[1] { throw CancellationError() }
                    return MonitorPatchReading(rgb: patch, xyz: patch)
                } progress: { _, value in
                    if let value { fractions.append(value) }
                }
                XCTAssertFalse(failLast)
                XCTAssertEqual(readings.count, 2)
            } catch is CancellationError { XCTAssertTrue(failLast) }
            XCTAssertEqual(fractions, failLast ? [0, 0.5, 0.5] : [0, 0.5, 0.5, 1])
        }
    }
}

extension StudioModelTests {
    @MainActor
    func testSpotResultsIgnoreUnsolicitedAndInterleavedReferences() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let m = f.model
        m.showWhitePatch = false
        try f.executable("spotread", """
        print("Reference Yxy: 42 .3 .3")
        print("Result is XYZ: 1 2 3")
        print("Reference Yxy: 59 .3 .3")
        print("Yxy: 90 .31 .33")
        print("Reference Yxy: 53 .3 .3, Result is Yxy: 87 .31 .32")
        print("CCT = 6500K")
        print("CCT = -1K")
        """)
        m.startWhiteMeasurement()
        try await waitUntil { !m.running }
        XCTAssertEqual(m.readings.map(\.luminance), [90, 87])
        XCTAssertEqual(m.latestReading?.cct, 6500)
    }

    @MainActor
    func testMissingSessionLogWarnsDespiteCommandSuccess() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let m = f.model
        try f.executable("spotread", "print('test output')")
        let folder = f.root.appendingPathComponent("readonly")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        m.expertDirectory = folder.path
        m.expertTool = .spotread
        m.expertArguments = ""
        m.runExpert()
        try await waitUntil { !m.running }
        XCTAssertThrowsError(try m.completeSessionLog)
        XCTAssertEqual(m.status, "Complete with warnings")
        XCTAssertTrue(m.error?.contains("Session log incomplete") == true)
    }

    @MainActor
    func testDecliningQuitKeepsPendingArchiveAvailableForRetry() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let m = f.model
        m.showWhitePatch = false
        try f.executable("spotread", "import os\nos.mkdir('readings.json')\nprint('Result is Yxy: 90 .31 .33')")
        m.startWhiteMeasurement()
        try await waitUntil { !m.running }
        XCTAssertTrue(m.hasPendingReadingArchives)
        let delegate = AppDelegate()
        delegate.model = m
        let result = delegate.requestTermination(confirmStop: { false }, reportRestoreFailure: { _ in }, resume: {}, terminate: {})
        XCTAssertEqual(result, .terminateCancel)
        try await waitUntil { m.quitState == .idle }
        XCTAssertTrue(m.hasPendingReadingArchives)
        let archive = try XCTUnwrap(m.currentDirectory).appendingPathComponent("readings.json")
        try FileManager.default.removeItem(at: archive)
        m.retryReadingArchives()
        XCTAssertFalse(m.hasPendingReadingArchives)
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: Data(contentsOf: archive)).count, 1)
    }

    @MainActor
    func testQuitWaitsForTheWhitePatchHelper() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let m = f.model
        m.showWhitePatch = true
        try f.executable("spotread", "import time\ntime.sleep(3)")
        try f.executable("dispwin", """
        import signal, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        print("patch ready", flush=True)
        time.sleep(1.2)
        """)
        m.startWhiteMeasurement()
        try await waitUntil { m.log.contains("patch ready") }
        let failure = await m.stopForQuit(since: nil)
        XCTAssertNil(failure)
        XCTAssertTrue(m.canStartNativeMeasurement)
        XCTAssertFalse(m.hasActiveWork)
    }
}

extension StudioModelTests {
    @MainActor
    func testReviewIgnoreReferenceCCT() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", """
        print("Result is Yxy: 90 .31 .33")
        print("CCT = 6500K")
        print("Reference Yxy: 53 .35 .36, CCT = 5000K")
        """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.latestReading?.luminance, 90)
        XCTAssertEqual(f.model.latestReading?.cct, 6500)
    }

    @MainActor
    func testReviewReferenceBetweenXYZAndYxyOnSameLine() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", """
        print("Result is XYZ: 1 2 3, Reference Yxy: 59 .3 .3")
        print("Yxy: 2 .31 .33")
        """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.latestReading?.luminance, 2)
    }
}

extension StudioModelTests {
    @MainActor
    func testGreyscaleArchiveFailureAndRetryKeepOneRowPerPatch() throws {
        let f = try fixture(); defer { f.cleanup() }
        let m = f.model
        m.currentDirectory = f.output
        let target = f.output.appendingPathComponent("readings.json")
        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        func sample(_ y: Double) -> WhiteReading {
            WhiteReading(native: NativeMeterReading(x: y, y: y, z: y, spectrum: [], minimumChromaticityLuminance: 0.2),
                         instrument: "i1Pro3")
        }
        try m.saveReading(sample(110), greyscalePercent: 100)
        let backup = f.root.appendingPathComponent("prior.json")
        try FileManager.default.moveItem(at: target, to: backup)
        XCTAssertThrowsError(try m.saveReading(sample(60), greyscalePercent: 75))
        XCTAssertTrue(m.hasPendingReadingArchives)
        let rows = m.greyscaleReadings.map(\.reading)
        XCTAssertEqual(rows.map(\.greyscalePercent), [100, 75])
        XCTAssertEqual(rows, m.readings)
        XCTAssertEqual(StudioModel(defaults: f.defaults).readings, rows)
        XCTAssertTrue(WhiteReading.csv(rows).hasSuffix(",75"))
        try FileManager.default.moveItem(at: backup, to: target)
        m.retryReadingArchives()
        m.retryReadingArchives()
        XCTAssertFalse(m.hasPendingReadingArchives)
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: Data(contentsOf: target)), rows)
        XCTAssertEqual(m.greyscaleReadings.map(\.reading), rows)
    }

    @MainActor
    func testSpotKeepsInlineMeasurementAndIgnoresTrailingReferenceFields() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", """
        print("Result is Yxy: 120 .31 .33, Reference CCT = 4000K")
        print("Result is Yxy: 90 .31 .32, CCT = 6450K, Reference Yxy: 99 .3 .3")
        print("Ref. CCT = 5000K")
        print("Result is XYZ: 1 2 3")
        print("Yxy: 2 .31 .33")
        print("  Correlated color temperature = 6502K")
        """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.readings.map(\.luminance), [120, 90, 2])
        XCTAssertEqual(f.model.readings.map(\.cct), [nil, 6450, 6502])
    }
}

extension StudioModelTests {
    @MainActor
    func testGreyscaleKeepsWhiteSummaryAndAllSignedPatchValues() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        let values = [121.5, 63, 26, 6, 1.2, 0.46, 0.2, 0.2.nextDown, 0.08, -0.018]
        let meter = DirectInstrument.spectrometer
        for (level, value) in zip(DirectPatchPlan.levels, values) {
            let sample = NativeMeterReading(x: value, y: value, z: value, spectrum: [],
                                            minimumChromaticityLuminance: 0.2)
            let reading = WhiteReading(native: sample, instrument: meter.rawValue,
                                       meterLuminanceMaximum: meter.displayLuminanceRange?.upperBound)
            try model.saveReading(reading, greyscalePercent: level)
            XCTAssertEqual(model.whitePointReading?.greyscalePercent, 100)
            XCTAssertEqual(model.latestReading?.greyscalePercent, level)
        }
        XCTAssertEqual(model.greyscaleSummary, "10 of 10 levels · 3 below range")
        XCTAssertEqual(model.readings.map(\.luminance), values)
        XCTAssertEqual(model.readings[6].isBelowMeterLuminanceRange, false)
        XCTAssertEqual(model.readings[6].chromaticityReliable, true)
        for item in model.readings.suffix(3) {
            XCTAssertEqual(item.isBelowMeterLuminanceRange, true)
            XCTAssertEqual(item.chromaticityReliable, false)
            XCTAssertNil(item.cct)
        }
        let reopened = StudioModel(defaults: f.defaults)
        XCTAssertEqual(reopened.whitePointReading, model.readings.first)
        XCTAssertEqual(reopened.greyscaleReadings.map(\.reading), model.readings)
        let csv = WhiteReading.csv(reopened.readings).components(separatedBy: "\n")
        XCTAssertEqual(csv.count, 11)
        XCTAssertTrue(csv[0].hasSuffix(",Over range,Below range,Greyscale %"))
        XCTAssertTrue(csv[7].hasSuffix(",No,No,3"))
        XCTAssertTrue(csv[8].hasSuffix(",No,Yes,2"))
        XCTAssertTrue(csv[10].contains(",-0.018,cd/m²,,,,"))
        XCTAssertTrue(csv[10].hasSuffix(",No,Yes,0"))
        reopened.deleteWhiteReadings([model.readings[9].id])
        XCTAssertEqual(reopened.whitePointReading, model.readings.first)
        reopened.deleteWhiteReadings([model.readings[0].id])
        XCTAssertEqual(reopened.whitePointReading, model.readings[8])
    }

    @MainActor
    func testGreyscaleDoesNotReuseWhiteFromAnotherRunOrReplaceAManualReading() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        func sample(_ y: Double) -> WhiteReading {
            WhiteReading(native: NativeMeterReading(x: y, y: y, z: y, spectrum: [], minimumChromaticityLuminance: 0),
                         instrument: DirectInstrument.colorimeter.rawValue)
        }
        try model.saveReading(sample(110), greyscalePercent: 100)
        try model.saveReading(sample(0), greyscalePercent: 0)
        try model.saveReading(sample(95), greyscalePercent: 100)
        try model.saveReading(sample(0.1), greyscalePercent: 1)
        let restored = StudioModel(defaults: f.defaults)
        XCTAssertEqual(restored.greyscaleReadings.count, 2)
        XCTAssertEqual(restored.whitePointReading?.luminance, 95)
        XCTAssertNil(restored.latestReading?.isBelowMeterLuminanceRange)
        XCTAssertEqual(restored.latestReading?.chromaticityReliable, true)
        let manual = sample(60)
        try model.saveReading(manual)
        XCTAssertEqual(model.whitePointReading, manual)
        XCTAssertTrue(model.greyscaleReadings.isEmpty)
    }

    func testGreyscaleFloorUsesPhotometricYAndKeepsLegacyFlagsUnknown() throws {
        let sample = NativeMeterReading(x: 0.3, y: 0.3, z: 0.3, spectrum: [],
                                        minimumChromaticityLuminance: 0.2, standardXYZ: SIMD3(0.1, 0.1, 0.1))
        let reading = WhiteReading(native: sample, instrument: DirectInstrument.spectrometer.rawValue)
        XCTAssertEqual(reading.isBelowMeterLuminanceRange, true)
        XCTAssertEqual(reading.luminance, 0.3)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reading)) as? [String: Any])
        legacy.removeValue(forKey: "isBelowMeterLuminanceRange")
        let decoded = try JSONDecoder().decode(WhiteReading.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.isBelowMeterLuminanceRange)
        XCTAssertNil(decoded.greyscaleSequenceID)
    }
}

extension StudioModelTests {
    private func legacyGreyscale() throws -> [WhiteReading] {
        let start = Date(timeIntervalSinceReferenceDate: 100_000)
        var rows: [WhiteReading] = []
        for (index, level) in DirectPatchPlan.levels.enumerated() {
            let y = level == 0 ? -0.01 : Double(level) / 10
            let sample = NativeMeterReading(x: y, y: y, z: y, spectrum: [], minimumChromaticityLuminance: 0.2)
            var row = WhiteReading(native: sample, instrument: DirectInstrument.spectrometer.rawValue,
                                   meterLuminanceMaximum: 5_000)
            row.date = start.addingTimeInterval(Double(index) * 8)
            row.greyscalePercent = level
            row.method? += " · Greyscale \(level)%"
            rows.append(row)
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(rows)) as? [[String: Any]])
        for i in json.indices { json[i].removeValue(forKey: "isBelowMeterLuminanceRange") }
        return try JSONDecoder().decode([WhiteReading].self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor
    func testLegacyGreyscaleRestoresWholeRunsAndSurvivesDeletingNewerResults() throws {
        let f = try fixture(); defer { f.cleanup() }
        let first = try legacyGreyscale()
        let second = try legacyGreyscale()
        f.defaults.set(try JSONEncoder().encode(first + second), forKey: "whiteReadings")
        let model = StudioModel(defaults: f.defaults)
        XCTAssertEqual(model.whitePointReading?.id, second.first?.id)
        XCTAssertEqual(model.greyscaleReadings.map(\.id), second.map(\.id))
        XCTAssertEqual(model.greyscaleReadings.map(\.reading.method), second.map(\.method))
        XCTAssertEqual(model.greyscaleReadings[7].reading.isBelowMeterLuminanceRange, false)
        XCTAssertEqual(model.greyscaleReadings[8].reading.isBelowMeterLuminanceRange, true)
        XCTAssertTrue(WhiteReading.csv(model.readings).hasSuffix(",No,Yes,0"))
        XCTAssertNil(model.whiteReadoutNotice)
        model.deleteWhiteReadings(Set(second.map(\.id)))
        XCTAssertEqual(model.whitePointReading?.id, first.first?.id)
        XCTAssertEqual(model.greyscaleReadings.map(\.id), first.map(\.id))
        let spot = try XCTUnwrap(WhiteReading(output: "Yxy: 120 0.31 0.33"))
        try model.saveReading(spot)
        XCTAssertTrue(model.greyscaleReadings.isEmpty)
        // Restore the archived spectrometer sequence with a different meter selected.
        // Changing the meter after restoration now clears the current result.
        model.directInstrument = .colorimeter
        XCTAssertEqual(model.whitePointReading?.id, spot.id)
        model.deleteWhiteReadings([spot.id])
        XCTAssertEqual(model.greyscaleReadings.map(\.id), first.map(\.id))
        XCTAssertEqual(model.whitePointReading?.id, first.first?.id)
        model.deleteWhiteReadings([first[0].id])
        XCTAssertEqual(model.whitePointReading?.greyscalePercent, 0)
        XCTAssertTrue(model.whiteReadoutNotice?.contains("0.2 cd/m²") == true)
        let reopened = StudioModel(defaults: f.defaults)
        XCTAssertEqual(reopened.whiteReadoutNotice, model.whiteReadoutNotice)
        XCTAssertEqual(reopened.greyscaleReadings.map(\.id), Array(first.dropFirst()).map(\.id))
        reopened.deleteWhiteReadings([first[8].id, first[9].id])
        XCTAssertNil(reopened.whiteReadoutNotice)
        reopened.directInstrument = .colorimeter
        XCTAssertNil(reopened.whitePointReading)
        XCTAssertTrue(reopened.greyscaleReadings.isEmpty)
        XCTAssertEqual(reopened.lastGreyscaleRows.count, 7)
    }

    func testLegacyGroupingRejectsIncompleteAndMixedHistory() throws {
        let base = try legacyGreyscale()
        var partial = Array(base.dropLast())
        var different = base
        different[3].observer = "1964_10"
        var mixed = base
        mixed[4].greyscaleSequenceID = UUID()
        var separate = base
        separate[9].date.addTimeInterval(3_600)
        partial.append(contentsOf: base.dropFirst())
        for var rows in [partial, different, mixed, separate] {
            GreyscaleReading.restoreHistory(&rows)
            XCTAssertNil(rows[0].greyscaleSequenceID)
        }
        XCTAssertNil(different[3].isBelowMeterLuminanceRange)
        GreyscaleReading.restoreHistory(&different)
        XCTAssertNil(different[3].isBelowMeterLuminanceRange)
        var corrected = base
        for i in corrected.indices {
            let method = i < 8 ? "Slit corrected" : "Baseline below meter range"
            corrected[i].method = "Direct USB · 3.33 nm · \(method) · Greyscale \(DirectPatchPlan.levels[i])%"
        }
        GreyscaleReading.restoreHistory(&corrected)
        XCTAssertTrue(corrected.allSatisfy { $0.greyscaleSequenceID == corrected[0].id })
        let restored = corrected
        GreyscaleReading.restoreHistory(&corrected)
        XCTAssertEqual(corrected, restored)
    }

    func testCCMXColourFloorDoesNotBecomeAColorimeterRangeFlag() throws {
        let matrix = try CorrectionDocument(text: reviewFixtureCorrection(engine: "REFERENCE \"X-Rite i1Pro3 Plus\""))
        let raw = NativeMeterReading(x: 0.1, y: 0.1, z: 0.1, spectrum: [], minimumChromaticityLuminance: 0)
        let corrected = try matrix.correctedReading(raw)
        for meter in [DirectInstrument.colorimeter, .displayPlusHL] {
            let reading = WhiteReading(native: corrected, instrument: meter.rawValue)
            XCTAssertEqual(reading.chromaticityReliable, false)
            XCTAssertNil(reading.isBelowMeterLuminanceRange)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reading)) as? [String: Any])
            json["isBelowMeterLuminanceRange"] = true
            var stored = try JSONDecoder().decode(WhiteReading.self, from: JSONSerialization.data(withJSONObject: json))
            stored.restoreDirectMeterRange()
            XCTAssertNil(stored.isBelowMeterLuminanceRange)
            XCTAssertEqual(stored.chromaticityReliable, false)
        }
    }
}

extension StudioModelTests {
    @MainActor
    func testDirectSwitchBothWaysClearsSummaryAndKeepsEverySavedReading() throws {
        let f = try fixture(); defer { f.cleanup() }
        let m = f.model
        m.measurementMode = .direct
        try FileManager.default.createDirectory(at: f.output, withIntermediateDirectories: true)
        m.currentDirectory = f.output
        func sample(_ value: Double) -> WhiteReading {
            let raw = NativeMeterReading(x: value, y: value, z: value, spectrum: [], minimumChromaticityLuminance: 0.2)
            var record = WhiteReading(native: raw, instrument: m.directInstrument.rawValue, meterLuminanceMaximum: 5000)
            record.method = m.directPatchSettings.method
            return record
        }
        let white = sample(121)
        try m.saveReading(white)
        m.automaticGreyscale = true
        XCTAssertNil(m.whitePointReading)
        XCTAssertEqual(m.directPatchSettings.plan, .greyscale)
        let samples = DirectPatchPlan.levels.map { sample(Double($0)) }
        for (level, row) in zip(DirectPatchPlan.levels, samples) {
            try m.saveReading(row, greyscalePercent: level)
        }
        XCTAssertEqual(m.whitePointReading?.id, samples[0].id)
        XCTAssertEqual(m.greyscaleReadings.count, 10)
        m.automaticGreyscale = false
        XCTAssertNil(m.whitePointReading)
        XCTAssertNil(m.whiteReadoutNotice)
        XCTAssertTrue(m.greyscaleReadings.isEmpty)
        XCTAssertEqual(m.directPatchSettings.plan, .single(level: 100, colour: .neutral))
        let next = sample(119)
        try m.saveReading(next)
        XCTAssertEqual(m.whitePointReading, next)
        XCTAssertEqual(m.readings.count, 12)
        XCTAssertEqual(m.greyscaleExportRows.map(\.id), samples.map(\.id))
        let data = try Data(contentsOf: f.output.appendingPathComponent("readings.json"))
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: data), m.readings)
        XCTAssertEqual(StudioModel(defaults: f.defaults).readings, m.readings)
    }

    @MainActor
    func testDirectSettingsInvalidateOnlyAffectedMeasurements() throws {
        let f = try fixture(); defer { f.cleanup() }
        let m = f.model
        m.measurementMode = .direct
        let sample = try legacyGreyscale()[0]
        func change(_ edit: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
            try m.saveReading(sample, greyscalePercent: 100)
            let history = m.readings
            try edit()
            XCTAssertNil(m.whitePointReading, file: file, line: line)
            XCTAssertTrue(m.greyscaleReadings.isEmpty, file: file, line: line)
            XCTAssertEqual(m.readings, history, file: file, line: line)
        }
        try change { m.nativeDisplayExposure = .extendedDark }
        try change { m.directSpectralGrid = .fine }
        try change { m.bypassDirectCalibration = true }
        try change { m.directPatchLevel = 35 }
        let recorded = m.directPatchSettings
        XCTAssertEqual(recorded.method, "Direct USB · Neutral 35% · 3.33 nm · Extended dark patches · Curves bypassed")
        try change { m.automaticGreyscale = true }
        try change { m.automaticGreyscale = false }
        XCTAssertEqual(m.directPatchSettings, recorded)
        try change { m.settings.observer = "1964_10" }
        try change { m.directDisplayID = 4 }
        try change { m.directInstrument = .colorimeter }
        try change { m.settings.correction = "/fixture.ccmx" }
        XCTAssertNil(m.directPatchSettings.grid)
        XCTAssertNil(m.directPatchSettings.exposure)
        try m.saveReading(sample)
        m.nativeDisplayExposure = .standard
        m.directSpectralGrid = .standard
        m.bypassDirectCalibration = true
        m.bypassProfileCalibration.toggle()
        m.bypassCorrectionCalibration.toggle()
        m.showI1ProfilerComparison.toggle()
        m.settings.luminance = "90"
        XCTAssertEqual(m.whitePointReading?.id, sample.id)
        try change { m.measurementMode = .spot }
        try change { m.settings.highResolution.toggle() }
        try change { m.whiteExtra = "-Y a" }
    }

    @MainActor
    func testSlitPatchSwitchRetainsManualColourAndForcesFineGrid() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        let url = f.root.appendingPathComponent("slit.json")
        let json = """
        {"version":1,"meterSerial":42,"offsetStepNanometers":3.3333333333333335,"lines":[
            {"wavelengthNanometers":380,"response":[0.1,0.8,0.1]},
            {"wavelengthNanometers":730,"response":[0.1,0.8,0.1]}]}
        """
        try Data(json.utf8).write(to: url)
        let sample = try legacyGreyscale()[0]
        try model.saveReading(sample)
        try model.loadSlitFunction(url, mode: .emissive)
        XCTAssertNil(model.whitePointReading)
        XCTAssertEqual(model.directPatchSettings.grid, .fine)
        try model.saveReading(sample)
        model.slitComparisonPatch = .cyan
        XCTAssertNil(model.whitePointReading)
        model.directPatchLevel = 55
        model.automaticGreyscale = true
        XCTAssertEqual(model.directPatchSettings.plan.steps.first?.rgb, SIMD3(repeating: 1))
        model.automaticGreyscale = false
        XCTAssertEqual(model.directPatchSettings.plan.steps.first?.rgb, SIMD3(0, 0.55, 0.55))
        try model.saveReading(sample)
        model.clearSlitFunction()
        XCTAssertNil(model.whitePointReading)
        XCTAssertEqual(model.directPatchSettings.plan, .single(level: 55, colour: .neutral))
        XCTAssertEqual(model.directPatchSettings.grid, .standard)
    }
}

extension StudioModelTests {
    @MainActor
    private func saveGreyscale(_ model: StudioModel, levels: [Int] = DirectPatchPlan.levels) throws {
        for level in levels {
            let value = Double(level)
            let sample = NativeMeterReading(x: value, y: value, z: value, spectrum: [], minimumChromaticityLuminance: 0.2)
            let row = WhiteReading(native: sample, instrument: model.directInstrument.rawValue, meterLuminanceMaximum: 5000)
            try model.saveReading(row, greyscalePercent: level)
        }
    }

    @MainActor
    func testCalibrationSettingsClearDirectResultsAcrossLegacyWhitePointModes() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.page = .calibration
        model.nativeWorkflowKind = .greyscale
        for mode in [DisplayMeasurementMode.spot, .calibrated, .native] {
            model.measurementMode = mode
            try saveGreyscale(model)
            let first = model.greyscaleReadings.map(\.id)
            model.nativeDisplayExposure = model.nativeDisplayExposure == .standard ? .extendedDark : .standard
            XCTAssertTrue(model.greyscaleReadings.isEmpty)
            XCTAssertNil(model.whitePointReading)
            XCTAssertEqual(model.greyscaleExportRows.map(\.id), first)

            try saveGreyscale(model)
            model.directSpectralGrid = model.directSpectralGrid == .standard ? .fine : .standard
            XCTAssertTrue(model.greyscaleReadings.isEmpty)
            XCTAssertNil(model.whitePointReading)
            XCTAssertEqual(model.measurementMode, mode)
        }
        XCTAssertEqual(model.readings.count, 60)
        model.measurementMode = .spot
        var spot = try XCTUnwrap(WhiteReading(output: "Yxy: 120 .31 .33"))
        spot.method = DisplayMeasurementMode.spot.rawValue
        try model.saveReading(spot)
        model.directDisplayID = 7
        XCTAssertEqual(model.whitePointReading?.id, spot.id)
    }

    @MainActor
    func testMeterAndDisplayChangesDuringOtherWorkOnlyClearTheDirectResult() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        model.automaticGreyscale = true
        for changeMeter in [false, true] {
            try saveGreyscale(model)
            let history = model.readings
            model.currentTitle = "Fit monitor correction"
            model.running = true
            XCTAssertNil(model.directStage)
            if changeMeter { model.directInstrument = .colorimeter }
            else { model.directDisplayID = 7 }
            XCTAssertNil(model.whitePointReading)
            XCTAssertTrue(model.greyscaleReadings.isEmpty)
            XCTAssertEqual(model.currentTitle, "Fit monitor correction")
            XCTAssertTrue(model.running)
            model.running = false
            XCTAssertNil(model.whitePointReading)
            XCTAssertEqual(model.readings, history)
        }
    }

    @MainActor
    func testHistoryExportUsesRetainedSequenceAcrossPresentationResetAndRelaunch() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        try saveGreyscale(model)
        let full = try XCTUnwrap(model.greyscaleExport)
        XCTAssertTrue(full.isComplete)
        XCTAssertEqual(full.filename, "greyscale.csv")
        model.automaticGreyscale.toggle()
        model.deleteWhiteReadings([full.rows[2].id])
        XCTAssertNil(model.latestReading)
        XCTAssertTrue(model.greyscaleReadings.isEmpty)
        let partial = try XCTUnwrap(model.greyscaleExport)
        XCTAssertFalse(partial.isComplete)
        XCTAssertEqual(partial.filename, "greyscale-partial.csv")
        XCTAssertEqual(partial.rows, model.readings)
        let reopened = StudioModel(defaults: f.defaults)
        XCTAssertEqual(reopened.greyscaleReadings.map(\.reading), partial.rows)
        XCTAssertEqual(reopened.greyscaleExport?.rows, partial.rows)
        XCTAssertEqual(reopened.greyscaleExport?.filename, partial.filename)
        XCTAssertEqual(reopened.whitePointReading, partial.rows.first)
    }

    @MainActor
    func testGreyscaleHistoryRolloverOnlyOffersPartialRowsAfterFirstLevelExpires() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        model.automaticGreyscale = true
        try saveGreyscale(model)
        let sequence = model.readings
        model.automaticGreyscale = false
        for index in 1...100 {
            let spot = try XCTUnwrap(WhiteReading(output: "Yxy: 120 .31 .33"))
            try model.saveReading(spot)
            if index == 90 { XCTAssertEqual(model.greyscaleExportRows, sequence) }
            if index > 90 {
                XCTAssertTrue(model.greyscaleExportRows.isEmpty)
                XCTAssertEqual(model.lastGreyscaleRows, Array(sequence.suffix(100 - index)))
            }
            if index == 99 {
                let reopened = StudioModel(defaults: f.defaults)
                XCTAssertTrue(reopened.greyscaleExportRows.isEmpty)
                XCTAssertEqual(reopened.lastGreyscaleRows.map(\.greyscalePercent), [0])
            }
        }
        XCTAssertEqual(model.readings.count, 100)
    }

    @MainActor
    func testPartialGreyscaleNeverBorrowsFromAnOlderSequence() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .direct
        try saveGreyscale(model)
        let first = model.greyscaleExportRows
        try saveGreyscale(model)
        let latest = model.greyscaleExportRows
        XCTAssertEqual(latest.count, 10)
        model.deleteWhiteReadings([latest[3].id])
        let remaining = latest.filter { $0.id != latest[3].id }
        XCTAssertTrue(model.greyscaleExportRows.isEmpty)
        XCTAssertEqual(model.lastGreyscaleRows, remaining)
        model.automaticGreyscale.toggle()
        XCTAssertTrue(model.greyscaleExportRows.isEmpty)
        XCTAssertEqual(model.lastGreyscaleRows, remaining)
        model.deleteWhiteReadings(Set(remaining.map(\.id)))
        XCTAssertEqual(model.greyscaleExportRows, first)
        try saveGreyscale(model, levels: [100, 75])
        XCTAssertTrue(model.greyscaleExportRows.isEmpty)
        XCTAssertEqual(model.lastGreyscaleRows.map(\.greyscalePercent), [100, 75])
        try saveGreyscale(model, levels: [100, 75, 50, 25, 10, 5, 3, 2, 2, 0])
        XCTAssertEqual(model.lastGreyscaleRows.count, 10)
        XCTAssertTrue(model.greyscaleExportRows.isEmpty)
    }
}

extension StudioModelTests {
    @MainActor
    func testSpotRejectsTwoResultsOnOneMalformedLine() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", "print('Result is Yxy: 85 .31 .32 Result is Yxy: 110 .32 .33')")
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Failed")
        XCTAssertTrue(f.model.readings.isEmpty, "Saved Y = \(f.model.readings.map(\.luminance))")
    }

    @MainActor
    func testCreationRejectsUnusableGeneratedLayout() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.available = [.targen, .printtarg]
        try f.executable("targen", "from pathlib import Path\nPath('strip.ti1').write_text('target')")
        try f.executable("printtarg", "from pathlib import Path\nPath('strip.ti2').write_text('CTI2')\nPath('strip.tif').write_text('image')")
        f.model.createPrintedStripChart(letter: true)
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Failed", f.model.notice ?? "")
        XCTAssertNil(f.model.printedStripLayout)
    }

    @MainActor
    func testOversizedReportFailsWithoutSavingAPartialReading() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.measurementMode = .calibrated
        try f.executable("dispcal", "print('A'*1048577)\nprint(\(String(reflecting: displayReport)))")
        f.model.startWhiteMeasurement()
        try await waitUntil({ !f.model.running }, timeout: 20)
        XCTAssertEqual(f.model.status, "Failed")
        XCTAssertTrue(f.model.readings.isEmpty)
        XCTAssertTrue(f.model.error?.contains("1 MiB") == true)
    }

    @MainActor
    func testNormalReportPublishesWhiteLuminance() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.measurementMode = .calibrated
        try f.executable("dispcal", "print(\(String(reflecting: displayReport)))")
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.status, "Complete")
        XCTAssertEqual(f.model.latestReading?.luminance, 123.45)
    }

    @MainActor
    func testColorSyncPollIncludesFinalWaitAndTimesOut() async {
        for threshold in [0, 11, 12, 13] {
            var waits = 0, checks = 0
            let ready = await NativeColorSyncCalibration.pollUntilReady(wait: { waits += 1 }, ready: {
                checks += 1
                return waits == threshold
            })
            XCTAssertEqual(ready, threshold <= 12)
            XCTAssertEqual(waits, min(12, threshold))
            XCTAssertEqual(checks, waits + 1)
        }
    }

    @MainActor
    func testDiscoveryOverflowResetsForTheNextProbe() async throws {
        let f = try fixture(); defer { f.cleanup() }
        try f.executable("dispcal", "print('x'*1048577)")
        f.model.refresh()
        try await waitUntil({ !f.model.detecting }, timeout: 10)
        XCTAssertTrue(f.model.error?.contains("1 MiB") == true)
        XCTAssertTrue(f.model.probeLog.isEmpty)
        try f.executable("dispcal", "print('Version 3.5.0')")
        f.model.refresh()
        try await waitUntil { !f.model.detecting }
        XCTAssertEqual(f.model.discovery.version, "3.5.0")
    }

    func testSpectraCommitAndRetry() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var archive = SpectraArchive()
        try archive.append([1.0, 2.0], to: file)
        XCTAssertThrowsError(try archive.append([Double.nan], to: file))
        let first = try Data(contentsOf: file)
        XCTAssertEqual(try JSONDecoder().decode([[Double]].self, from: first), [[1, 2]])
        try Data("[]".utf8).write(to: file)
        XCTAssertThrowsError(try archive.append([3.0], to: file))
        try first.write(to: file)
        try archive.append([3.0], to: file)
        XCTAssertEqual(try JSONDecoder().decode([[Double]].self, from: Data(contentsOf: file)), [[1, 2], [3]])
    }

    func testSpectraAppendEncodesEachSampleOnlyOnce() throws {
        final class Sample: Encodable {
            let index: Int
            var encodeCount = 0
            init(_ index: Int) { self.index = index }
            func encode(to encoder: Encoder) throws {
                encodeCount += 1
                var value = encoder.singleValueContainer()
                try value.encode(index)
            }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let samples = (0..<12).map(Sample.init)
        var archive = SpectraArchive()
        for sample in samples { try archive.append(sample, to: file) }
        XCTAssertTrue(samples.allSatisfy { $0.encodeCount == 1 })
        XCTAssertEqual(try JSONDecoder().decode([Int].self, from: Data(contentsOf: file)), Array(samples.indices))
    }
}

extension StudioModelTests {

    @MainActor func testWhiteAuditSplitReference() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable(
            "spotread",
            """
            import os
            os.write(1,b'Result is Yxy: 120 .3127 .3290\\r\\nCCT = 6504K\\r\\n')
            os.write(1,b'Reference Yxy: 90 .3457 .3585\\r\\nCCT = 5003K\\r\\n')
            """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        let reading = try XCTUnwrap(f.model.latestReading)
        XCTAssertEqual(reading.cct, 6504)
    }

    @MainActor func testWhiteAuditMixedReport() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.measurementMode = .calibrated
        try f.executable(
            "dispcal",
            """
            print("Calibrated response:")
            print("White level = 90 cd/m^2")
            print("Calibrated response:")
            print("White level = 120 cd/m^2")
            print("White chromaticity coordinates 0.3127, 0.3290")
            print("White Correlated Color Temperature = 6504K")
            """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertNil(f.model.latestReading)
        XCTAssertEqual(f.model.status, "Failed")
    }

    @MainActor func testWhiteAuditEarlyPatch() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.whiteExtra = "-O"
        f.model.showWhitePatch = true
        try f.executable(
            "dispwin",
            """
            import time
            input()
            print("Patch no 1 col", end="", flush=True)
            time.sleep(0.05)
            print("or 1.000000 1.000000 1.000000", flush=True)
            time.sleep(0.10)
            open("ready","w").close()
            time.sleep(3)
            """)
        try f.executable(
            "spotread",
            """
            import os
            print('Result is Yxy: 120 .3127 .3290' if os.path.exists('ready') else 'Result is Yxy: 40 .32 .31',flush=True)
            """)
        f.model.startWhiteMeasurement()
        XCTAssertFalse(f.model.acceptsTerminalInput)
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.latestReading?.luminance, 120)
        XCTAssertNil(f.model.error)
        f.model.showWhitePatch = false
        XCTAssertTrue(f.model.measurementCommand?.arguments.contains("-O") == true)
    }

    @MainActor func testWhiteAuditCancelledPatchDoesNotLaunchMeter() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        try f.executable("dispwin", "import time\nprint('Patch no 1 color 1 1 1', flush=True)\ntime.sleep(5)")
        try f.executable("spotread", "open('unexpected','w').close()")
        f.model.startWhiteMeasurement()
        try await waitUntil { f.model.log.contains("Patch no 1 color") }
        let directory = try XCTUnwrap(f.model.currentDirectory)
        f.model.stop()
        try await waitUntil { !f.model.hasActiveWork }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("unexpected").path))
        XCTAssertEqual(f.model.status, "Stopped")
    }

    func testWhiteAuditDisjointReportsAndReference() throws {
        let first = "Uncalibrated response:\nWhite level = 90\n"
        let second = "Calibrated response:\nWhite chromaticity coordinates 0.3127, 0.3290"
        XCTAssertNil(WhiteReading(reportOutput: first + second, method: "test"))
        XCTAssertNil(
            OutputParser.latestWhite(in: "Result is Yxy: 120 .3127 .3290\nReference Yxy: 90 .35 .36\nCCT = 5003")?.cct)
    }

    @MainActor func testWhiteAuditHistory() throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.measurementMode = .direct
        var row = try XCTUnwrap(WhiteReading(output: "Yxy: 120 .3127 .3290"))
        row.method = "Direct USB · 10 nm"
        try f.model.saveReading(row, greyscalePercent: 100)
        var black = try XCTUnwrap(WhiteReading(output: "Yxy: 0.01 .2 .25"))
        black.method = row.method
        try f.model.saveReading(black, greyscalePercent: 0)
        XCTAssertEqual(f.model.whitePointReading?.id, row.id)
        f.model.deleteWhiteReadings([row.id])
        f.model.measurementMode = .calibrated
        var spot = try XCTUnwrap(WhiteReading(output: "Yxy: 100 .3127 .3290"))
        spot.method = "Current calibration · -r"
        try f.model.saveReading(spot)
        f.model.deleteWhiteReadings([spot.id])
        XCTAssertEqual(f.model.whitePointReading?.greyscalePercent, 0)
        XCTAssertTrue(f.model.presentingPatchResult)
    }
}

final class WhiteAudit: XCTestCase {
    let unit = MonitorWhitePoint.d65.unitXYZ(measured: .zero)
    func meter(_ v: SIMD3<Double>) -> NativeMeterReading {
        NativeMeterReading(x: v.x, y: v.y, z: v.z, spectrum: [], minimumChromaticityLuminance: 0.2)
    }

    func testIdenticalDetector() throws {
        let nm = (0..<128).map { 350.0 + Double($0) * 3.25 }
        func reconstruct(_ a: [Double]) -> (standard: [Double], fine: [Double]) {
            I1Pro3Factory.reconstructSpectra(
                detector: a, wavelengths: nm,
                gains: Array(repeating: 1, count: 36), strayLight: Array(repeating: 0, count: 36 * 36),
                includeFine: true)
        }
        func peak(_ center: Double, _ sd: Double) -> [Double] { nm.map { exp(-0.5 * pow(($0 - center) / sd, 2)) } }
        let primary = [peak(630, 10), peak(535, 16), peak(453, 9)]
        let basis = try primary.map { try CIE1931.reading(spectrum: reconstruct($0).standard).xyz }
        let weights = simd_double3x3(columns: (basis[0], basis[1], basis[2])).inverse * (unit * 120)
        let data = nm.indices.map { i in dot(weights, SIMD3(primary[0][i], primary[1][i], primary[2][i])) }
        let spectra = reconstruct(data)
        let standard = try CIE1931.reading(spectrum: spectra.standard)
        let fine = try CIE1931.reading(spectrum: spectra.fine, grid: .fine)
        let model = try NativeCorrelationReferenceColorimetry.i1ProfilerModel.referenceReading(standard)
        XCTAssertEqual(try XCTUnwrap(monitorChromaticityError(standard.xyz, unit)), 0, accuracy: 1e-10)
        XCTAssertGreaterThan(try XCTUnwrap(monitorChromaticityError(fine.xyz, standard.xyz)), 0.001)
        XCTAssertGreaterThan(try XCTUnwrap(monitorChromaticityError(model.xyz, standard.xyz)), 0.0005)
        for id in ["2015_2", "2015_10"] {
            let other = try NativeObserver.resolve(id).reweight(standard)
            XCTAssertNotEqual(other.xyz, standard.xyz)
            XCTAssertEqual(other.standardXYZ, standard.xyz)
        }
        let json: [String: Any] = [
            "version": 1, "meterSerial": 42, "offsetStepNanometers": 10.0 / 3,
            "lines": [
                ["wavelengthNanometers": 380, "response": [0.1, 0.45, 0.45]],
                ["wavelengthNanometers": 730, "response": [0.2, 0.6, 0.2]],
            ],
        ]
        let slit = try SlitFunction(data: JSONSerialization.data(withJSONObject: json))
        let pair = try SlitFunctionComparison(spectrum: spectra.fine, slit: slit)
        XCTAssertEqual(pair.baseline.xyz, fine.xyz)
        XCTAssertEqual(pair.corrected.xyz, try slit.emissiveReading(spectrum: spectra.fine).xyz)
        XCTAssertNotEqual(pair.corrected.xyz, pair.baseline.xyz)
        let row = WhiteReading(native: standard, instrument: DirectInstrument.spectrometer.rawValue)
        for _ in 0..<30 {
            let repeatData = reconstruct(data)
            XCTAssertEqual(repeatData.standard, spectra.standard)
            XCTAssertEqual(repeatData.fine, spectra.fine)
            let test = WhiteReading(
                native: try CIE1931.reading(spectrum: repeatData.standard),
                instrument: DirectInstrument.spectrometer.rawValue)
            let restored = try JSONDecoder().decode(WhiteReading.self, from: JSONEncoder().encode(test))
            XCTAssertEqual([row.x, row.y, row.luminance], [restored.x, restored.y, restored.luminance])
            XCTAssertEqual(try XCTUnwrap(row.cct), try XCTUnwrap(restored.cct))
        }
        let above = WhiteReading(
            native: meter(unit * 5001), instrument: DirectInstrument.spectrometer.rawValue, meterLuminanceMaximum: 5000)
        XCTAssertNil(above.cct)
        XCTAssertFalse(above.chromaticityReliable ?? true)
    }

    @MainActor func testCancellingWhiteErrors() async throws {
        let w = unit * 120
        let delta = SIMD3(3.0, 0, -3)
        let off = [w + delta, w - delta, w]
        XCTAssertGreaterThan(try XCTUnwrap(monitorChromaticityError(off[0], w)), 0.005)
        let chart = NativeCorrelationChart.patches.map { _ in meter(w) }
        XCTAssertThrowsError(try NativeCorrelationChart.compareWhite(chart: chart, spot: off.map(meter)))
        let unstableY = [w * 0.9, w * 1.1, w]
        XCTAssertThrowsError(try NativeCorrelationChart.compareWhite(chart: chart, spot: unstableY.map(meter)))
        let good = [w * 0.999, w * 1.001, w]
        XCTAssertTrue(try NativeCorrelationChart.compareWhite(chart: chart, spot: good.map(meter)).agrees)
        var unstableChart = chart
        unstableChart[0] = meter(off[0])
        unstableChart[1] = meter(off[1])
        XCTAssertThrowsError(try NativeCorrelationChart.compareWhite(chart: unstableChart, spot: good.map(meter)))
        let baseline = [MonitorPatchReading(rgb: SIMD3(repeating: 1), xyz: w)]
        let trial = MonitorShadowCalibration.Report(
            outcome: .alreadyNeutral, baseline: baseline, candidate: [], baselineError: 0, candidateError: nil,
            whiteShift: nil, failedNeighbor: nil)
        var index = 0
        let final = try await MonitorShadowCalibration.verifyInstalledD65(
            trial, targetY: 1, minimumY: 0.2, expectedWhiteY: 120
        ) { rgb in
            if rgb.x < 1 { return self.unit }
            defer { index += 1 }
            return off[index]
        }
        XCTAssertFalse(final.passed)
        let basis = simd_double3x3(
            columns: (SIMD3(0.4124, 0.2126, 0.0193), SIMD3(0.3576, 0.7152, 0.1192), SIMD3(0.1805, 0.0722, 0.9505)))
        var i = 0
        let samples = MonitorCharacterization.chart.map { rgb -> MonitorPatchReading in
            if rgb == SIMD3(repeating: 1) {
                defer { i += 1 }
                return MonitorPatchReading(rgb: rgb, xyz: off[i])
            }
            return MonitorPatchReading(rgb: rgb, xyz: 120 * (basis * rgb))
        }
        XCTAssertThrowsError(try MonitorCharacterization(readings: samples))
        let stable = samples.map { $0.rgb == SIMD3(repeating: 1) ? MonitorPatchReading(rgb: $0.rgb, xyz: w) : $0 }
        XCTAssertEqual(try MonitorCharacterization(readings: stable).white, w)
    }

    func testHistoricalWhite() throws {
        let chart = SIMD3(114.16141214992959, 122.03509859040824, 129.32185086595486)
        let spots = [
            SIMD3(115.08727243149086, 121.56720599104338, 132.4541891217127),
            SIMD3(115.08566348795861, 121.56922645051955, 132.46844158197618),
            SIMD3(115.06544485804551, 121.54982199619981, 132.4495468931047),
        ]
        let mean = spots.reduce(.zero, +) / 3

        XCTAssertEqual(try XCTUnwrap(monitorChromaticityError(chart, mean)), 0.0027949402, accuracy: 1e-9)
    }

    @MainActor func testProfileChecks() throws {
        let setup = DirectDisplaySetup(display: "same", preset: "same", profileHash: "a")
        XCTAssertThrowsError(try setup.validate(.init(display: "same", preset: "same", profileHash: "b")))
        let ccmx = NativeCorrectionSetup(display: "same", preset: "same")
        XCTAssertNoThrow(try ccmx.validate(current: .init(display: "same", preset: "same")))
        XCTAssertEqual(
            DirectPatchPlan.greyscale.steps.first?.rgb,
            DirectPatchPlan.single(level: 100, colour: .neutral).steps.first?.rgb)
        let gamma = try MonitorGammaTable.identity(count: 256)
        var channels = gamma.channels
        channels[2][255] -= 0.002
        let changed = try MonitorGammaTable(channels: channels)
        XCTAssertFalse(gamma.matches(changed, tolerance: DirectCurveBypass.tolerance))
        XCTAssertTrue(gamma.matches(try MonitorGammaTable.identity(count: 512), tolerance: DirectCurveBypass.tolerance))
    }
}

extension StudioModelTests {
    @MainActor
    func testReferenceConnectionKeepsOriginalIdentityAcrossFailedRetries() async throws {
        let meter = ReferenceConnection()
        var closes = 0
        func attempt(_ serial: UInt32?) async throws {
            try await meter.connect(open: {
                guard let serial else { throw NSError(domain: "USB", code: 2) }
                return serial
            }, validate: { _ in }, close: { closes += 1 })
        }
        try await attempt(42)
        for serial: UInt32? in [nil, 0, 41] {
            do { try await attempt(serial); XCTFail("Expected reconnect error") }
            catch TileCalibrationError.connection { }
            XCTAssertEqual(meter.serial, 42)
        }
        do {
            try await meter.connect(open: { throw CancellationError() }, validate: { _ in }, close: { closes += 1 })
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        try await attempt(42)
        XCTAssertEqual(closes, 4)
        XCTAssertEqual(meter.serial, 42)
    }

    @MainActor
    func testRecoveryGuidanceMatchesFailure() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let cases: [(TileCalibrationError, String)] = [(.storage("write failed"), "folder"),
            (.configuration("invalid factory"), "settings"), (.connection("USB"), "Reconnect"),
            (.reference("bad reference"), "Reseat")]
        for (failure, hint) in cases {
            f.model.retryTileCalibration(failure, correlation: .verificationTile)
            XCTAssertEqual(f.model.nativeCorrelationStage, .verificationTile)
            XCTAssertEqual(f.model.error, failure.localizedDescription)
            XCTAssertTrue(f.model.currentTitle.contains(hint))
        }
    }

    @MainActor
    func testRejectedTileReturnsToRequestedStage() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let failure = ArgumentError.invalid("Reference shape mismatch")
        f.model.retryTileCalibration(failure)
        XCTAssertEqual(f.model.directStage, .tile)
        XCTAssertEqual(f.model.error, failure.localizedDescription)
        XCTAssertTrue(f.model.log.contains("Calibration rejected"))
        for stage in [NativeCorrelationStage.tile, .verificationTile] {
            f.model.retryTileCalibration(failure, correlation: stage)
            XCTAssertEqual(f.model.nativeCorrelationStage, stage)
        }
        XCTAssertTrue(f.model.readings.isEmpty)
    }

    @MainActor

    func testWhiteAuditMatchesOnlyComparableWhiteHistory() throws {
        let f = try fixture()
        defer { f.cleanup() }
        f.model.measurementMode = .direct
        func save(
            _ y: Double, grid: NativeSpectralGrid = .standard, gamma: String? = "gamma",
            correction: String? = nil, shift: Double = -0.04, calibration: UUID
        ) throws {
            let sample = NativeMeterReading(
                x: y * 0.95, y: y, z: y * 1.09, spectrum: [], spectralGrid: grid,
                minimumChromaticityLuminance: 0.2
            ).recorded(
                with: .spectrometer(
                    calibrationID: calibration, shift: shift, tileTemperature: 24, boardTemperature: 25,
                    previewPeak: 2456, ticks: 200, seconds: 0.06, frames: 17, retries: 0, shield: 108))
            let copy = try JSONDecoder().decode(NativeMeterReading.self, from: JSONEncoder().encode(sample))
            var row = WhiteReading(native: copy, instrument: DirectInstrument.spectrometer.rawValue)
            row.directWhite = DirectWhiteConditions(
                display: "id", preset: "preset", profile: "icc", gamma: gamma,
                bypass: false, serial: "42", grid: grid, exposure: .standard, slit: nil, correction: correction,
                sample: copy)
            XCTAssertEqual(row.directWhite?.tileCalibration, calibration)
            try f.model.saveReading(row)
        }
        let tile = UUID()
        try save(120, calibration: tile)
        XCTAssertNil(f.model.whiteRepeatNotice)
        try save(120, calibration: tile)
        XCTAssertTrue(f.model.whiteRepeatNotice?.contains("Δu′v′") == true)
        XCTAssertFalse(f.model.whiteRepeatNotice?.contains("outside") == true)
        try save(126, shift: 0.36, calibration: UUID())
        XCTAssertTrue(f.model.whiteRepeatNotice?.contains("detector samples") == true)
        XCTAssertEqual(f.model.readings.last?.directWhite?.wavelengthShift, 0.36)
        XCTAssertTrue(f.model.whiteRepeatNotice?.contains("outside") == true)
        XCTAssertTrue(f.model.whiteRepeatNotice?.contains("new tile") == true)
        try save(120, grid: .fine, gamma: "other", correction: "ccmx", calibration: tile)
        for field in ["spectral grid", "display curves", "CCMX"] {
            XCTAssertTrue(f.model.whiteRepeatNotice?.contains(field) == true)
        }
        XCTAssertFalse(f.model.whiteRepeatNotice?.contains("Δu′v′") == true)
        try save(120, gamma: nil, calibration: tile)
        try save(120, gamma: nil, calibration: tile)
        XCTAssertTrue(f.model.whiteRepeatNotice?.contains("unavailable") == true)
        let reloaded = StudioModel(defaults: f.defaults)
        XCTAssertEqual(reloaded.whiteRepeatNotice, f.model.whiteRepeatNotice)
        XCTAssertEqual(reloaded.readings, f.model.readings)
    }
}

extension StudioModelTests {
    @MainActor
    func testSharedChartSettingsAndTileLifetime() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let model = f.model
        let display = "Studio Display XDR"
        let automatic = model.resolvedPatchProtocol(displayName: display)
        XCTAssertEqual(automatic.id, "L25_BLACK_5000MS")
        XCTAssertEqual(model.resolvedPatchProtocol(displayName: "Studio Display"), .legacy)
        model.directPatchArea = .ten
        XCTAssertEqual(model.resolvedPatchProtocol(displayName: display).id, "L10_BLACK_5000MS")
        model.directPatchDelay = .brief
        XCTAssertEqual(model.resolvedPatchProtocol(displayName: display), .legacy)
        model.directPatchArea = nil
        model.directPatchDelay = .minute
        let slow = model.resolvedPatchProtocol(displayName: display)
        XCTAssertEqual(slow.id, "L25_BLACK_60000MS")
        for count in [NativeCorrelationChart.patches.count, MonitorCharacterization.chart.count + MonitorCharacterization.holdout.count] {
            XCTAssertNoThrow(try automatic.validateSpectrometerChart(minimumReadings: count))
            XCTAssertThrowsError(try slow.validateSpectrometerChart(minimumReadings: count))
        }
        XCTAssertNoThrow(try slow.validateSpectrometerChart(minimumReadings: 10))
    }

    @MainActor
    func testDirectPatchChoicesPersistAndAutomaticFollowsDisplay() throws {
        let f = try fixture(); defer { f.cleanup() }
        let model = f.model
        XCTAssertNil(model.directPatchArea)
        XCTAssertNil(model.directPatchDelay)
        XCTAssertEqual(DirectPatchProtocol.automatic(displayName: "Studio Display XDR").id, "L25_BLACK_5000MS")
        for name in ["Studio Display", "Pro Display XDR", nil] {
            XCTAssertEqual(DirectPatchProtocol.automatic(displayName: name), .legacy)
        }
        model.measurementMode = .direct
        model.directPatchArea = .half
        model.directPatchDelay = .medium
        let snapshot = model.directPatchSettings
        XCTAssertEqual(snapshot.presentation.id, "L50_BLACK_2000MS")
        let restored = StudioModel(defaults: f.defaults)
        XCTAssertEqual(restored.directPatchSettings.presentation, snapshot.presentation)
        model.directPatchArea = nil
        model.directPatchDelay = nil
        XCTAssertEqual(model.directPatchSettings.presentation, model.automaticPatchProtocol)
        XCTAssertEqual(snapshot.presentation.id, "L50_BLACK_2000MS")
        XCTAssertNil(StudioModel(defaults: f.defaults).directPatchArea)
        f.defaults.set("140", forKey: "directPatchArea")
        f.defaults.set("invalid", forKey: "directPatchDelay")
        let fallback = StudioModel(defaults: f.defaults)
        XCTAssertNil(fallback.directPatchArea)
        XCTAssertNil(fallback.directPatchDelay)
    }

    @MainActor
    func testAreaAndTimingChangesKeepHistoryAndBlockMixedWhiteComparisons() throws {
        let f = try fixture(); defer { f.cleanup() }
        let m = f.model
        m.measurementMode = .direct
        let sample = NativeMeterReading(x: 115, y: 120, z: 130, spectrum: [], minimumChromaticityLuminance: 0.2)
        func save(_ config: DirectPatchProtocol, legacy: Bool = false) throws {
            var row = WhiteReading(native: sample, instrument: DirectInstrument.spectrometer.rawValue)
            if !legacy { row.patchProtocolID = config.id }
            row.directWhite = DirectWhiteConditions(display: "d", preset: "p", profile: "icc", gamma: "g",
                bypass: false, serial: "42", grid: .standard, exposure: .standard, slit: nil, correction: nil,
                sample: sample, presentation: config)
            try m.saveReading(row)
        }
        try save(.legacy, legacy: true)
        m.directPatchArea = .quarter
        XCTAssertNil(m.whitePointReading)
        try save(.init(area: .quarter, delay: .brief))
        XCTAssertTrue(m.whiteRepeatNotice?.contains("patch area") == true)
        XCTAssertFalse(m.whiteRepeatNotice?.contains("Δu′v′") == true)
        m.directPatchDelay = .long
        XCTAssertNil(m.whitePointReading)
        try save(m.directPatchSettings.presentation)
        XCTAssertTrue(m.whiteRepeatNotice?.contains("settling time") == true)
        try save(m.directPatchSettings.presentation)
        XCTAssertTrue(m.whiteRepeatNotice?.contains("Δu′v′") == true)
        let rows = StudioModel(defaults: f.defaults).readings
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.first?.recordedPatch, .legacy)
        XCTAssertEqual(rows.last?.recordedPatch?.id, "L25_BLACK_5000MS")
        let csv = WhiteReading.csv(rows).components(separatedBy: "\n")
        XCTAssertTrue(csv[0].hasSuffix(",Patch area %,Settling ms"))
        XCTAssertTrue(csv[1].hasSuffix(",10,300"))
        XCTAssertTrue(csv[4].hasSuffix(",25,5000"))
    }
}

extension StudioModelTests {
    @MainActor
    func testEngineeringArchiveRejectsChangedFileAndRetries() throws {
        let f = try fixture(); defer { f.cleanup() }
        let url = f.root.appendingPathComponent("readings.json")
        var archive = SessionReadingArchive()
        let reading = try XCTUnwrap(WhiteReading(output: "Yxy: 95 .32 .33"))
        archive.record(reading)
        var second = reading
        second.id = UUID()
        archive.record(second)
        try archive.save(to: url)
        let good = try Data(contentsOf: url)
        second.cct = 6500
        archive.record(second)
        for bad in [Data("[]".utf8), good.dropLast() + Data("!".utf8)] {
            try bad.write(to: url)
            let rejected: Bool
            do { try archive.save(to: url); rejected = false } catch { rejected = true }
            let disk = try Data(contentsOf: url)
            print("ARCHIVE bytes=\(bad.count) rejected=\(rejected) preserved=\(disk == bad) decodable=\((try? JSONDecoder().decode([WhiteReading].self, from: disk)) != nil)")
            XCTAssertTrue(rejected && disk == bad)
        }
        try good.write(to: url)
        try archive.save(to: url)
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: Data(contentsOf: url)), [reading,second])
    }

    @MainActor
    func testEngineeringLateTemperatureBeforeReference() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.showWhitePatch = false
        try f.executable("spotread", """
        print("Result is Yxy: 112 .31 .33")
        print("CCT = 6504K, Reference CCT = 5003K")
        print("Result is Yxy: 97 .31 .33")
        print("Reference CCT = 4500K")
        """)
        f.model.startWhiteMeasurement()
        try await waitUntil { !f.model.running }
        XCTAssertEqual(f.model.readings.map(\.cct), [6504,nil])
        let folder = try XCTUnwrap(f.model.currentDirectory)
        let bytes = try Data(contentsOf: folder.appendingPathComponent("readings.json"))
        XCTAssertEqual(try JSONDecoder().decode([WhiteReading].self, from: bytes).map(\.cct), [6504,nil])
    }

    @MainActor
    func testEngineeringDetailedToolAvailability() throws {
        let f = try fixture(); defer { f.cleanup() }
        f.model.available = [.dispcal]
        f.model.settings.workflow = .quick
        XCTAssertTrue(f.model.canStart)
        f.model.settings.workflow = .detailed
        XCTAssertFalse(f.model.canStart)
        f.model.available = [.dispcal, .targen, .dispread, .colprof]
        XCTAssertTrue(f.model.canStart)

        // The discovery result can outlive the executables.
        f.model.startCalibration()
        XCTAssertTrue(f.model.error?.contains("colprof") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.output.path))
    }

    @MainActor
    func testEngineeringLogCost() throws {
        let f = try fixture(); defer { f.cleanup() }
        let chunk = String(repeating: "w",count:256)
        for n in [256,512,1024,2048] {
            var times: [Double] = []
            for _ in 0..<3 {
                f.model.clearOutput()
                let t = ProcessInfo.processInfo.systemUptime
                for _ in 0..<n { f.model.appendLog(chunk) }
                times.append(1000 * (ProcessInfo.processInfo.systemUptime - t))
            }
            print("LOG chunks=\(n) retained=\(f.model.log.utf8.count) median_ms=\(times.sorted()[1])")
            XCTAssertTrue(f.model.log.hasSuffix(chunk))
            XCTAssertLessThanOrEqual(f.model.log.utf8.count, 300000)
        }
        f.model.clearOutput()
        f.model.appendLog(String(repeating: "光", count: 110001))
        XCTAssertLessThanOrEqual(f.model.log.utf8.count,300000)
        XCTAssertFalse(f.model.log.contains("�"))
    }
}

extension StudioModelTests {
    @MainActor
    func testEngineeringRollbackOwnership() throws {
        let original = try MonitorGammaTable.identity(count: 256)
        let previous = try original.scaled(by: 0.95)
        let pending = try original.scaled(by: 0.8)
        func decide(_ current: MonitorGammaTable) throws -> Bool {
            try NativeDisplayGamma.needsRestore(current: current, original: original,
                                                 confirmed: previous, pending: pending)
        }
        XCTAssertFalse(try decide(original))
        XCTAssertTrue(try decide(previous))
        XCTAssertTrue(try decide(pending))
        let rounded = try MonitorGammaTable(channels: pending.channels.map { $0.map { ($0 * 255).rounded() / 255 } })
        XCTAssertTrue(try decide(rounded))
        XCTAssertThrowsError(try decide(original.scaled(by: 0.61)))
        XCTAssertThrowsError(try decide(original.scaled(by: 0.999)))
        XCTAssertThrowsError(try NativeDisplayGamma.needsRestore(current: previous, original: original, confirmed: nil, pending: nil))
    }

    @MainActor
    func testEngineeringFinalAssignmentIdentity() throws {
        let url = URL(fileURLWithPath: "/tmp/fixture-final.icc")
        let other = URL(fileURLWithPath: "/tmp/fixture-first.icc")
        let record = NativeColorSyncCalibration.Recovery(displayUUID:"fixture", slot:"A", originalURL:nil,
            originalHash:"original", originalTable:try .identity(count:2), temporaryFolder:url.deletingLastPathComponent(),
            assignedTrials:[other,url])
        XCTAssertTrue(record.matchesFinal(slot:"A",url:url,expected:url))
        XCTAssertFalse(record.matchesFinal(slot:"B",url:url,expected:url))
        XCTAssertFalse(record.matchesFinal(slot:"A",url:nil,expected:url))
        XCTAssertFalse(record.matchesFinal(slot:"A",url:other,expected:other))
    }

    @MainActor
    func testEngineeringOpticalCheckUsesPhotometricY() throws {
        func sample(_ y: Double, _ photometric: Double) -> MonitorPatchReading {
            MonitorPatchReading(rgb: SIMD3(repeating:0.5),xyz: SIMD3(repeating:y),photometricY:photometric)
        }
        let base = sample(0.5,20)
        XCTAssertNil(try NativeMonitorWorkflow.opticalCheck(base,sample(0.3,12),base))
        let high = sample(50,20)
        XCTAssertNotNil(try NativeMonitorWorkflow.opticalCheck(high,sample(30,20),high))
        XCTAssertThrowsError(try NativeMonitorWorkflow.opticalCheck(high,sample(30,12),sample(50,10)))
    }
}

extension StudioModelTests {
    @MainActor
    func testRefreshDevicesRecoversBeforeDiscoveryAndReportsFailures() async throws {
        for fail in [false, true] {
            let f = try fixture()
            defer { f.cleanup() }
            try f.executable("spotread", "")
            let model = f.model
            let delegate = AppDelegate()
            delegate.model = model
            let journal = f.root.appendingPathComponent("pending.json")
            delegate.pendingDisplayJournals = { [journal] }
            var recovered = false
            delegate.recoverSessions = { files in
                XCTAssertEqual(files, [journal])
                XCTAssertFalse(model.available.contains(.spotread))
                recovered = true
                if fail { throw NativeDisplayRestoreError(message: "Could not restore the test preset.") }
            }
            delegate.refreshDevices()
            XCTAssertTrue(model.running)
            try await waitUntil { !model.running }
            XCTAssertTrue(recovered)
            XCTAssertTrue(model.available.contains(.spotread))
            XCTAssertEqual(model.error, fail ? "Could not restore the test preset." : nil)
        }
    }

    @MainActor
    func testRegressionLateCCTRejectsSameLengthArchiveDamage() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let url = f.root.appendingPathComponent("readings.json")
        var archive = SessionReadingArchive()
        var reading = try XCTUnwrap(WhiteReading(output: "Yxy: 95 .32 .33"))
        archive.record(reading)
        reading.id = UUID()
        archive.record(reading)
        try archive.save(to: url)

        let original = try Data(contentsOf: url)
        var damaged = original
        damaged[0] = 0x21 // Damage the opening bracket while keeping the size and suffix.
        try damaged.write(to: url, options: .atomic)
        reading.cct = 6504
        archive.record(reading)
        XCTAssertThrowsError(try archive.save(to: url))
        XCTAssertEqual(try Data(contentsOf: url), damaged)

        try original.write(to: url, options: .atomic)
        try archive.save(to: url)
        let rows = try JSONDecoder().decode([WhiteReading].self, from: Data(contentsOf: url))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last, reading)
    }

    @MainActor
    func testRegressionSpectraRejectsSameLengthReplacement() throws {
        let f = try fixture()
        defer { f.cleanup() }
        let url = f.root.appendingPathComponent("spectra.json")
        var archive = SpectraArchive()
        try archive.append(125, to: url)
        let replacement = Data("[225]".utf8)
        try replacement.write(to: url, options: .atomic)

        XCTAssertThrowsError(try archive.append(150, to: url))
        XCTAssertEqual(try Data(contentsOf: url), replacement)

        try Data("[125]".utf8).write(to: url)
        try archive.append(150, to: url)
        let file = try FileHandle(forUpdating: url)
        try file.seek(toOffset: 1)
        try file.write(contentsOf: Data("3".utf8))
        try file.close()
        XCTAssertThrowsError(try archive.append(175, to: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("[325,150]".utf8))
        try Data("[125,150]".utf8).write(to: url)
        try archive.append(175, to: url)
        XCTAssertEqual(try Data(contentsOf: url), Data("[125,150,175]".utf8))
    }

    @MainActor
    func testRegressionSpotreadEvictsGreyscaleExportWithHistory() async throws {
        let f = try fixture()
        defer { f.cleanup() }
        let model = f.model
        model.measurementMode = .spot
        model.showWhitePatch = false
        try saveGreyscale(model)
        XCTAssertEqual(model.greyscaleExportRows.count, 10)

        let sequence = model.greyscaleExportRows
        for (count, remaining) in [(90, 10), (1, 9), (9, 0)] {
            try f.executable("spotread", "for i in range(\(count)): print('Result is Yxy: 123 .31 .33')")
            model.startWhiteMeasurement()
            try await waitUntil { !model.running }
            XCTAssertEqual(model.status, "Complete")
            XCTAssertTrue(model.greyscaleReadings.isEmpty)
            XCTAssertEqual(model.lastGreyscaleRows, Array(sequence.suffix(remaining)))
            XCTAssertEqual(model.greyscaleExportRows, remaining == 10 ? sequence : [])
        }
        XCTAssertEqual(model.readings.count, 100)
        XCTAssertTrue(model.readings.allSatisfy { $0.greyscalePercent == nil })
        XCTAssertTrue(model.greyscaleExportRows.isEmpty)
    }

    @MainActor
    func testRegressionStandardObserverValidatesDeclaredSpectrum() throws {
        let value = NativeMeterReading(
            x: 100, y: 100, z: 100, spectrum: Array(repeating: 0.01234, count: 36),
            spectralGrid: .standard, minimumChromaticityLuminance: 0.2
        )
        let readings = Array(repeating: value, count: NativeCorrelationChart.patches.count)
        let chart = try NativeCorrelationChart.ti3(
            readings: readings, meter: "X-Rite i1Pro3 Plus", serial: "11",
            display: "D", displayUUID: "D1", presetID: "P", spectral: true
        )
        XCTAssertNoThrow(try MonitorMeasurements(text: chart))
        XCTAssertFalse(chart.contains("PHOTOMETRIC_Y"))
        for (source, replacement) in [("0.01234", "invalid"), ("0.01234", "NaN"),
                                      ("SPEC_380", "MISSING_BAND"), ("SPECTRAL_BANDS \"36\"", "SPECTRAL_BANDS \"35\""),
                                      ("REFERENCE_SPECTRAL_GRID \"standard\"", "REFERENCE_SPECTRAL_GRID \"unknown\"")] {
            let damaged = chart.replacingOccurrences(of: source, with: replacement)
            XCTAssertNotEqual(chart, damaged)
            XCTAssertThrowsError(try MonitorMeasurements(text: damaged))
        }
    }
}
