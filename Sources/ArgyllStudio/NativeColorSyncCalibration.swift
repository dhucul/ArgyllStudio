import ArgyllCore
import ColorSync
import CoreGraphics
import Foundation

/// The journal survives a crash or force-quit during a temporary ColorSync assignment.
@MainActor
final class NativeColorSyncCalibration {
    struct Recovery: Codable {
        enum Action: Equatable { case restore, confirmRestored, discard, waitForPreset }
        let displayUUID: String
        let slot: String
        let originalURL: URL?
        let originalHash: String
        let originalTable: MonitorGammaTable
        let temporaryFolder: URL
        var assignedTrials: [URL] = []

        func owns(_ url: URL?) -> Bool {
            guard let url else { return false }
            return assignedTrials.contains { $0.standardizedFileURL == url.standardizedFileURL }
        }

        func matchesFinal(slot currentSlot: String, url: URL?, expected: URL) -> Bool {
            currentSlot == slot && assignedTrials.last?.standardizedFileURL == expected.standardizedFileURL &&
                url?.standardizedFileURL == expected.standardizedFileURL
        }

        func action(slot currentSlot: String, url: URL?) -> Action {
            guard currentSlot == slot else { return .waitForPreset }
            if owns(url) { return .restore }
            if url?.standardizedFileURL == originalURL?.standardizedFileURL {
                return .confirmRestored
            }
            return .discard
        }
    }

    private static let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
    private let display: CGDirectDisplayID
    private let uuid: CFUUID
    private let journal: URL
    private var baseProfile: Data
    private var trialProfileHash: String?
    private var recovery: Recovery

    static func requireNoPendingRecovery(at journal: URL) throws {
        guard !FileManager.default.fileExists(atPath: journal.path) else {
            throw ArgumentError.invalid("An interrupted ColorSync session is pending for this display. Select the original preset and refresh devices to recover it before changing calibration.")
        }
    }

    init(display: CGDirectDisplayID, original: MonitorGammaTable, directory: URL? = nil) throws {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              let profile = NativeProfileAssignment.activeProfile(display) else {
            throw ArgumentError.invalid("ColorSync could not read the starting display profile.")
        }
        let name = CFUUIDCreateString(nil, uuid) as String
        let assignment = try Self.assignment(for: uuid)
        let root = try Self.recoveryRoot()
        let journal = root.appendingPathComponent(name).appendingPathExtension("json")
        try Self.requireNoPendingRecovery(at: journal)
        let systemTable = try NativeProfileAssignment.transferTable(in: profile, formulaSampleCount: original.count) ?? MonitorGammaTable.identity(count: original.count)
        guard original.matches(systemTable, tolerance: 0.0001) else {
            throw ArgumentError.invalid("Reload the installed profile’s calibration before starting an XDR calibration.")
        }
        self.display = display
        self.uuid = uuid
        self.journal = journal
        self.baseProfile = profile
        let folder = (directory ?? root).appendingPathComponent(".Temporary ColorSync Calibration-\(UUID().uuidString)", isDirectory: true)
        recovery = Recovery(displayUUID: name, slot: assignment.slot, originalURL: assignment.url,
                            originalHash: NativeProfileAssignment.fingerprint(profile), originalTable: original,
                            temporaryFolder: folder)
    }

    func applyBase(profile: Data, table: MonitorGammaTable) async throws {
        try await applyTemporary(profile, table: table)
        baseProfile = profile
    }

    func apply(_ table: MonitorGammaTable) async throws {
        if try NativeProfileAssignment.transferTable(in: baseProfile, formulaSampleCount: recovery.originalTable.count)?.channels == table.channels {
            try await applyTemporary(baseProfile, table: table)
        } else {
            try await applyTemporary(NativeMonitorProfile.replacingCalibration(in: baseProfile, with: table), table: table)
        }
    }

    private func applyTemporary(_ profile: Data, table: MonitorGammaTable) async throws {
        try FileManager.default.createDirectory(at: recovery.temporaryFolder, withIntermediateDirectories: true)
        try await assign(profile, table: table, to: recovery.temporaryFolder.appendingPathComponent("\(UUID().uuidString).icc"))
    }

    func activatePermanent(_ url: URL, table: MonitorGammaTable) async throws -> Data {
        guard let data = NativeProfileAssignment.activeProfile(display),
              let active = try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: recovery.originalTable.count),
              active.matches(table, tolerance: 0.0001) else {
            throw ArgumentError.invalid("The final calibration does not match an active ColorSync trial.")
        }
        try await assign(data, table: table, to: url)
        return data
    }

    func finishPermanent(_ url: URL, profile: Data, table: MonitorGammaTable) async throws {
        try confirmDisplay()
        try await Self.confirmProfile(NativeProfileAssignment.fingerprint(profile), table: table, display: display)
        try confirmDisplay()
        let current = try Self.assignment(for: uuid)
        guard recovery.matchesFinal(slot: current.slot, url: current.url, expected: url) else {
            throw ArgumentError.invalid("ColorSync did not keep the final library profile assigned.")
        }
        try Task.checkCancellation()
        try clearJournal(keeping: url)
    }

    func install(profile: Data, table: MonitorGammaTable, prefix: String) async throws {
        do {
            let url = try NativeProfileAssignment.libraryProfileURL(prefix: prefix)
            try await assign(profile, table: table, to: url)
            try await finishPermanent(url, profile: profile, table: table)
        } catch let failure {
            try await restore()
            throw failure
        }
    }

    func restore() async throws {
        guard !recovery.assignedTrials.isEmpty else { return }
        do {
            try confirmDisplay()
            let current = try Self.assignment(for: uuid)
            guard current.slot == recovery.slot else {
                throw ArgumentError.invalid("Select the display preset used for the interrupted session.")
            }
            if recovery.owns(current.url) {
                try await Self.restore(recovery, uuid: uuid, display: display)
            } else if current.url?.standardizedFileURL == recovery.originalURL?.standardizedFileURL {
                try await Self.confirmRestored(recovery, uuid: uuid, display: display)
            } else {
                throw ArgumentError.invalid("The display profile was changed outside this session.")
            }
            try clearJournal(keeping: nil)
        } catch {
            throw NativeDisplayRestoreError(message: "The prior calibration could not be restored. Recovery information is saved. \(error.localizedDescription)")
        }
    }

    static func pendingJournals() throws -> [URL] {
        let root = try recoveryRoot()
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
    }

    static func recoverInterruptedSessions(_ files: [URL]) async throws {
        var failures: [String] = []
        for file in files {
            do {
                let record = try JSONDecoder().decode(Recovery.self, from: Data(contentsOf: file))
                guard let display = try? NativeProfileAssignment.display(for: record.displayUUID),
                      let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { continue }
                let current = try assignment(for: uuid)
                switch record.action(slot: current.slot, url: current.url) {
                case .restore: try await restore(record, uuid: uuid, display: display)
                case .confirmRestored: try await confirmRestored(record, uuid: uuid, display: display)
                case .waitForPreset: continue
                case .discard: break
                }
                try cleanup(record, journal: file, keeping: nil)
            } catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty {
            throw NativeDisplayRestoreError(message: "An interrupted ColorSync session needs recovery. \(failures.joined(separator: "\n"))")
        }
    }

    func verifyCurrentAssignment() throws {
        try confirmDisplay()
        let current = try Self.assignment(for: uuid)
        let expected = recovery.assignedTrials.last ?? recovery.originalURL
        let matchesURL = current.url?.standardizedFileURL == expected?.standardizedFileURL
        let expectedHash = recovery.assignedTrials.isEmpty ? recovery.originalHash : trialProfileHash
        guard current.slot == recovery.slot, matchesURL, let expectedHash,
              NativeProfileAssignment.fingerprint(display: display) == expectedHash else {
            throw ArgumentError.invalid("The display preset or profile changed during calibration.")
        }
    }

    private func assign(_ profile: Data, table: MonitorGammaTable, to url: URL) async throws {
        try NativeDisplayGamma.validateForWriting(table)
        if recovery.assignedTrials.isEmpty { try Self.requireNoPendingRecovery(at: journal) }
        try verifyCurrentAssignment()
        let pending = recovery.assignedTrials + [url]
        let encoded = try JSONEncoder().encode(Recovery(displayUUID: recovery.displayUUID, slot: recovery.slot,
            originalURL: recovery.originalURL, originalHash: recovery.originalHash, originalTable: recovery.originalTable,
            temporaryFolder: recovery.temporaryFolder, assignedTrials: pending))
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: journal, options: .atomic)
        recovery.assignedTrials = pending
        try profile.write(to: url, options: .atomic)
        try Self.setProfile(url, slot: recovery.slot, uuid: uuid)
        let hash = NativeProfileAssignment.fingerprint(profile)
        try await Self.confirmProfile(hash, table: table, display: display)
        trialProfileHash = hash
    }

    private func clearJournal(keeping: URL?) throws {
        try Self.cleanup(recovery, journal: journal, keeping: keeping)
        recovery.assignedTrials.removeAll()
        trialProfileHash = nil
    }

    private static func cleanup(_ record: Recovery, journal: URL, keeping: URL?) throws {
        try FileManager.default.removeItem(at: journal)
        for url in record.assignedTrials where url.standardizedFileURL != keeping?.standardizedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: record.temporaryFolder)
    }

    private func confirmDisplay() throws {
        guard CGDisplayIsOnline(display) != 0,
              let current = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              CFEqual(current, uuid) else {
            throw ArgumentError.invalid("The selected XDR display disconnected.")
        }
    }

    private static func recoveryRoot() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("ArgyllStudio/Display Recovery", isDirectory: true)
    }

    static func presetIdentifier(display: CGDirectDisplayID) throws -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else {
            throw ArgumentError.invalid("ColorSync could not identify the display for this correction.")
        }
        let current = try assignment(for: uuid)
        let slot = current.slot
        let defaultSlot = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        if let url = current.factoryURL, url.isFileURL,
           let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            return "factory-slot:" + slot + ":" + NativeProfileAssignment.fingerprint(data)
        }
        if slot != defaultSlot { return "factory-slot:" + slot }
        // Some displays expose no separate preset identifier.
        guard let profile = NativeProfileAssignment.fingerprint(display: display) else {
            throw ArgumentError.invalid("ColorSync could not identify the current display preset or profile.")
        }
        return "active-profile:" + profile
    }

    static func assignment(for uuid: CFUUID) throws -> (slot: String, url: URL?, factoryURL: URL?) {
        guard let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any] else {
            throw ArgumentError.invalid("ColorSync could not read the display assignment.")
        }
        let factoryKey = kColorSyncFactoryProfiles.takeUnretainedValue() as String
        let customKey = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let defaultKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let urlKey = kColorSyncDeviceProfileURL.takeUnretainedValue() as String
        let factory = info[factoryKey] as? [String: Any]
        let slot = factory?[defaultKey] as? String ?? defaultKey
        let factoryURL = (factory?[slot] as? [String: Any])?[urlKey] as? URL
        let stored = (info[customKey] as? [String: Any])?[slot]
        let url = stored as? URL ?? (stored as? [String: Any])?[urlKey] as? URL
        guard stored == nil || stored is NSNull || url != nil else {
            throw ArgumentError.invalid("ColorSync could not read the profile assignment for this preset.")
        }
        return (slot, url, factoryURL)
    }

    private static func restore(_ record: Recovery, uuid: CFUUID, display: CGDirectDisplayID) async throws {
        try setProfile(record.originalURL, slot: record.slot, uuid: uuid)
        try await confirmRestored(record, uuid: uuid, display: display)
    }

    private static func confirmRestored(_ record: Recovery, uuid: CFUUID, display: CGDirectDisplayID) async throws {
        func checkAssignment() throws {
            let current = try assignment(for: uuid)
            guard record.action(slot: current.slot, url: current.url) == .confirmRestored else {
                throw ArgumentError.invalid("The display assignment changed while confirming restoration.")
            }
        }
        try await confirmProfile(record.originalHash, table: record.originalTable, display: display, checkAssignment: checkAssignment)
    }

    private static func setProfile(_ url: URL?, slot: String, uuid: CFUUID) throws {
        guard ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, [slot: (url as Any?) ?? NSNull()] as CFDictionary) else {
            throw ArgumentError.invalid("ColorSync declined the display profile assignment.")
        }
    }

    // Rollback also polls after the measurement task has been cancelled.
    static func waitForColorSync() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
        }
    }

    // Check immediately and after each wait, including the final interval.
    static func pollUntilReady(wait: () async -> Void, ready: () -> Bool) async -> Bool {
        if ready() { return true }
        for _ in 0..<12 {
            await wait()
            if ready() { return true }
        }
        return false
    }

    private static func confirmProfile(_ hash: String, table: MonitorGammaTable, display: CGDirectDisplayID,
                                       checkAssignment: () throws -> Void = {}) async throws {
        guard await pollUntilReady(wait: waitForColorSync, ready: {
            NativeProfileAssignment.fingerprint(display: display) == hash
        }) else {
            throw ArgumentError.invalid("ColorSync did not confirm the XDR profile assignment.")
        }
        try checkAssignment()
        try await NativeProfileAssignment.confirmColorSyncGamma(table, display: display)
        try checkAssignment()
        guard NativeProfileAssignment.fingerprint(display: display) == hash else {
            throw ArgumentError.invalid("The display profile changed while confirming its gamma table.")
        }
    }
}
