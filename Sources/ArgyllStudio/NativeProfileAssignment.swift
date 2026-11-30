import AppKit
import ArgyllCore
import ColorSync
import CoreGraphics
import CryptoKit

@MainActor
enum NativeProfileAssignment {
    static func identifier(display: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }

    static func display(for uuid: String) throws -> CGDirectDisplayID {
        guard let screen = NSScreen.screens.first(where: { identifier(display: NativeDisplayPatch.id(of: $0)) == uuid }) else {
            throw ArgumentError.invalid("The profiled display is disconnected.")
        }
        return NativeDisplayPatch.id(of: screen)
    }

    static func install(_ source: URL, display: CGDirectDisplayID, report: NativeMonitorReport?) async throws {
        let data = try Data(contentsOf: source)
        guard data.count >= 128, data[12..<20].elementsEqual("mntrRGB ".utf8) else {
            throw ArgumentError.invalid("Choose an RGB monitor ICC profile.")
        }
        try NativeMonitorProfile.verify(data)
        let gamma = try transferTable(in: data)
        let useColorSyncGamma = NSScreen.screens.contains {
            NativeDisplayPatch.id(of: $0) == display && $0.localizedName == "Studio Display XDR"
        }
        if let report, report.calibrated, gamma == nil {
            throw ArgumentError.invalid("The calibrated ICC profile is missing its embedded gamma table.")
        }
        if activeProfile(display) == data {
            if let gamma {
                if useColorSyncGamma { try confirmColorSyncGamma(gamma, display: display) }
                else { try applySafely(gamma, display: display) }
            }
            return
        }
        if let report { try verifyDisplayPreset(report, display: display) }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else {
            throw ArgumentError.invalid("The display is unavailable in ColorSync.")
        }
        let displayClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let defaultKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let customsKey = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let factoriesKey = kColorSyncFactoryProfiles.takeUnretainedValue() as String
        guard let device = ColorSyncDeviceCopyDeviceInfo(displayClass, uuid)?.takeRetainedValue() as? [String: Any] else {
            throw ArgumentError.invalid("ColorSync has no profile record for this display.")
        }
        let profiles = device[factoriesKey] as? [String: Any]
        let profileID = profiles?[defaultKey] as? String ?? defaultKey
        let custom = device[customsKey] as? [String: Any]
        let previousValue = custom?[profileID]
        let profileURLKey = kColorSyncDeviceProfileURL.takeUnretainedValue() as String
        let previous = previousValue as? URL ?? (previousValue as? [String: Any])?[profileURLKey] as? URL
        guard previousValue == nil || previousValue is NSNull || previous != nil else {
            throw ArgumentError.invalid("ColorSync’s prior profile assignment could not be read for rollback.")
        }
        let previousProfile = activeProfile(display)
        let previousTable = try? NativeDisplayGamma.read(display)
        let destination = try libraryProfileURL(prefix: "Monitor")
        try data.write(to: destination, options: .atomic)

        do {
            guard ColorSyncDeviceSetCustomProfiles(displayClass, uuid, [profileID: destination] as CFDictionary) else {
                throw ArgumentError.invalid("ColorSync declined the profile assignment.")
            }
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                if activeProfile(display) == data { break }
            }
            guard activeProfile(display) == data else {
                throw ArgumentError.invalid("ColorSync did not activate the profile for this display preset.")
            }
            if let gamma {
                if useColorSyncGamma { try confirmColorSyncGamma(gamma, display: display) }
                else { try NativeDisplayGamma.apply(gamma, display: display) }
            }
        } catch let failure {
            let restored = ColorSyncDeviceSetCustomProfiles(displayClass, uuid, [profileID: previous as Any? ?? NSNull()] as CFDictionary)
            if restored {
                // Finish rollback even when the installation task was cancelled.
                for _ in 0..<12 where activeProfile(display) != previousProfile {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { continuation.resume() }
                    }
                }
                guard activeProfile(display) == previousProfile else {
                    throw NativeDisplayRestoreError(message: "ColorSync did not reactivate the previous profile after rollback.")
                }
                do {
                    if useColorSyncGamma {
                        let systemTable = try previousProfile.flatMap { try transferTable(in: $0) }
                        if let table = systemTable ?? previousTable {
                            try confirmColorSyncGamma(table, display: display)
                        }
                    } else if let previousTable {
                        try NativeDisplayGamma.apply(previousTable, display: display)
                    }
                } catch {
                    throw NativeDisplayRestoreError(message: "Could not restore the previous gamma table. \(error.localizedDescription)")
                }
                try? FileManager.default.removeItem(at: destination)
            } else {
                throw NativeDisplayRestoreError(message: "Could not restore the previous ColorSync assignment. \(failure.localizedDescription)")
            }
            throw failure
        }
    }

    static func libraryProfileURL(prefix: String) throws -> URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let folder = library.appendingPathComponent("ColorSync/Profiles/Argyll Studio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(prefix)-\(UUID().uuidString).icc")
    }

    static func confirmColorSyncGamma(_ table: MonitorGammaTable, display: CGDirectDisplayID) throws {
        func matches() -> Bool {
            (try? NativeDisplayGamma.read(display).matches(table, tolerance: 0.0001)) == true
        }
        if matches() { return }
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count == 1 {
            CGDisplayRestoreColorSyncSettings()
        }
        for _ in 0..<12 {
            if matches() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ArgumentError.invalid("macOS did not load the assigned ICC’s calibration curves.")
    }

    static func verifyInstalled(_ source: URL, display: CGDirectDisplayID) throws {
        let data = try Data(contentsOf: source)
        guard activeProfile(display) == data else {
            throw ArgumentError.invalid("This ICC profile is not active on the selected display.")
        }
        if let table = try transferTable(in: data), try !NativeDisplayGamma.read(display).matches(table) {
            throw ArgumentError.invalid("The active profile’s calibration curves do not match the display’s current gamma table.")
        }
    }

    static func restoreInstalledCurves(display: CGDirectDisplayID) throws {
        guard let data = activeProfile(display), let table = try transferTable(in: data) else {
            throw ArgumentError.invalid("The active display profile does not contain calibration curves.")
        }
        try applySafely(table, display: display)
    }

    static func loadCurves(from source: URL, display: CGDirectDisplayID) throws {
        guard let table = try transferTable(in: Data(contentsOf: source)) else {
            throw ArgumentError.invalid("This profile does not contain calibration curves.")
        }
        try applySafely(table, display: display)
    }

    private static func applySafely(_ table: MonitorGammaTable, display: CGDirectDisplayID) throws {
        let previous = try NativeDisplayGamma.read(display)
        do { try NativeDisplayGamma.apply(table, display: display) }
        catch let failure {
            try NativeDisplayGamma.apply(previous, display: display)
            throw failure
        }
    }

    static func transferTable(in data: Data) throws -> MonitorGammaTable? {
        guard let profile = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue() else {
            throw ArgumentError.invalid("ColorSync could not read the ICC profile.")
        }
        var count = 0
        guard let result = ColorSyncProfileCreateDisplayTransferTablesFromVCGT(profile, &count)?.takeRetainedValue() as Data? else { return nil }
        let size = MemoryLayout<Float>.size
        guard (2...65_535).contains(count), result.count == size * count * 3 else {
            throw ArgumentError.invalid("The ICC profile’s calibration table is malformed.")
        }
        let channels = result.withUnsafeBytes { buffer in
            (0..<3).map { channel in
                (0..<count).map { buffer.loadUnaligned(fromByteOffset: (channel * count + $0) * size, as: Float.self) }
            }
        }
        return try MonitorGammaTable(channels: channels)
    }

    static func activeProfile(_ display: CGDirectDisplayID) -> Data? {
        guard let profile = ColorSyncProfileCreateWithDisplayID(display)?.takeRetainedValue() else { return nil }
        return ColorSyncProfileCopyData(profile, nil)?.takeRetainedValue() as Data?
    }

    static func fingerprint(display: CGDirectDisplayID) -> String? {
        activeProfile(display).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    static func verifyDisplayPreset(_ report: NativeMonitorReport, display: CGDirectDisplayID) throws {
        if let original = report.startingProfileHash, fingerprint(display: display) != original {
            throw ArgumentError.invalid("The active display preset or profile has changed since this chart was measured.")
        }
    }
}
