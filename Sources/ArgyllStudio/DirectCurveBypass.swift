import ArgyllCore
import ColorSync
import CoreGraphics
import Foundation

/// One Direct USB spot reading or chart pass. Restore before the next user action.
@MainActor
struct DirectCurveBypass {
    let linear: MonitorGammaTable
    static let tolerance: Float = 0.0001
    let apply: (MonitorGammaTable) async throws -> Void
    let verifyTable: (MonitorGammaTable) throws -> Void
    let restore: () async throws -> Void
    private(set) var originalSetup: NativeCorrectionSetup? = nil

    // Some XDR presets are identified by the active profile hash. A temporary
    // assignment changes that hash, while the CCMX belongs to the original setup.
    func validateCorrection(_ expected: NativeCorrectionSetup, display: CGDirectDisplayID) throws {
        try verify()
        try expected.validate(current: originalSetup ?? NativeCorrectionSetup.current(display: display))
    }

    func verifyProfile(_ data: Data) throws {
        guard let embedded = try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: linear.count),
              embedded.matches(linear, tolerance: Self.tolerance) else {
            throw ArgumentError.invalid("The generated ICC does not contain the linear curves used for profiling.")
        }
    }

    func verify() throws { try verifyTable(linear) }

    func measure<T>(patch: NativeDisplayPatch, readGray: () async throws -> NativeMeterReading,
                    _ read: () async throws -> T) async throws -> T {
        try await measure(gray: { table in
            try patch.refreshColorSpace()
            return try await patch.measure(rgb: SIMD3(repeating: 0.5)) {
                try verifyTable(table)
                return try await readGray().photometricY
            }
        }, read)
    }

    // Readback alone cannot establish that the display responds to the video curves.
    // The three probe exposures are never included in the requested chart or sample.
    func measure<T>(gray: (MonitorGammaTable) async throws -> Double,
                    _ read: () async throws -> T) async throws -> T {
        func probe(_ table: MonitorGammaTable) async throws -> Double {
            try Task.checkCancellation()
            try await apply(table)
            try Task.checkCancellation()
            try verifyTable(table)
            let y = try await gray(table)
            try Task.checkCancellation()
            try verifyTable(table)
            return y
        }
        try Task.checkCancellation()
        let result: T
        do {
            let baseline = try await probe(linear)
            let dimmed = try await probe(linear.scaled(by: 0.8))
            let restored = try await probe(linear)
            if let failure = try NativeDisplayGamma.opticalCheckFailure(baseline: baseline, attenuated: dimmed, restored: restored) {
                throw ArgumentError.invalid("Curve bypass could not be confirmed. " + failure)
            }
            try Task.checkCancellation()
            result = try await read()
            try verify()
        } catch let failure {
            try await restore()
            throw failure
        }
        try await restore()
        try Task.checkCancellation()
        return result
    }

    static func prepare(display: CGDirectDisplayID, directory: URL) throws -> Self {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              let hash = NativeProfileAssignment.fingerprint(display: display) else {
            throw ArgumentError.invalid("Cannot identify the display and profile for curve bypass.")
        }
        let starting = try NativeColorSyncCalibration.assignment(for: uuid)
        let original = try NativeDisplayGamma.read(display)
        let linear = try MonitorGammaTable.identity(count: original.count)
        try NativeDisplayGamma.validateForWriting(original)

        // Always open the journaled XDR controller, even when the current curves
        // look linear. They might belong to an interrupted temporary assignment.
        if NativeProfileAssignment.usesColorSyncGamma(display) {
            let control = try NativeColorSyncCalibration(display: display, original: original, directory: directory)
            let setup = try NativeCorrectionSetup.current(display: display)
            var expected = original
            func verify(_ table: MonitorGammaTable) throws {
                try control.verifyCurrentAssignment()
                try requireMatch(NativeDisplayGamma.read(display), table)
            }
            return Self(linear: linear, apply: { table in
                try verify(expected)
                if !expected.matches(table, tolerance: tolerance) {
                    try await control.apply(table)
                    expected = table
                }
            }, verifyTable: verify, restore: { try await control.restore() }, originalSetup: setup)
        }

        func verifyOriginalProfile() throws {
            guard CGDisplayIsOnline(display) != 0,
                  let current = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
                  CFEqual(current, uuid),
                  NativeProfileAssignment.fingerprint(display: display) == hash else {
                throw ArgumentError.invalid("The display or profile changed during the reading.")
            }
            let assignment = try NativeColorSyncCalibration.assignment(for: uuid)
            guard assignment.slot == starting.slot, assignment.url == starting.url else {
                throw ArgumentError.invalid("The display preset or profile assignment changed during the reading.")
            }
        }
        let backup = directory.appendingPathComponent("original-gamma.json")
        try JSONEncoder().encode(original).write(to: backup, options: .atomic)
        return coreGraphics(original: original, linear: linear, backup: backup, checkProfile: verifyOriginalProfile,
                            read: { try NativeDisplayGamma.read(display) },
                            write: { try NativeDisplayGamma.write($0, display: display) })
    }

    private static func requireMatch(_ current: MonitorGammaTable, _ expected: MonitorGammaTable) throws {
        guard current.matches(expected, tolerance: tolerance) else {
            throw ArgumentError.invalid("macOS could not confirm the requested display curves. No reading was saved.")
        }
    }

    // Only accept a rounded write if a single hardware precision explains every
    // sample in all three channels. A small arbitrary change is not a rounding pattern.
    private static func matchesWrite(_ actual: MonitorGammaTable, requested: MonitorGammaTable) -> Bool {
        if actual.matches(requested, tolerance: tolerance) { return true }
        guard actual.count == requested.count else { return false }
        return (8...12).contains { bits in
            let steps = Float((1 << bits) - 1)
            return zip(actual.channels, requested.channels).allSatisfy { observed, target in
                zip(observed, target).allSatisfy { sample, value in
                    let rounded = (value * steps).rounded() / steps
                    return abs(sample - rounded) <= 1.0 / 65535
                }
            }
        }
    }

    static func coreGraphics(original: MonitorGammaTable, linear: MonitorGammaTable, backup: URL,
                             checkProfile: @escaping () throws -> Void,
                             read: @escaping () throws -> MonitorGammaTable,
                             write: @escaping (MonitorGammaTable) throws -> Void) -> Self {
        var requested = original
        var observed = original
        var pending: MonitorGammaTable?
        var changed = false

        func verify(_ table: MonitorGammaTable) throws {
            try checkProfile()
            try requireMatch(requested, table)
            try requireMatch(read(), observed)
        }
        return Self(linear: linear, apply: { table in
            try verify(requested)
            if requested.matches(table, tolerance: tolerance) { return }
            // A driver can accept a write and then fail its readback.
            pending = table
            try write(table)
            try checkProfile()
            let actual = try read()
            guard matchesWrite(actual, requested: table) else {
                throw ArgumentError.invalid("macOS could not confirm the requested display curves. No reading was saved.")
            }
            requested = table
            observed = actual
            changed = true
            pending = nil
        }, verifyTable: verify, restore: {
            guard changed || pending != nil else { return }
            do {
                try checkProfile()
                let current = try read()
                if current.matches(original, tolerance: tolerance) { return }
                // After a confirmed write only its captured readback establishes
                // ownership. Never apply a wider tolerance to a later change.
                let owned = changed && current.matches(observed, tolerance: tolerance)
                guard owned || pending.map({ matchesWrite(current, requested: $0) }) == true else {
                    throw ArgumentError.invalid("The calibration changed externally. The new curves were left in place.")
                }
                try write(original)
                try checkProfile()
                try requireMatch(read(), original)
            } catch {
                throw NativeDisplayRestoreError(message: "Could not confirm calibration restoration. The original curves are saved at \(backup.path). \(error.localizedDescription)")
            }
        })
    }
}
