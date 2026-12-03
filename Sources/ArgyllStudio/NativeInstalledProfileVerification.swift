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
    static func run(source: URL, session: NativeMonitorReport, patch initialPatch: NativeDisplayPatch,
                    directory: URL, meter: NativeI1Pro3Plus,
                    progress: (String) -> Void) async throws -> NativeInstalledProfileReport {
        let display = try NativeProfileAssignment.display(for: session.displayUUID)
        guard let target = session.requested, target.whitePoint == .d65, session.calibrated else {
            throw ArgumentError.invalid("Choose a calibrated native D65 profile for the post-activation check.")
        }
        let (baseProfile, embedded) = try NativeProfileAssignment.validatedProfile(at: source, calibrated: true)
        guard let base = embedded else { throw ArgumentError.invalid("The calibrated ICC has no gamma table.") }
        try NativeProfileAssignment.verifyDisplayPreset(session, display: display,
                                                      allowedProfileHash: NativeProfileAssignment.fingerprint(baseProfile))
        let control = try NativeColorSyncCalibration(display: display, original: NativeDisplayGamma.read(display), directory: directory)
        let minimumY = 0.2
        let black = session.black.y >= minimumY ? session.black.y : 0
        let targetY = black + (session.white.y - black) * target.tone.fraction(0.06, black: black, white: session.white.y)
        var patch = initialPatch
        defer { patch.close() }

        func read(_ rgb: SIMD3<Double>) async throws -> SIMD3<Double> {
            try Task.checkCancellation()
            guard (try? NativeProfileAssignment.display(for: session.displayUUID)) == display else {
                throw ArgumentError.invalid("The selected display disconnected during verification.")
            }
            try control.verifyCurrentAssignment()
            try await patch.settleForReading(rgb: rgb, delay: .milliseconds(400))
            try control.verifyCurrentAssignment()
            let sample = try await meter.measure(grid: session.verificationSpectralGrid)
            try control.verifyCurrentAssignment()
            return SIMD3(sample.x, sample.y, sample.z)
        }

        let reportURL = directory.appendingPathComponent("post-activation-shadow.json")
        let refinedURL = directory.appendingPathComponent("monitor-shadow-refined.icc")
        do {
            try Task.checkCancellation()
            progress("Temporarily assign the ICC for optical verification")
            try await control.applyBase(profile: baseProfile, table: base)
            patch.close()
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else {
                throw ArgumentError.invalid("The display disconnected during verification.")
            }
            patch = NativeDisplayPatch(screen: screen, level: 1)
            let trial = try await MonitorShadowCalibration.refine(base: base, targetY: targetY, minimumY: minimumY,
                                                                 phase: .installedD65, read: read, apply: control.apply,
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
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else {
                throw ArgumentError.invalid("The display disconnected after the shadow profile was assigned.")
            }
            patch.close()
            patch = NativeDisplayPatch(screen: screen, level: 0.06)
            progress("Remeasure 6% gray and D65 white with the final ICC active")
            let verification = try await MonitorShadowCalibration.verifyInstalledD65(trial.report, targetY: targetY,
                                                                                       minimumY: minimumY, expectedWhiteY: session.white.y,
                                                                                       read: read)
            let report = NativeInstalledProfileReport(displayName: session.displayName, trial: trial.report, verification: verification, measuredSession: session)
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
