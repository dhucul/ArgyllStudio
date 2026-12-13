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
        let (data, gamma) = try validatedProfile(at: source, calibrated: report?.calibrated == true, report: report,
                                                       formulaSampleCount: NativeDisplayGamma.read(display).count)
        let useColorSyncGamma = usesColorSyncGamma(display)
        if let report { try verifyDisplayPreset(report, display: display, allowedProfileHash: fingerprint(data)) }
        if activeProfile(display) == data {
            if let gamma {
                if useColorSyncGamma { try await confirmColorSyncGamma(gamma, display: display) }
                else { try await applySafely(gamma, display: display) }
            }
            return
        }
        if useColorSyncGamma {
            let original = try NativeDisplayGamma.read(display)
            let table = try gamma ?? MonitorGammaTable.identity(count: original.count)
            let control = try NativeColorSyncCalibration(display: display, original: original)
            try await control.install(profile: data, table: table, prefix: "Monitor")
            return
        }
        try await installWithCoreGraphics(data, gamma: gamma, display: display)
    }

    static func validatedProfile(at source: URL, calibrated: Bool, report: NativeMonitorReport? = nil,
                                 formulaSampleCount: @autoclosure () throws -> Int) throws -> (Data, MonitorGammaTable?) {
        let data = try Data(contentsOf: source)
        try report?.validateProfileData(data)
        guard data.count >= 128, data[12..<20].elementsEqual("mntrRGB ".utf8) else {
            throw ArgumentError.invalid("Choose an RGB monitor ICC profile.")
        }
        try NativeMonitorProfile.verify(data)
        let gamma = try transferTable(in: data, formulaSampleCount: formulaSampleCount())
        if let gamma { try NativeDisplayGamma.validateForWriting(gamma) }
        if calibrated, gamma == nil {
            throw ArgumentError.invalid("The calibrated ICC profile is missing its embedded gamma table.")
        }
        return (data, gamma)
    }

    static func usesColorSyncGamma(_ display: CGDirectDisplayID) -> Bool {
        NSScreen.screens.contains {
            NativeDisplayPatch.id(of: $0) == display && $0.localizedName == "Studio Display XDR"
        }
    }

    private static func installWithCoreGraphics(_ data: Data, gamma: MonitorGammaTable?, display: CGDirectDisplayID) async throws {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else {
            throw ArgumentError.invalid("The display is unavailable in ColorSync.")
        }
        let displayClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let initial = try NativeColorSyncCalibration.assignment(for: uuid)
        let profileID = initial.slot
        let previous = initial.url
        guard let previousProfile = activeProfile(display) else {
            throw ArgumentError.invalid("ColorSync could not read the starting profile for rollback.")
        }

        func ownsAssignment(_ expected: URL?) throws -> Bool {
            let current = try NativeColorSyncCalibration.assignment(for: uuid)
            return current.slot == profileID && current.url?.standardizedFileURL == expected?.standardizedFileURL
        }

        let previousTable: MonitorGammaTable?
        if gamma != nil {
            let table = try NativeDisplayGamma.read(display)
            try NativeDisplayGamma.validateForWriting(table)
            previousTable = table
        } else {
            previousTable = try? NativeDisplayGamma.read(display)
        }
        let destination = try libraryProfileURL(prefix: "Monitor")
        try data.write(to: destination, options: .atomic)

        guard ColorSyncDeviceSetCustomProfiles(displayClass, uuid, [profileID: destination] as CFDictionary) else {
            try? FileManager.default.removeItem(at: destination)
            throw ArgumentError.invalid("ColorSync declined the profile assignment.")
        }
        do {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                if activeProfile(display) == data { break }
            }
            guard try ownsAssignment(destination), activeProfile(display) == data else {
                throw ArgumentError.invalid("ColorSync did not activate the profile for this display preset.")
            }
            if let gamma { try NativeDisplayGamma.apply(gamma, display: display) }
        } catch let failure {
            let stillOwned: Bool
            do { stillOwned = try ownsAssignment(destination) }
            catch { throw NativeDisplayRestoreError(message: "Could not verify the assignment for rollback. \(error.localizedDescription)") }
            guard stillOwned else {
                throw ArgumentError.invalid("The display assignment changed during installation. The current selection was preserved.")
            }
            let restored = ColorSyncDeviceSetCustomProfiles(displayClass, uuid, [profileID: previous as Any? ?? NSNull()] as CFDictionary)
            if restored {
                // Finish rollback even when the installation task was cancelled.
                for _ in 0..<12 where activeProfile(display) != previousProfile {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { continuation.resume() }
                    }
                }
                guard (try? ownsAssignment(previous)) == true, activeProfile(display) == previousProfile else {
                    throw NativeDisplayRestoreError(message: "ColorSync did not reactivate the previous profile after rollback.")
                }
                do {
                    if let previousTable {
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

    static func confirmColorSyncGamma(_ table: MonitorGammaTable, display: CGDirectDisplayID) async throws {
        func matches() -> Bool {
            (try? NativeDisplayGamma.read(display).matches(table, tolerance: 0.0001)) == true
        }
        if matches() { return }
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count == 1 {
            CGDisplayRestoreColorSyncSettings()
        }
        if await NativeColorSyncCalibration.pollUntilReady(wait: NativeColorSyncCalibration.waitForColorSync,
                                                          ready: matches) { return }
        throw ArgumentError.invalid("macOS did not load the assigned ICC’s calibration curves.")
    }

    static func verifyInstalled(_ source: URL, display: CGDirectDisplayID, report: NativeMonitorReport? = nil) throws {
        let data = try Data(contentsOf: source)
        try report?.validateProfileData(data)
        guard activeProfile(display) == data else {
            throw ArgumentError.invalid("This ICC profile is not active on the selected display.")
        }
        if let table = try transferTable(in: data, formulaSampleCount: NativeDisplayGamma.read(display).count),
           try !NativeDisplayGamma.read(display).matches(table) {
            throw ArgumentError.invalid("The active profile’s calibration curves do not match the display’s current gamma table.")
        }
    }

    static func restoreInstalledCurves(display: CGDirectDisplayID) async throws {
        guard let data = activeProfile(display),
              let table = try transferTable(in: data, formulaSampleCount: NativeDisplayGamma.read(display).count) else {
            throw ArgumentError.invalid("The active display profile does not contain calibration curves.")
        }
        if usesColorSyncGamma(display) {
            try NativeDisplayGamma.validateForWriting(table)
            let setup = try NativeCorrectionSetup.current(display: display)
            do { try await confirmColorSyncGamma(table, display: display) }
            catch {
                try Task.checkCancellation()
                try setup.validate(current: NativeCorrectionSetup.current(display: display))
                guard activeProfile(display) == data else {
                    throw ArgumentError.invalid("The active display profile changed while reloading its curves.")
                }
                let control = try NativeColorSyncCalibration(display: display, original: table)
                try await control.install(profile: data, table: table, prefix: "Monitor-Reloaded")
            }
        } else {
            try await applySafely(table, display: display)
        }
    }

    static func loadCurves(from source: URL, display: CGDirectDisplayID, report: NativeMonitorReport?) async throws {
        let data = try Data(contentsOf: source)
        if let report {
            try report.validateProfileData(data)
            try verifyDisplayPreset(report, display: display, allowedProfileHash: fingerprint(data))
        }
        guard let table = try transferTable(in: data, formulaSampleCount: NativeDisplayGamma.read(display).count) else {
            throw ArgumentError.invalid("This profile does not contain calibration curves.")
        }
        if usesColorSyncGamma(display), activeProfile(display) == data {
            try await restoreInstalledCurves(display: display)
        } else {
            try await applySafely(table, display: display)
        }
    }

    static func applySafely(_ table: MonitorGammaTable, display: CGDirectDisplayID, receipt: URL? = nil) async throws {
        try NativeDisplayGamma.validateForWriting(table)
        let previous = try NativeDisplayGamma.read(display)
        if usesColorSyncGamma(display) {
            guard let current = activeProfile(display) else { throw ArgumentError.invalid("ColorSync could not read the active display profile.") }
            let data = try NativeMonitorProfile.replacingCalibration(in: current, with: table)
            let control = try NativeColorSyncCalibration(display: display, original: previous)
            if let receipt {
                let text = (try? String(contentsOf: receipt, encoding: .utf8)) ?? ""
                var hashes = Set(text.split(whereSeparator: \.isNewline).map(String.init))
                hashes.insert(fingerprint(data))
                try Data(hashes.sorted().joined(separator: "\n").utf8).write(to: receipt, options: .atomic)
            }
            try await control.install(profile: data, table: table, prefix: "Monitor-Curves")
            return
        }
        try NativeDisplayGamma.validateForWriting(previous)
        do { try NativeDisplayGamma.apply(table, display: display) }
        catch let failure {
            do {
                let current = try NativeDisplayGamma.read(display)
                if try NativeDisplayGamma.needsRestore(current: current, original: previous, confirmed: nil, pending: table) {
                    try NativeDisplayGamma.apply(previous, display: display)
                }
            }
            catch { throw NativeDisplayRestoreError(message: "Could not restore the previous gamma table. \(error.localizedDescription)") }
            throw failure
        }
    }

    // Only formula tags need a sample grid. Leave embedded tables intact and avoid
    // querying the display for profiles that do not contain calibration curves.
    static func transferTable(in data: Data, formulaSampleCount: @autoclosure () throws -> Int) throws -> MonitorGammaTable? {
        guard let profile = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue() else {
            throw ArgumentError.invalid("ColorSync could not read the ICC profile.")
        }
        var count = 0
        guard let result = ColorSyncProfileCreateDisplayTransferTablesFromVCGT(profile, &count)?.takeRetainedValue() as Data? else {
            guard let tag = ColorSyncProfileCopyTag(profile, "vcgt" as CFString)?.takeRetainedValue() as Data? else {
                return nil
            }
            // Factory XDR profiles can encode vcgt as three formulas instead of sampled tables.
            // ColorSync's table API returns nil for this valid representation.
            guard tag.count == 48, tag.prefix(12).elementsEqual([0x76, 0x63, 0x67, 0x74, 0, 0, 0, 0, 0, 0, 0, 1]) else {
                throw ArgumentError.invalid("The ICC profile’s calibration table could not be decoded.")
            }
            return try formulaTable(profile, count: formulaSampleCount())
        }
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

    private static func formulaTable(_ profile: ColorSyncProfile, count: Int) throws -> MonitorGammaTable {
        var rMin: Float = 0, rMax: Float = 0, rGamma: Float = 0
        var gMin: Float = 0, gMax: Float = 0, gGamma: Float = 0
        var bMin: Float = 0, bMax: Float = 0, bGamma: Float = 0
        guard (2...65_535).contains(count),
              ColorSyncProfileGetDisplayTransferFormulaFromVCGT(profile, &rMin, &rMax, &rGamma,
                                                               &gMin, &gMax, &gGamma,
                                                               &bMin, &bMax, &bGamma) else {
            throw ArgumentError.invalid("ColorSync could not read the ICC display calibration formula.")
        }
        func channel(_ low: Float, _ high: Float, _ gamma: Float) throws -> [Float] {
            guard low >= 0, low < high, high <= 1, gamma.isFinite, gamma > 0 else {
                throw ArgumentError.invalid("The ICC display calibration formula has an invalid range or exponent.")
            }
            return (0..<count).map { index in
                let x = Double(index) / Double(count - 1)
                return Float(Double(low) + (Double(high) - Double(low)) * pow(x, Double(gamma)))
            }
        }
        return try MonitorGammaTable(channels: [channel(rMin, rMax, rGamma), channel(gMin, gMax, gGamma),
                                                channel(bMin, bMax, bGamma)])
    }

    static func activeProfile(_ display: CGDirectDisplayID) -> Data? {
        guard let profile = ColorSyncProfileCreateWithDisplayID(display)?.takeRetainedValue() else { return nil }
        return ColorSyncProfileCopyData(profile, nil)?.takeRetainedValue() as Data?
    }

    static func fingerprint(display: CGDirectDisplayID) -> String? {
        activeProfile(display).map(fingerprint)
    }

    nonisolated static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verifyDisplayPreset(_ report: NativeMonitorReport, display: CGDirectDisplayID,
                                   allowedProfileHash: String? = nil) throws {
        guard identifier(display: display) == report.displayUUID else {
            throw ArgumentError.invalid("The selected display differs from the measured display.")
        }
        let preset = try NativeColorSyncCalibration.presetIdentifier(display: display)
        try validatePreset(report, currentPreset: preset, activeHash: fingerprint(display: display),
                           allowedProfileHash: allowedProfileHash)
    }

    static func validatePreset(_ report: NativeMonitorReport, currentPreset: String, activeHash: String?,
                               allowedProfileHash: String? = nil) throws {
        guard let original = report.startingProfileHash, let activeHash else {
            throw ArgumentError.invalid("The starting or active display profile could not be verified. Remeasure the display before applying calibration.")
        }
        if let preset = report.startingPresetID, !preset.hasPrefix("active-profile:"), preset != currentPreset {
            throw ArgumentError.invalid("The selected display preset differs from the measured preset.")
        }
        guard activeHash == original || activeHash == allowedProfileHash else {
            throw ArgumentError.invalid("The active display preset or profile has changed since this chart was measured.")
        }
    }
}
