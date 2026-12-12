import CoreGraphics
import Foundation
import ArgyllCore

enum NativeDisplayGamma {
    struct Rejected: LocalizedError {
        let status: CGError
        var errorDescription: String? { "macOS rejected the display gamma table (Core Graphics \(status.rawValue))." }
    }

    static func opticalCheckFailure(baseline: Double, attenuated: Double, restored: Double) throws -> String? {
        guard baseline.isFinite, baseline > 1, attenuated.isFinite, attenuated > 0,
              restored.isFinite, abs(restored - baseline) <= 0.08 * baseline else {
            throw ArgumentError.invalid("The gray patch was too dim or unstable during the gamma check. Keep the meter and display settings fixed.")
        }
        return attenuated <= 0.92 * min(baseline, restored) ? nil
            : "macOS read back the requested gamma change, but the meter detected no corresponding luminance change."
    }

    static func read(_ display: CGDirectDisplayID) throws -> MonitorGammaTable {
        let capacity = CGDisplayGammaTableCapacity(display)
        guard (2...65_535).contains(capacity) else {
            throw ArgumentError.invalid("macOS does not expose writable calibration curves for this display.")
        }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity)), green = red, blue = red
        var count: UInt32 = 0
        let result = CGGetDisplayTransferByTable(display, capacity, &red, &green, &blue, &count)
        guard result == .success, (2...capacity).contains(count) else {
            throw ArgumentError.invalid("Could not read the display’s current gamma table (Core Graphics \(result.rawValue)).")
        }
        let table = try MonitorGammaTable(channels: [red, green, blue].map { Array($0.prefix(Int(count))) })
        try validate(table)
        return table
    }

    // Callers must verify the readback. Curve bypass also retains the returned
    // hardware values to distinguish driver rounding from later changes.
    static func write(_ table: MonitorGammaTable, display: CGDirectDisplayID) throws {
        try validateForWriting(table)
        let result = CGSetDisplayTransferByTable(display, UInt32(table.count), table.channels[0], table.channels[1], table.channels[2])
        guard result == .success else {
            throw Rejected(status: result)
        }
    }

    @discardableResult
    static func apply(_ table: MonitorGammaTable, display: CGDirectDisplayID) throws -> MonitorGammaTable {
        try write(table, display: display)
        let observed = try read(display)
        guard observed.matches(table) else {
            throw ArgumentError.invalid("The display’s gamma table could not be verified after writing.")
        }
        return observed
    }

    // A failed readback is ambiguous. Only restore over our own confirmed or
    // pending write, never over an unrelated change made by another application.
    @MainActor static func needsRestore(current: MonitorGammaTable, original: MonitorGammaTable,
                             confirmed: MonitorGammaTable?, pending: MonitorGammaTable?) throws -> Bool {
        if current.matches(original, tolerance: DirectCurveBypass.tolerance) { return false }
        guard confirmed.map({ current.matches($0, tolerance: DirectCurveBypass.tolerance) }) == true
                || pending.map({ DirectCurveBypass.matchesWrite(current, requested: $0) }) == true else {
            throw ArgumentError.invalid("Display curves changed externally. The new curves were left in place.")
        }
        return true
    }

    static func validateForWriting(_ table: MonitorGammaTable) throws {
        try validate(table)
        guard table.channels.allSatisfy({ channel in zip(channel, channel.dropFirst()).allSatisfy { $0 <= $1 } }) else {
            throw ArgumentError.invalid("The display gamma table has a decreasing channel.")
        }
    }

    private static func validate(_ table: MonitorGammaTable) throws {
        guard table.channels.allSatisfy({ ($0.last ?? 0) > 0 }) else {
            throw ArgumentError.invalid("The display gamma table has a zero value at the white endpoint.")
        }
    }

}
