import AppKit
import ArgyllCore
import CoreGraphics
import Foundation

enum NativeMonitorWorkflowKind: String, CaseIterable, Identifiable {
    case calibrateAndProfile = "Calibrate + profile"
    case calibrate = "Calibrate only"
    case profile = "Profile current response"
    case greyscale = "Automatic greyscale sequence"

    var id: String { rawValue }
    var includesCalibration: Bool { self == .calibrate || self == .calibrateAndProfile }
    var includesProfile: Bool { self == .profile || self == .calibrateAndProfile }
}

struct NativeMonitorOptions {
    let displayID: UInt32
    let measurementProtocol: DirectPatchProtocol
    let name: String
    let target: MonitorCalibrationTarget?
    let buildProfile: Bool
    let bypassCurves: Bool
    let spectralGrid: NativeSpectralGrid?
    let slitFunction: SlitFunction?
    let observer: NativeObserver
    let exposure: NativeDisplayExposure
}

struct NativeDisplayRestoreError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct NativeMonitorReport: Codable {
    let displayName: String
    let displayUUID: String
    let startingProfileHash: String?
    let meter: String
    let correction: String?
    let requested: MonitorCalibrationTarget?
    let calibrationUnavailable: String?
    let calibrated: Bool
    let targetsMet: Bool?
    let targetY: Double?
    let white: SIMD3<Double>
    let black: SIMD3<Double>
    let whiteError: Double?
    let maximumToneError: Double?
    let maximumProfileYError: Double
    let meanProfileChromaticityError: Double?
    let calibrationChart: [MonitorPatchReading]
    let profileChart: [MonitorPatchReading]
    let holdout: [MonitorPatchReading]
    let shadow: MonitorShadowCalibration.Report?
    var profileSHA256: String? = nil
    var calibrationCurvesBypassed: Bool? = nil

    func validateProfileData(_ data: Data) throws {
        guard let profileSHA256 else {
            throw ArgumentError.invalid("This session predates ICC fingerprinting. Remeasure to use automatic display selection.")
        }
        guard NativeProfileAssignment.fingerprint(data) == profileSHA256 else {
            throw ArgumentError.invalid("The ICC file does not match its measurement report.")
        }
    }

    var startingPresetID: String? = nil
    var evaluatedICC: Bool? = nil
    var spectralGrid: NativeSpectralGrid? = nil
    var correctionReferenceSpectralGrid: NativeSpectralGrid? = nil
    var correctionReferenceColorimetry: NativeCorrelationReferenceColorimetry? = nil
    var verificationSlitFunctionID: String? = nil
    var patchProtocolID: String? = nil
    var observer: NativeObserver.Identity? = nil
    var observerFile: ObserverFile? = nil
    var displayExposure: NativeDisplayExposure? = nil

    var recordedPatchProtocol: DirectPatchProtocol? { patchProtocolID.flatMap(DirectPatchProtocol.init(id:)) }
    var canVerifyWithCurrentPatchProtocol: Bool {
        guard let recordedPatchProtocol else { return false }
        return recordedPatchProtocol.installedVerificationWarning == nil
    }
    var measurementYUnit: String { observer?.isStandard == false ? "Y · selected CMF" : "cd/m²" }

    var verificationSpectralGrid: NativeSpectralGrid {
        if verificationSlitFunctionID != nil { return .fine }
        return spectralGrid ?? correctionReferenceSpectralGrid ?? .standard
    }

    var verificationMinimumY: Double {
        // Each spectrometer reading is already screened on measured luminance before reweighted XYZ reaches the shadow check.
        if observer?.isStandard == false || correctionReferenceColorimetry == .i1ProfilerModel { return 0 }
        return NativeI1Pro3Plus.displayLuminanceRange.lowerBound
    }
}

@MainActor
final class NativeMonitorWorkflow {
    let patch: NativeDisplayPatch
    private let display: CGDirectDisplayID
    private let displayName: String
    private let uuid: String
    private let startingProfileHash: String
    private let startingSetup: NativeCorrectionSetup
    private let meter: String
    private let correction: String?
    private let spectralGrid: NativeSpectralGrid?
    private let correctionReferenceSpectralGrid: NativeSpectralGrid?
    private let correctionReferenceColorimetry: NativeCorrelationReferenceColorimetry?
    private let verificationSlitFunctionID: String?
    private let lowLightLimit: Double
    private let observer: NativeObserver
    private let read: @MainActor (DirectCurveBypass?) async throws -> NativeMeterReading
    private var originalGamma: MonitorGammaTable?
    private var gammaTouched = false
    private var pendingGamma: MonitorGammaTable?
    private var expectedGamma: MonitorGammaTable?
    private var colorSyncCalibration: NativeColorSyncCalibration?
    private var profileBypass: DirectCurveBypass?

    init(screen: NSScreen, measurementProtocol: DirectPatchProtocol, presentation: NativePatchPresentation,
         meter: String, correction: String?, spectralGrid: NativeSpectralGrid?,
         correctionReferenceSpectralGrid: NativeSpectralGrid?, correctionReferenceColorimetry: NativeCorrelationReferenceColorimetry?,
         verificationSlitFunctionID: String?, lowLightLimit: Double,
         observer: NativeObserver, onCancel: @escaping () -> Void,
         read: @escaping @MainActor (DirectCurveBypass?) async throws -> NativeMeterReading) throws {
        let id = NativeDisplayPatch.id(of: screen)
        guard let uuid = NativeProfileAssignment.identifier(display: id) else {
            throw ArgumentError.invalid("Could not identify the selected display in ColorSync.")
        }
        display = id
        displayName = screen.localizedName
        self.uuid = uuid
        guard let fingerprint = NativeProfileAssignment.fingerprint(display: id) else {
            throw ArgumentError.invalid("ColorSync could not identify the starting profile. Select a display preset and retry.")
        }
        startingProfileHash = fingerprint
        expectedGamma = try? NativeDisplayGamma.read(id)
        startingSetup = try NativeCorrectionSetup.current(display: id)
        self.meter = meter
        self.correction = correction
        self.spectralGrid = spectralGrid
        self.correctionReferenceSpectralGrid = correctionReferenceSpectralGrid
        self.correctionReferenceColorimetry = correctionReferenceColorimetry
        self.verificationSlitFunctionID = verificationSlitFunctionID
        self.lowLightLimit = lowLightLimit
        self.observer = observer
        self.read = read
        patch = NativeDisplayPatch(screen: screen, level: 1, measurementProtocol: measurementProtocol,
                                   presentation: presentation, showsAlignmentTarget: true, onCancel: onCancel)
    }

    func run(name: String, target: MonitorCalibrationTarget?, profile: Bool, bypassCurves: Bool,
             exposure: NativeDisplayExposure? = nil, directory: URL, readGray: () async throws -> NativeMeterReading,
             progress: (String, Double?) -> Void) async throws -> (NativeMonitorReport, URL?) {
        do {
            try verifyStartingSetup()
            let (measured, profileData, table): (NativeMonitorReport, Data?, MonitorGammaTable?)
            if bypassCurves {
                guard target == nil, profile else {
                    throw ArgumentError.invalid("Curve bypass is only available when profiling without calibration.")
                }
                progress("Check display curves with three gray readings", nil)
                let curves = try DirectCurveBypass.prepare(display: display, directory: directory)
                (measured, profileData, table) = try await curves.measure(patch: patch, readGray: readGray) {
                    profileBypass = curves
                    defer { profileBypass = nil }
                    return try await measure(name: name, target: nil, profile: true, directory: directory, progress: progress)
                }
                try verifyStartingSetup()
            } else {
                (measured, profileData, table) = try await measure(name: name, target: target, profile: profile,
                                                                  directory: directory, progress: progress)
            }
            try await restore()
            try Task.checkCancellation()
            if let table {
                try JSONEncoder().encode(table).write(to: directory.appendingPathComponent("calibrated-gamma.json"), options: .atomic)
            }
            var report = measured
            if target == nil && profile { report.calibrationCurvesBypassed = bypassCurves }
            report.profileSHA256 = profileData.map(NativeProfileAssignment.fingerprint)
            report.displayExposure = exposure
            let reportURL = directory.appendingPathComponent("monitor-report.json")
            try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
            guard let profileData else { return (report, nil) }
            let url = directory.appendingPathComponent("monitor.icc")
            try profileData.write(to: url, options: .atomic)
            return (report, url)
        } catch let failure {
            do { try await restore() }
            catch {
                throw NativeDisplayRestoreError(message: "The previous gamma table could not be restored. The original table is saved in the session folder. \(error.localizedDescription)")
            }
            throw failure
        }
    }

    func restore() async throws {
        if gammaTouched, let originalGamma {
            if let colorSyncCalibration {
                try await colorSyncCalibration.restore()
                expectedGamma = originalGamma
            } else {
                try verifyStartingSetup()
                // A verified write establishes ownership only while that readback still matches.
                let current = try NativeDisplayGamma.read(display)
                if try NativeDisplayGamma.needsRestore(current: current, original: originalGamma,
                                                       confirmed: expectedGamma, pending: pendingGamma) {
                    expectedGamma = try NativeDisplayGamma.apply(originalGamma, display: display)
                } else {
                    expectedGamma = current
                }
                pendingGamma = nil
            }
            gammaTouched = false
            if colorSyncCalibration != nil { try patch.refreshColorSpace() }
        }
    }

    private func measure(name: String, target: MonitorCalibrationTarget?, profile: Bool, directory: URL,
                         progress: (String, Double?) -> Void) async throws -> (NativeMonitorReport, Data?, MonitorGammaTable?) {
        var plan: MonitorCalibrationPlan?
        var calibrationChart: [MonitorPatchReading] = []
        var unavailable: String?
        // The uncorrected i1Display Pro has a lower black measurement limit than the spectrometer.
        let minimumBlackLuminance = max(0.1, lowLightLimit)
        if profileBypass == nil {
            try verifyMeasurementSetup()
            if let table = expectedGamma, (try? NativeDisplayGamma.validateForWriting(table)) != nil {
                originalGamma = table
            }
        }

        if let target {
            progress("Check optical gamma control", nil)
            if let originalGamma {
                try JSONEncoder().encode(originalGamma).write(to: directory.appendingPathComponent("original-gamma.json"), options: .atomic)
                if displayName == "Studio Display XDR" {
                    do {
                        colorSyncCalibration = try NativeColorSyncCalibration(display: display, original: originalGamma, directory: directory)
                    } catch {
                        unavailable = error.localizedDescription
                    }
                }
                if unavailable == nil { unavailable = try await checkGamma(originalGamma) }
                if unavailable == nil {
                    try await setGamma(MonitorGammaTable.identity(count: originalGamma.count))
                    calibrationChart = try await Self.chart(MonitorCharacterization.chart, label: "Measure uncalibrated RGB ramps", measure: measure, progress: progress)
                    let originalResponse = try MonitorCharacterization(readings: calibrationChart, minimumBlackLuminance: minimumBlackLuminance)
                    let candidate = try originalResponse.calibration(to: target, count: originalGamma.count)
                    try await setGamma(candidate.table)
                    plan = candidate
                }
            } else {
                unavailable = "macOS did not expose the display’s current gamma table."
            }
            if let unavailable, !profile { throw ArgumentError.invalid(unavailable) }
        }

        let label = profileBypass != nil ? "Measure RGB ramps with linear curves"
            : (plan == nil ? "Measure current RGB ramps" : "Measure calibrated RGB ramps")
        var captured = try await Self.chart(MonitorCharacterization.chart, label: label, measure: measure, progress: progress)
        var characterization = try MonitorCharacterization(readings: captured, minimumBlackLuminance: minimumBlackLuminance)
        var table = plan?.table
        var shadow: MonitorShadowCalibration.Report?
        if let plan {
            let black = characterization.black.y
            let refinement = try await MonitorShadowCalibration.refine(
                base: plan.table, targetY: plan.targetY(at: 0.06, black: black),
                minimumY: observer.identity.isStandard ? lowLightLimit : 0,
                read: {
                    let sample = try await self.measure($0)
                    return sample.photometricY >= self.lowLightLimit ? sample.xyz : .zero
                }, apply: setGamma, progress: { progress($0, nil) }
            )
            table = refinement.table ?? plan.table
            shadow = refinement.report
            if refinement.table != nil {
                captured = try await Self.chart(MonitorCharacterization.chart, label: "Measure final RGB ramps", measure: measure, progress: progress)
                characterization = try MonitorCharacterization(readings: captured, minimumBlackLuminance: minimumBlackLuminance)
            }
        }
        let holdout = try await Self.chart(MonitorCharacterization.holdout, label: "Measure independent verification patches", measure: measure, progress: progress)
        try Task.checkCancellation()
        let profileData: Data?
        let predicted: [SIMD3<Double>]
        let evaluatedHoldout: [SIMD3<Double>]
        if profile {
            guard observer.identity.isStandard || (captured + holdout).allSatisfy({ $0.standardXYZ != nil }) else {
                throw ArgumentError.invalid("Building the ICC requires CIE 1931 XYZ for every profiling patch.")
            }
            progress("Build the ICC and evaluate its ColorSync transform", nil)
            let pcs = try MonitorCharacterization(readings: captured.map {
                MonitorPatchReading(rgb: $0.rgb, xyz: $0.standardXYZ ?? $0.xyz)
            }, minimumBlackLuminance: minimumBlackLuminance)
            let data = try Self.makeProfile(name: name, display: pcs, calibrated: table,
                                            bypass: profileBypass?.linear, original: originalGamma)
            try profileBypass?.verifyProfile(data)
            predicted = try NativeMonitorProfile.predict(holdout.map(\.rgb), using: data, whiteY: pcs.white.y)
            evaluatedHoldout = holdout.map { $0.standardXYZ ?? $0.xyz }
            profileData = data
        } else {
            predicted = holdout.map { characterization.predict(rgb: $0.rgb) }
            evaluatedHoldout = holdout.map(\.xyz)
            profileData = nil
        }
        let report = score(plan: plan, target: target, unavailable: unavailable,
                           characterization: characterization, calibrationChart: calibrationChart, captured: captured,
                           holdout: holdout, shadow: shadow, evaluatedHoldout: evaluatedHoldout,
                           predicted: predicted, evaluatedICC: profile)
        return (report, profileData, table)
    }

    static func makeProfile(name: String, display: MonitorCharacterization, calibrated: MonitorGammaTable?,
                            bypass: MonitorGammaTable?, original: MonitorGammaTable?) throws -> Data {
        // A rejected calibration probe restores the original curves before characterization.
        // The ICC must reproduce those curves even when no new calibration was possible.
        try NativeMonitorProfile.make(name: name, display: display, calibration: calibrated ?? bypass ?? original)
    }

    private func score(plan: MonitorCalibrationPlan?, target: MonitorCalibrationTarget?, unavailable: String?,
                       characterization: MonitorCharacterization, calibrationChart: [MonitorPatchReading],
                       captured: [MonitorPatchReading], holdout: [MonitorPatchReading],
                       shadow: MonitorShadowCalibration.Report?, evaluatedHoldout: [SIMD3<Double>],
                       predicted: [SIMD3<Double>],
                       evaluatedICC: Bool) -> NativeMonitorReport {
        let whiteError = plan.flatMap { monitorChromaticityError(characterization.white, $0.white) }
        let toneError = plan.flatMap { plan in
            holdout.filter { $0.rgb.x == $0.rgb.y && $0.rgb.y == $0.rgb.z && $0.photometricY >= lowLightLimit }
                .map { abs($0.xyz.y - plan.targetY(at: $0.rgb.x, black: characterization.black.y)) / plan.white.y }.max()
        }
        let targetsMet = plan.map {
            let yError = abs($0.white.y - characterization.white.y) / $0.white.y
            return shadow?.outcome != .whiteCheckFailed && (whiteError ?? .infinity) <= 0.003 && yError <= 0.03 && (toneError ?? .infinity) <= 0.025
                && ($0.desiredLuminance.map { abs($0 - characterization.white.y) / $0 <= 0.03 } ?? true)
        }
        let predictions = Array(zip(evaluatedHoldout, predicted))
        let errors = zip(holdout, predictions).compactMap { patch, pair in
            patch.photometricY >= lowLightLimit ? monitorChromaticityError(pair.0, pair.1) : nil
        }
        return NativeMonitorReport(displayName: displayName, displayUUID: uuid, startingProfileHash: startingProfileHash,
                                   meter: meter, correction: correction,
                                   requested: target, calibrationUnavailable: unavailable, calibrated: plan != nil,
                                   targetsMet: targetsMet, targetY: plan?.white.y, white: characterization.white,
                                   black: characterization.black, whiteError: whiteError, maximumToneError: toneError,
                                   maximumProfileYError: predictions.map { abs($0.0.y - $0.1.y) }.max() ?? 0,
                                   meanProfileChromaticityError: errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count),
                                   calibrationChart: calibrationChart, profileChart: captured, holdout: holdout, shadow: shadow,
                                   startingPresetID: startingSetup.preset, evaluatedICC: evaluatedICC, spectralGrid: spectralGrid,
                                   correctionReferenceSpectralGrid: correctionReferenceSpectralGrid,
                                   correctionReferenceColorimetry: correctionReferenceColorimetry,
                                   verificationSlitFunctionID: verificationSlitFunctionID,
                                   patchProtocolID: patch.measurementProtocol.id,
                                   observer: observer.identity, observerFile: observer.file)
    }

    private func checkGamma(_ original: MonitorGammaTable) async throws -> String? {
        let gray = SIMD3<Double>(repeating: 0.5)
        let baseline = try await measure(gray)
        do { try await setGamma(original.scaled(by: 0.8)) }
        catch let failure {
            try await restore()
            return failure.localizedDescription
        }
        let attenuated = try await measure(gray)
        try await restore()
        let restored = try await measure(gray)
        return try Self.opticalCheck(baseline, attenuated, restored)
    }

    static func opticalCheck(_ baseline: MonitorPatchReading, _ attenuated: MonitorPatchReading,
                             _ restored: MonitorPatchReading) throws -> String? {
        try NativeDisplayGamma.opticalCheckFailure(baseline: baseline.photometricY,
                                                  attenuated: attenuated.photometricY,
                                                  restored: restored.photometricY)
    }

    private func verifyStartingSetup() throws {
        guard CGDisplayIsOnline(display) != 0 else { throw ArgumentError.invalid("The selected display disconnected.") }
        try startingSetup.validate(current: NativeCorrectionSetup.current(display: display))
        guard NativeProfileAssignment.fingerprint(display: display) == startingProfileHash else {
            throw ArgumentError.invalid("The active display profile changed during measurement.")
        }
    }

    private func verifyMeasurementSetup() throws {
        if let expectedGamma, profileBypass == nil {
            let current = try NativeDisplayGamma.read(display)
            guard current.matches(expectedGamma, tolerance: DirectCurveBypass.tolerance) else {
                throw ArgumentError.invalid("Display curves changed during the chart. Repeat the measurement.")
            }
        }
        if let profileBypass {
            try profileBypass.verify()
        } else if let colorSyncCalibration {
            try colorSyncCalibration.verifyCurrentAssignment()
        } else {
            try verifyStartingSetup()
        }
    }

    private func setGamma(_ table: MonitorGammaTable) async throws {
        try verifyMeasurementSetup()
        let previouslyTouched = gammaTouched
        gammaTouched = true
        if let colorSyncCalibration {
            try await colorSyncCalibration.apply(table)
            expectedGamma = table
            try patch.refreshColorSpace()
            return
        }
        do {
            // If a write succeeds but its readback fails, still attempt rollback.
            pendingGamma = table
            expectedGamma = try NativeDisplayGamma.apply(table, display: display)
            pendingGamma = nil
        } catch let rejection as NativeDisplayGamma.Rejected {
            if !previouslyTouched, let originalGamma, let measured = try? NativeDisplayGamma.read(display),
               measured.matches(originalGamma, tolerance: DirectCurveBypass.tolerance) {
                pendingGamma = nil
                gammaTouched = false
                expectedGamma = measured
            }
            throw rejection
        }
    }

    static func chart(_ patches: [SIMD3<Double>], label: String,
                      measure: (SIMD3<Double>) async throws -> MonitorPatchReading,
                      progress: (String, Double?) -> Void) async throws -> [MonitorPatchReading] {
        var result: [MonitorPatchReading] = []
        for (index, point) in patches.enumerated() {
            let title = "\(label) · \(index + 1) of \(patches.count)"
            progress(title, Double(index) / Double(patches.count))
            result.append(try await measure(point))
            progress(title, Double(result.count) / Double(patches.count))
        }
        return result
    }

    private func measure(_ rgb: SIMD3<Double>) async throws -> MonitorPatchReading {
        try Task.checkCancellation()
        try verifyMeasurementSetup()
        let reading = try await patch.measure(rgb: rgb) {
            try verifyMeasurementSetup()
            return try await read(profileBypass)
        }
        try verifyMeasurementSetup()
        try Task.checkCancellation()
        guard (0..<3).allSatisfy({ reading.xyz[$0].isFinite }) else { throw ArgumentError.invalid("The meter returned invalid XYZ.") }
        if spectralGrid != nil, reading.photometricY > NativeI1Pro3Plus.displayLuminanceRange.upperBound {
            throw ArgumentError.invalid("Chart patch exceeds the spectrometer’s luminance range.")
        }
        return MonitorPatchReading(rgb: rgb, xyz: reading.xyz, standardXYZ: reading.standardXYZ,
                                   photometricY: reading.observer == nil ? nil : reading.photometricY,
                                   acquisition: reading.acquisition)
    }
}
