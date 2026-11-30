import AppKit
import ArgyllCore
import Foundation

struct NativeInstalledProfileReport: Codable {
    let displayName: String
    let trial: MonitorShadowCalibration.Report
    let verification: MonitorShadowCalibration.InstalledCheck?
    var keptCorrection: Bool { verification?.passed == true }
}

@MainActor
enum NativeInstalledProfileVerification {
    static func run(source: URL, session: NativeMonitorReport, patch initialPatch: NativeDisplayPatch,
                    directory: URL, meter: NativeI1Pro3Plus,
                    progress: (String) -> Void) async throws -> NativeInstalledProfileReport {
        let display = try NativeProfileAssignment.display(for: session.displayUUID)
        try NativeProfileAssignment.verifyInstalled(source, display: display)
        guard let target = session.requested, target.whitePoint == .d65, session.calibrated else {
            throw ArgumentError.invalid("Choose a calibrated native D65 profile for the post-activation check.")
        }
        let base = try NativeDisplayGamma.read(display)
        let control = try NativeColorSyncCalibration(display: display, original: base, directory: directory)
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
            try await patch.settleForReading(rgb: rgb, delay: .milliseconds(400))
            let sample = try await meter.measure()
            return SIMD3(sample.x, sample.y, sample.z)
        }

        let reportURL = directory.appendingPathComponent("post-activation-shadow.json")
        let refinedURL = directory.appendingPathComponent("monitor-shadow-refined.icc")
        var installedURL: URL?
        var savedRefinement = false
        do {
            let trial = try await MonitorShadowCalibration.refine(base: base, targetY: targetY, minimumY: minimumY,
                                                                 phase: .installedD65, read: read, apply: control.apply,
                                                                 progress: progress)
            guard let table = trial.table else {
                try restore(control, source: source, display: display)
                let report = NativeInstalledProfileReport(displayName: session.displayName, trial: trial.report, verification: nil)
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
                return report
            }

            try Task.checkCancellation()
            let libraryURL = try NativeProfileAssignment.libraryProfileURL(prefix: "Monitor-Shadow")
            installedURL = libraryURL
            let data = try control.activatePermanent(libraryURL, table: table)
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else {
                throw ArgumentError.invalid("The display disconnected after the shadow profile was assigned.")
            }
            patch.close()
            patch = NativeDisplayPatch(screen: screen, level: 0.06)
            progress("Remeasure 6% gray and D65 white with the final ICC active")
            let verification = try await MonitorShadowCalibration.verifyInstalledD65(trial.report, targetY: targetY,
                                                                                       minimumY: minimumY, read: read)
            let report = NativeInstalledProfileReport(displayName: session.displayName, trial: trial.report, verification: verification)
            try Task.checkCancellation()
            if verification.passed {
                try data.write(to: refinedURL, options: .atomic)
                savedRefinement = true
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
                try control.finishPermanent(libraryURL, profile: data, table: table)
            } else {
                try restore(control, source: source, display: display)
                try? FileManager.default.removeItem(at: libraryURL)
                try JSONEncoder().encode(report).write(to: reportURL, options: .atomic)
            }
            return report
        } catch let failure {
            try restore(control, source: source, display: display)
            if let installedURL { try? FileManager.default.removeItem(at: installedURL) }
            if savedRefinement {
                try? FileManager.default.removeItem(at: refinedURL)
                try? FileManager.default.removeItem(at: reportURL)
            }
            throw failure
        }
    }

    private static func restore(_ control: NativeColorSyncCalibration, source: URL, display: CGDirectDisplayID) throws {
        do {
            try control.restore()
            try NativeProfileAssignment.verifyInstalled(source, display: display)
        } catch {
            throw NativeDisplayRestoreError(message: "ColorSync could not restore the installed ICC after the shadow check. \(error.localizedDescription)")
        }
    }
}
