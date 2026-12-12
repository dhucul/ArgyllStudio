import AppKit
import ArgyllCore
import Foundation

struct NativeInstalledProfileReport: Codable {
    let displayName: String
    let trial: MonitorShadowCalibration.Report
    let verification: MonitorShadowCalibration.InstalledCheck?
    var measuredSession: NativeMonitorReport? = nil
    var passed: Bool { verification?.passed == true }
    var keptCorrection: Bool { passed && trial.outcome == .applied }
}

@MainActor
enum NativeInstalledProfileVerification {
    static func run(source: URL, session: NativeMonitorReport, patch: NativeDisplayPatch,
                    directory: URL, meter: NativeI1Pro3Plus, slitFunction: SlitFunction?, observer: NativeObserver,
                    progress: (String) -> Void) async throws -> NativeInstalledProfileReport {
        guard session.verificationSlitFunctionID == slitFunction?.identifier else {
            throw ArgumentError.invalid("ICC verification requires the slit profile recorded by the original session.")
        }
        guard let recorded = session.recordedPatchProtocol, patch.measurementProtocol == recorded else {
            throw ArgumentError.invalid("Optical verification requires the patch area and settling time recorded during calibration.")
        }
        if let warning = recorded.installedVerificationWarning {
            throw ArgumentError.invalid(warning)
        }
        guard observer.matches(session.observer ?? NativeObserver.standard.identity) else {
            throw ArgumentError.invalid("Optical verification needs the observer recorded by the original calibration.")
        }
        let display = try NativeProfileAssignment.display(for: session.displayUUID)
        guard let target = session.requested, target.whitePoint == .d65, session.calibrated else {
            throw ArgumentError.invalid("Choose a calibrated native D65 profile for the post-activation check.")
        }
        let original = try NativeDisplayGamma.read(display)
        let (baseProfile, embedded) = try NativeProfileAssignment.validatedProfile(at: source, calibrated: true, report: session,
                                                                                   formulaSampleCount: original.count)
        guard let base = embedded else { throw ArgumentError.invalid("The calibrated ICC has no gamma table.") }
        try NativeProfileAssignment.verifyDisplayPreset(session, display: display,
                                                      allowedProfileHash: NativeProfileAssignment.fingerprint(baseProfile))
        let control = try NativeColorSyncCalibration(display: display, original: original, directory: directory)
        let black = session.black.y
        let targetY = black + (session.white.y - black) * target.tone.fraction(0.06, black: black, white: session.white.y)
        let d65White = target.unitWhiteXYZ(measured: session.white)
        let minimumY = session.verificationMinimumY
        defer { patch.close() }

        var expectedGamma = original
        func verify() throws {
            try control.verifyCurrentAssignment()
            let current = try NativeDisplayGamma.read(display)
            guard current.matches(expectedGamma, tolerance: DirectCurveBypass.tolerance) else {
                throw ArgumentError.invalid("Display curves changed during ICC verification.")
            }
        }
        func read(_ rgb: SIMD3<Double>) async throws -> SIMD3<Double> {
            try Task.checkCancellation()
            guard (try? NativeProfileAssignment.display(for: session.displayUUID)) == display else {
                throw ArgumentError.invalid("The selected display disconnected during verification.")
            }
            try verify()
            let sample = try await patch.measure(rgb: rgb) {
                try verify()
                return try await meter.measure(grid: session.verificationSpectralGrid, slitFunction: slitFunction,
                                               observer: observer, exposure: session.displayExposure ?? .standard)
            }
            try verify()
            guard sample.photometricY <= NativeI1Pro3Plus.displayLuminanceRange.upperBound else {
                throw ArgumentError.invalid("Verification patch exceeds the spectrometer’s luminance range.")
            }
            guard sample.photometricY >= NativeI1Pro3Plus.displayLuminanceRange.lowerBound else { return .zero }
            return try (session.correctionReferenceColorimetry ?? .directUSB).referenceReading(sample).xyz
        }

        let reportURL = directory.appendingPathComponent("post-activation-shadow.json")
        let refinedURL = directory.appendingPathComponent("monitor-shadow-refined.icc")
        do {
            try Task.checkCancellation()
            progress("Temporarily assign the ICC for optical verification")
            try await control.applyBase(profile: baseProfile, table: base)
            expectedGamma = base
            try patch.refreshColorSpace()
            let trial = try await MonitorShadowCalibration.refine(base: base, targetY: targetY, minimumY: minimumY,
                                                                 phase: .installedD65, d65White: d65White, read: read, apply: { table in
                                                                     try await control.apply(table)
                                                                     expectedGamma = table
                                                                     try patch.refreshColorSpace()
                                                                 },
                                                                 progress: progress)
            guard trial.table != nil || trial.report.outcome == .alreadyNeutral else {
                try await control.restore()
                let report = NativeInstalledProfileReport(displayName: session.displayName, trial: trial.report, verification: nil)
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
                return report
            }

            try Task.checkCancellation()
            let table = trial.table ?? base
            let libraryURL = try NativeProfileAssignment.libraryProfileURL(prefix: trial.table == nil ? "Monitor" : "Monitor-Shadow")
            let data = try await control.activatePermanent(libraryURL, table: table)
            expectedGamma = table
            try patch.refreshColorSpace()
            progress("Remeasure 6% gray and D65 white with the final ICC active")
            let verification = try await MonitorShadowCalibration.verifyInstalledD65(trial.report, targetY: targetY,
                                                                                       minimumY: minimumY, expectedWhiteY: session.white.y, d65White: d65White,
                                                                                       read: read)
            var verifiedSession = session
            verifiedSession.profileSHA256 = NativeProfileAssignment.fingerprint(data)
            let report = NativeInstalledProfileReport(displayName: session.displayName, trial: trial.report, verification: verification, measuredSession: verifiedSession)
            try Task.checkCancellation()
            if report.passed {
                if report.keptCorrection { try data.write(to: refinedURL, options: .atomic) }
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
                try await control.finishPermanent(libraryURL, profile: data, table: table)
            } else {
                try await control.restore()
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
            }
            return report
        } catch let failure {
            try await control.restore()
            try? FileManager.default.removeItem(at: refinedURL)
            try? FileManager.default.removeItem(at: reportURL)
            throw failure
        }
    }
}
