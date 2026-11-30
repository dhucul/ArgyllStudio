import ArgyllCore
import ColorSync
import CoreGraphics
import Foundation

/// Keeps temporary XDR calibration curves under ColorSync ownership across process exit.
@MainActor
final class NativeColorSyncCalibration {
    private let display: CGDirectDisplayID
    private let uuid: CFUUID
    private let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
    private let slot: String
    private let originalURL: URL?
    private let originalProfile: Data
    private let originalTable: MonitorGammaTable
    private let folder: URL
    private var temporaryProfiles: Set<Data> = []

    init(display: CGDirectDisplayID, original: MonitorGammaTable, directory: URL) throws {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              let profile = NativeProfileAssignment.activeProfile(display),
              let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any] else {
            throw ArgumentError.invalid("ColorSync could not read the starting display profile.")
        }
        let factoryKey = kColorSyncFactoryProfiles.takeUnretainedValue() as String
        let customKey = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let defaultKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let urlKey = kColorSyncDeviceProfileURL.takeUnretainedValue() as String
        let slot = (info[factoryKey] as? [String: Any])?[defaultKey] as? String ?? defaultKey
        let stored = (info[customKey] as? [String: Any])?[slot]
        let url = stored as? URL ?? (stored as? [String: Any])?[urlKey] as? URL
        guard stored == nil || stored is NSNull || url != nil else {
            throw ArgumentError.invalid("ColorSync could not read the original profile assignment for this preset.")
        }
        let systemTable = try NativeProfileAssignment.transferTable(in: profile) ?? MonitorGammaTable.identity(count: original.count)
        guard original.matches(systemTable, tolerance: 0.0001) else {
            throw ArgumentError.invalid("Reload the installed profile’s calibration before starting an XDR calibration.")
        }
        self.display = display
        self.uuid = uuid
        self.slot = slot
        originalURL = url
        originalProfile = profile
        originalTable = original
        folder = directory.appendingPathComponent(".Temporary ColorSync Calibration-\(UUID().uuidString)", isDirectory: true)
    }

    func apply(_ table: MonitorGammaTable) throws {
        try confirmDisplay()
        guard ownsActiveProfile() else {
            throw ArgumentError.invalid("The XDR display profile changed during calibration.")
        }
        let data = try NativeMonitorProfile.replacingCalibration(in: originalProfile, with: table)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(UUID().uuidString).icc")
        try data.write(to: url, options: .atomic)
        guard setProfile(url) else {
            throw ArgumentError.invalid("ColorSync declined the temporary calibration profile.")
        }
        temporaryProfiles.insert(data)
        try confirmProfile(data, table: table)
    }

    func restore() throws {
        guard !temporaryProfiles.isEmpty else { return }
        try confirmDisplay()
        guard ownsActiveProfile() else {
            throw ArgumentError.invalid("The XDR display profile was changed outside the calibration session.")
        }
        guard setProfile(originalURL) else {
            throw ArgumentError.invalid("ColorSync could not restore the original profile assignment.")
        }
        try confirmProfile(originalProfile, table: originalTable)
        temporaryProfiles.removeAll()
        try? FileManager.default.removeItem(at: folder)
    }

    func activatePermanent(_ url: URL, table: MonitorGammaTable) throws -> Data {
        try confirmDisplay()
        guard ownsActiveProfile() else {
            throw ArgumentError.invalid("The active display profile changed before the final assignment.")
        }
        let profile = try NativeMonitorProfile.replacingCalibration(in: originalProfile, with: table)
        guard temporaryProfiles.contains(profile) else {
            throw ArgumentError.invalid("The final display profile does not match a measured trial.")
        }
        try profile.write(to: url, options: .atomic)
        guard setProfile(url) else { throw ArgumentError.invalid("ColorSync declined the final profile.") }
        try confirmProfile(profile, table: table)
        return profile
    }

    func finishPermanent(_ url: URL, profile: Data, table: MonitorGammaTable) throws {
        try confirmDisplay()
        try confirmProfile(profile, table: table)
        let customKey = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let urlKey = kColorSyncDeviceProfileURL.takeUnretainedValue() as String
        let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any]
        let value = (info?[customKey] as? [String: Any])?[slot]
        let assigned = value as? URL ?? (value as? [String: Any])?[urlKey] as? URL
        guard assigned?.standardizedFileURL == url.standardizedFileURL else {
            throw ArgumentError.invalid("ColorSync did not keep the final library profile assigned.")
        }
        temporaryProfiles.removeAll()
        try? FileManager.default.removeItem(at: folder)
    }

    private func ownsActiveProfile() -> Bool {
        guard let active = NativeProfileAssignment.activeProfile(display) else { return false }
        return active == originalProfile || temporaryProfiles.contains(active)
    }

    private func confirmDisplay() throws {
        guard CGDisplayIsOnline(display) != 0,
              let current = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              CFEqual(current, uuid) else {
            throw ArgumentError.invalid("The selected XDR display disconnected.")
        }
    }

    private func setProfile(_ url: URL?) -> Bool {
        ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, [slot: (url as Any?) ?? NSNull()] as CFDictionary)
    }

    private func confirmProfile(_ profile: Data, table: MonitorGammaTable) throws {
        for _ in 0..<12 {
            if NativeProfileAssignment.activeProfile(display) == profile { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard NativeProfileAssignment.activeProfile(display) == profile else {
            throw ArgumentError.invalid("ColorSync did not confirm the XDR profile assignment.")
        }
        try NativeProfileAssignment.confirmColorSyncGamma(table, display: display)
    }
}
