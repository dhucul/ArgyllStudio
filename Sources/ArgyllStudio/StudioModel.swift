import AppKit
import SwiftUI
import ArgyllCore
import CryptoKit
import UniformTypeIdentifiers

private struct RecoverableReading: Decodable {
    let reading: WhiteReading?
    init(from decoder: Decoder) { reading = try? WhiteReading(from: decoder) }
}

enum Page: String, CaseIterable, Identifiable {
    case calibration = "Calibration", measure = "White point", swatches = "Printed swatches", ambient = "Ambient light", corrections = "Corrections", profiles = "Profiles", advanced = "Command lab", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .calibration: return "display"
        case .measure: return "scope"
        case .swatches: return "swatchpalette"
        case .ambient: return "sun.max"
        case .corrections: return "waveform.path"
        case .profiles: return "square.stack.3d.up"
        case .advanced: return "terminal"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct NativeCorrectionSetup: Codable {
    let display: String
    let preset: String

    @MainActor static func current(display: UInt32) throws -> Self {
        guard let identifier = NativeProfileAssignment.identifier(display: display) else {
            throw ArgumentError.invalid("Could not identify the physical display for this CCMX.")
        }
        return Self(display: identifier, preset: try NativeColorSyncCalibration.presetIdentifier(display: display))
    }

    func validate(current: Self) throws {
        guard display == current.display else {
            throw ArgumentError.invalid("This CCMX is bound to a different physical display.")
        }
        guard preset == current.preset else {
            throw ArgumentError.invalid("The display preset or profile changed. Restore the setup used for this CCMX or choose a correction for the current setup.")
        }
    }
}

@MainActor
private final class ColorFilePickerFilter: NSObject, NSOpenSavePanelDelegate {
    let extensions: Set<String>

    init(extensions: Set<String>) { self.extensions = extensions }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return true }
        return extensions.contains(url.pathExtension.lowercased())
    }
}

enum DirectMeasurementStage {
    case opening, tile, calibrating, ready, reading, reviewing, stopping
}

private enum DirectMeasurementKind {
    case display, swatch, ambient
}

enum SlitComparisonPatch: String, CaseIterable {
    case neutral = "Neutral", red = "Red", green = "Green", blue = "Blue"
    case cyan = "Cyan", magenta = "Magenta", yellow = "Yellow"

    var rgb: SIMD3<Double> {
        switch self {
        case .neutral: SIMD3(1, 1, 1)
        case .red: SIMD3(1, 0, 0)
        case .green: SIMD3(0, 1, 0)
        case .blue: SIMD3(0, 0, 1)
        case .cyan: SIMD3(0, 1, 1)
        case .magenta: SIMD3(1, 0, 1)
        case .yellow: SIMD3(1, 1, 0)
        }
    }
}

extension DirectInstrument {
    func whiteReadoutNotice(photometricY: Double, chromaticityReliable: Bool) -> String? {
        whiteReadoutNotice(belowRange: displayLuminanceRange.map { photometricY < $0.lowerBound } == true,
                           chromaticityReliable: chromaticityReliable)
    }

    func whiteReadoutNotice(belowRange: Bool, chromaticityReliable: Bool) -> String? {
        if belowRange, displayLuminanceRange != nil {
            return "Below the i1Pro 3 Plus’s specified minimum of 0.2 cd/m². Chromaticity is withheld."
        }
        return chromaticityReliable ? nil : "Chromaticity is unavailable for this reading."
    }

    func matchesCorrectionInstrument(_ description: String?) -> Bool {
        guard let name = description?.lowercased().filter(\.isLetter) else { return false }
        switch self {
        case .spectrometer: return false
        case .colorimeter: return name.contains("idisplay") && !name.contains("displayplushl")
        case .displayPlusHL: return name.contains("displayplushl")
        }
    }

    func acceptsNativeCorrectionInstrument(_ correction: CorrectionDocument) -> Bool {
        guard isColorimeter else { return false }
        let instrument = correction.metadata["INSTRUMENT"]
        if matchesCorrectionInstrument(instrument) || (self == .displayPlusHL && Self.isGenericArgyllColorimeter(instrument)) {
            return true
        }
        guard correction.requiresDirectUSB, correction.declaredInstrumentSerial != nil,
              let name = instrument?.lowercased().filter({ $0.isLetter || $0.isNumber }) else { return false }
        // Both supported models share a USB identity. bindCorrection checks the exact serial before any read.
        return ["i1displaypro", "xritei1displaypro", "displayplushl", "calibritedisplayplushl"].contains(name)
    }

    fileprivate static func isGenericArgyllColorimeter(_ description: String?) -> Bool {
        guard let name = description?.lowercased().filter(\.isLetter) else { return false }
        return name.contains("idisplaypro") && name.contains("colormunkidisplay")
    }

    static func correctionMeterLabel(_ description: String) -> String {
        let name = description.lowercased().filter { $0.isLetter || $0.isNumber }
        if name.contains("displayplushl") { return displayPlusHL.rawValue }
        if name.contains("i1pro3plus") { return spectrometer.rawValue }
        if name.contains("i1pro3") { return "X-Rite i1Pro 3 / i1Pro 3 Plus" }
        if name.hasSuffix("i1display3") || isGenericArgyllColorimeter(description) {
            return "i1Display Pro / Display Plus HL / ColorMunki Display"
        }
        return description
    }
}

// Tests provide a memory-only store so fixtures never create macOS preference domains.
protocol StudioPreferences: AnyObject {
    func data(forKey defaultName: String) -> Data?
    func string(forKey defaultName: String) -> String?
    func stringArray(forKey defaultName: String) -> [String]?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: StudioPreferences {}

@MainActor
final class StudioModel: ObservableObject {
    @Published var page: Page = .calibration {
        didSet { if oldValue != page { cancelComparisonLoad() } }
    }
    @Published var settings = CalibrationSettings() {
        didSet {
            persist()
            guard ready, !running else { return }
            let observerChanged = oldValue.observer != settings.observer ||
                oldValue.selectedObserverFile != settings.selectedObserverFile
            if observerChanged {
                currentSwatch = nil
                currentAmbientReading = nil
            }
            let correctionChanged = oldValue.correction != settings.correction
            if correctionChanged { refreshSelectedCorrectionPatch() }
            if measurementMode == .direct {
                if observerChanged || (directInstrument.isColorimeter && correctionChanged) {
                    directSettingsChanged()
                }
            } else if observerChanged || correctionChanged ||
                        oldValue.instrument != settings.instrument || oldValue.display != settings.display ||
                        oldValue.displayType != settings.displayType || oldValue.highResolution != settings.highResolution ||
                        oldValue.blackBackground != settings.blackBackground || oldValue.videoRange != settings.videoRange ||
                        oldValue.patchScale != settings.patchScale || (!isSpotMeasurement && oldValue.drift != settings.drift) {
                clearWhitePresentation()
            }
        }
    }
    @Published var correctionSettings = CorrectionSettings() {
        didSet {
            if !correctionSession, oldValue.kind != correctionSettings.kind || oldValue.source != correctionSettings.source {
                resetCorrectionProgress()
            }
            persist()
        }
    }
    @Published private(set) var correctionDocument: CorrectionDocument?
    @Published private(set) var inspectedCorrectionURL: URL?
    @Published private var selectedCorrectionPatchID: String?
    @Published private(set) var savedCorrectionURL: URL?
    @Published private(set) var correctionSession = false
    @Published private(set) var correctionMenuReady = false
    @Published private(set) var correctionCanSave = false
    @Published private(set) var correctionProgress = CorrectionProgress()
    @Published private(set) var correctionInstrumentChoices: [DeviceChoice] = []
    @Published private(set) var correctionSaved = false
    @Published private var correctionAlignmentPatch: NativeDisplayPatch?
    var correctionAlignmentVisible: Bool { correctionAlignmentPatch != nil }
    @Published private(set) var correlationResult: MonitorCorrelation?
    @Published private(set) var correlationReportURL: URL?
    @Published private(set) var correlationChartsURL: URL?
    @Published private(set) var correlationWhiteCheck: NativeCorrelationChart.WhiteCheck?
    @Published private(set) var correlationSpotWhite: NativeCorrelationChart.WhiteComparison?
    @Published private(set) var nativeCorrelationStage: NativeCorrelationStage?
    @Published var comparisonChart: SpectroKitComparison.Chart = .quick
    @Published var comparisonReference: SpectroKitComparison.ReferenceMode = .directUSB
    private(set) var pairedReference: (pass: SpectroKitComparison.Reference, directory: URL)?
    @Published private(set) var referenceSaveError: String?
    @Published var confirmingReferenceDiscard = false
    struct PairedResult {
        let report: SpectroKitComparison
        let directory: URL
        var csv: URL?
        var exportError: String?
    }
    @Published private(set) var pairedResult: PairedResult?
    @Published private(set) var loadingComparison = false
    private var comparisonLoad: Task<Void, Never>? {
        didSet { loadingComparison = comparisonLoad != nil }
    }
    var hasPendingComparison: Bool { pairedResult?.exportError != nil }
    var comparingMeters: Bool { nativeCorrelationCapture?.comparisonChart != nil }
    @Published var correlationColorimeter: DirectInstrument = .colorimeter { didSet { persist() } }
    @Published var binaryPath = "/opt/homebrew/bin" { didSet { persist() } }
    @Published var outputPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/ArgyllStudio").path {
        didSet {
            guard ready, outputPath != oldValue else { return }
            persist()
            profiles = []
            refreshProfiles(after: .milliseconds(250))
        }
    }
    @Published var discovery = Discovery(help: "")
    @Published var available: [ArgyllTool] = []
    @Published var detecting = false
    @Published var helpText = "Select a tool and load its installed command-line help."
    @Published private(set) var helpFlag = "-?"
    @Published var expertTool: ArgyllTool = .dispcal
    @Published var expertArguments = "-?"
    @Published var expertDirectory = ""
    @Published var whiteExtra = "" {
        didSet { if !running && isSpotMeasurement && oldValue != whiteExtra { clearWhitePresentation() } }
    }
    @Published var reportExtra = "" {
        didSet {
            if !running && !isSpotMeasurement && measurementMode != .direct && oldValue != reportExtra {
                clearWhitePresentation()
            }
        }
    }
    @Published var measurementMode: DisplayMeasurementMode = .native {
        didSet {
            guard ready, !running, oldValue != measurementMode else { return }
            // Device discovery selects Direct USB on launch. Keep its restored history visible.
            if measurementMode == .direct, latestReading?.method?.hasPrefix(measurementMode.rawValue) == true { return }
            clearWhitePresentation()
        }
    }
    @Published var showWhitePatch = true {
        didSet { if !running && isSpotMeasurement && oldValue != showWhitePatch { clearWhitePresentation() } }
    }
    @Published private(set) var directStage: DirectMeasurementStage?
    @Published private var directMeasurementKind: DirectMeasurementKind = .display
    var reflectiveSession: Bool { directMeasurementKind == .swatch }
    var ambientSession: Bool { directMeasurementKind == .ambient }
    @Published private(set) var reflectiveReadings: [ReflectiveSwatchReading] = []
    @Published private(set) var currentSwatch: ReflectiveSwatchReading?
    @Published private(set) var currentAmbientReading: NativeAmbientReading?
    @Published private(set) var reflectiveDirectory: URL?
    @Published private(set) var densityPaper: ReflectiveSwatchReading?
    @Published private(set) var printedStripLayout: URL?
    @Published private(set) var printedStripImage: URL?
    struct PrintedStripResult {
        let url: URL
        let ids: Set<String>
        var measured: Int { ids.count }
        let total: Int
        let condition: ReflectiveCondition
        let meterSerial: UInt32
    }
    @Published private(set) var printedStripResult: PrintedStripResult?
    @Published private(set) var printedStripActive = false
    @Published var printedStripCondition: ReflectiveCondition = .m2
    private enum PrintedStripOperation {
        case create
        case measure(condition: ReflectiveCondition, expected: Int, resuming: PrintedStripResult?)
    }
    private var printedStripOperation: PrintedStripOperation?
    private var printedStripMeter: (connectionID: UInt64, serial: UInt32)?
    private var printedStripMeterTask: Task<Void, Never>?
    @Published private(set) var meterAperture: ReflectiveAperture?
    @Published private(set) var ambientReadings: [NativeAmbientReading] = []
    @Published private(set) var ambientDirectory: URL?
    @Published private(set) var ambientLiftedFromTile = false
    @Published private(set) var ambientDiffuserConfirmed = false
    @Published var reflectiveCondition: ReflectiveCondition = .m2 {
        didSet {
            guard oldValue != reflectiveCondition else { return }
            currentSwatch = nil
            if reflectiveCondition.usesPolarizer != oldValue.usesPolarizer {
                recalibrateReflection()
            } else if reflectiveSession, directStage == .ready {
                currentTitle = "Measure a new swatch · " + reflectiveCondition.rawValue
            }
        }
    }
    @Published var directInstrument: DirectInstrument = .spectrometer {
        didSet {
            guard oldValue != directInstrument else { return }
            useSpectroKit = false
            directSettingsChanged()
        }
    }
    @Published var useSpectroKit = false {
        didSet { if oldValue != useSpectroKit { directSettingsChanged() } }
    }
    @Published private(set) var spectroKitMeter: SpectroKitSpot.Meter?
    var spectroKitSpot: Bool {
        directInstrument == .displayPlusHL && useSpectroKit && !nativeWorkflowActive
    }
    func spectroKitCorrection(for screen: NSScreen) throws -> SpectroKitSpot.Correction {
        let correction = SpectroKitSpot.Correction(display: NativeDisplayPatch.id(of: screen))
        if screen.localizedName == "Studio Display XDR", correction != .studioDisplayXDR {
            throw ArgumentError.invalid("The Studio Display XDR product ID is unrecognized. SpectroKit cannot confirm the correct EDR.")
        }
        return correction
    }

    var spectroKitUsesXDR: Bool {
        guard let screen = try? selectedNativeDisplay() else { return false }
        return (try? spectroKitCorrection(for: screen)) == .studioDisplayXDR
    }

    @Published var directDisplayID: UInt32 = 0 {
        didSet { if oldValue != directDisplayID { directSettingsChanged() } }
    }
    @Published var useNativeCalibration = true
    @Published var nativeWorkflowKind: NativeMonitorWorkflowKind = .calibrateAndProfile
    @Published var nativeTone: MonitorToneCurve = .gamma22
    @Published var nativeWhitePoint: MonitorWhitePoint = .d65
    @Published var showI1ProfilerComparison = false
    @Published var nativeDisplayExposure: NativeDisplayExposure = .standard {
        didSet { if directInstrument == .spectrometer && oldValue != nativeDisplayExposure { directSettingsChanged() } }
    }
    @Published private(set) var i1ProfilerReference: I1ProfilerDisplayReference?
    @Published private(set) var i1ProfilerReferenceName: String?
    @Published private var i1ProfilerDisplaySpot: (id: UUID, patches: [MonitorPatchReading], range: ClosedRange<Double>?)?
    @Published var useI1ProfilerWhiteTarget = false
    @Published var i1ProfilerWhiteTarget: I1ProfilerWhitePoint = .d65
    @Published private(set) var nativeMonitorReport: NativeMonitorReport?
    @Published private(set) var nativeMonitorFolder: URL?
    @Published private(set) var nativeWorkflowActive = false
    @Published private(set) var nativeInstalledProfileReport: NativeInstalledProfileReport?
    @Published private(set) var nativeInstalledProfileFolder: URL?
    @Published private var pendingNativeProfileCheck: InstalledProfileCheck?
    var checkingInstalledProfile: Bool { pendingNativeProfileCheck != nil }
    var installedProfileCheckDisplayName: String? { pendingNativeProfileCheck?.session.displayName }
    var installedProfileCheckSpectralGrid: NativeSpectralGrid? { pendingNativeProfileCheck?.session.verificationSpectralGrid }
    var installedProfileCheckPatch: DirectPatchProtocol? { pendingNativeProfileCheck?.session.recordedPatchProtocol }
    var installedProfileCheckObserver: String? { pendingNativeProfileCheck?.observer.identity.name }
    var installedProfileCheckSlitFunctionID: String? { pendingNativeProfileCheck?.session.verificationSlitFunctionID }
    @Published var directSpectralGrid: NativeSpectralGrid = .standard {
        didSet {
            persist()
            if oldValue != directSpectralGrid, directInstrument == .spectrometer, emissiveSlitProfile == nil {
                directSettingsChanged()
            }
        }
    }
    @Published var bypassDirectCalibration = false {
        didSet { if oldValue != bypassDirectCalibration { directSettingsChanged() } }
    }
    @Published var bypassCorrectionCalibration = false
    @Published var bypassProfileCalibration = false
    var useProfileCurveBypass: Bool {
        nativeWorkflowKind == .profile && !checkingInstalledProfile && bypassProfileCalibration
    }
    @Published var automaticGreyscale = false {
        didSet { if oldValue != automaticGreyscale { directSettingsChanged() } }
    }
    @Published private(set) var calibrationGreyscaleActive = false
    @Published var directPatchArea: DirectPatchProtocol.Area? {
        didSet {
            guard oldValue != directPatchArea else { return }
            persist()
            directSettingsChanged()
        }
    }
    @Published var directPatchDelay: DirectPatchProtocol.Delay? {
        didSet {
            guard oldValue != directPatchDelay else { return }
            persist()
            directSettingsChanged()
        }
    }
    @Published var directPatchLevel = 100.0 {
        didSet { if (!automaticGreyscale || spectroKitSpot) && oldValue != directPatchLevel { directSettingsChanged() } }
    }
    @Published var slitComparisonPatch: SlitComparisonPatch = .neutral {
        didSet { if !automaticGreyscale && directInstrument == .spectrometer && emissiveSlitProfile != nil && oldValue != slitComparisonPatch { directSettingsChanged() } }
    }
    @Published private var slitProfiles: [SlitFunction.Mode: SlitFunctionProfile] = [:]
    var slitFunctionProfileName: String? { slitProfileName(mode: .emissive) }
    @Published private(set) var latestSlitComparison: SlitFunctionComparison?
    @Published private(set) var slitComparisonResults: URL?
    @Published private var commandReadoutNotice: String?
    var whiteReadoutNotice: String? {
        guard let row = whitePointReading,
              row.method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true,
              let name = row.instrumentName, let meter = DirectInstrument(rawValue: name) else {
            return commandReadoutNotice
        }
        return meter.whiteReadoutNotice(belowRange: row.isBelowMeterLuminanceRange == true,
                                        chromaticityReliable: row.chromaticityReliable != false)
    }
    @Published private var readingHistory = WhiteReadingHistory()
    var readings: [WhiteReading] { readingHistory.rows }
    var latestReading: WhiteReading? { readingHistory.latest }
    var whitePointReading: WhiteReading? { readingHistory.whitePoint }
    var greyscaleReadings: [GreyscaleReading] { readingHistory.displayedGreyscale }
    var greyscaleExport: WhiteReadingHistory.GreyscaleExport? { readingHistory.greyscaleExport }

    // A restored Direct USB patch can be shown while a report mode is selected.
    var presentingPatchResult: Bool {
        guard let reading = whitePointReading else { return measurementMode == .direct }
        return reading.greyscalePercent != nil || reading.method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true
    }

    var whiteRepeatNotice: String? {
        guard let current = whitePointReading, let setup = current.directWhite,
              let index = readings.lastIndex(where: { $0.id == current.id }),
              let previous = readings[..<index].last(where: { $0.directWhite != nil }),
              let old = previous.directWhite else { return nil }
        var differences: [String] = []
        if setup.display != old.display || setup.preset != old.preset { differences.append("display or preset") }
        if setup.profile != old.profile { differences.append("ICC profile") }
        if setup.bypass != old.bypass || (!setup.bypass && setup.gamma != old.gamma) { differences.append("display curves") }
        if setup.serial != old.serial || current.instrumentName != previous.instrumentName { differences.append("meter") }
        if current.observer != previous.observer || current.observerSHA256 != previous.observerSHA256 { differences.append("observer") }
        if setup.grid != old.grid { differences.append("spectral grid") }
        if setup.exposure != old.exposure { differences.append("exposure mode") }
        if setup.slit != old.slit { differences.append("slit profile") }
        if current.spectroKitEDR != previous.spectroKitEDR { differences.append("SpectroKit correction") }
        if setup.correction != old.correction { differences.append("CCMX") }
        if setup.patchProtocol != old.patchProtocol {
            if let before = previous.recordedPatch, let after = current.recordedPatch {
                if before.area != after.area { differences.append("patch area") }
                if before.delay != after.delay { differences.append("settling time") }
            } else {
                differences.append("patch protocol")
            }
        }
        if !differences.isEmpty {
            return "Compared with the previous Direct USB white, these settings changed — " + differences.joined(separator: ", ") + "."
        }
        guard setup.serial != nil, setup.bypass || setup.gamma != nil else {
            return "The previous white cannot be compared reliably because meter identity or curve readback is unavailable."
        }
        guard current.chromaticityReliable == true, previous.chromaticityReliable == true,
              old.photometricY > 0, setup.photometricY > 0,
              let delta = Chromaticity.deltaUVPrime(SIMD2(current.x, current.y), SIMD2(previous.x, previous.y)) else { return nil }
        let relativeY = (setup.photometricY - old.photometricY) / old.photometricY
        guard delta.isFinite, relativeY.isFinite else { return nil }
        var message = String(format: "Previous Direct USB white · Δu′v′ %.6f · luminance %+.2f%%", delta, relativeY * 100)
        if setup.tileCalibration != old.tileCalibration {
            message += " · new tile calibration"
            if let before = old.wavelengthShift, let after = setup.wavelengthShift {
                message += String(format: " · wavelength offset %+.2f → %+.2f detector samples", before, after)
            }
        }
        if delta > 0.0008 || abs(relativeY) > 0.03 { message += " · outside the repeat limits" }
        return message
    }

    @Published private(set) var profiles: [ProfileFile] = []
    @Published private(set) var refreshingProfiles = false
    private var profileScan: Task<Void, Never>? {
        didSet { refreshingProfiles = profileScan != nil }
    }
    private var profilePreview: Task<Void, Never>?
    @Published private(set) var selectedProfileMeasuredDisplay: String?
    @Published var selectedProfileURL: URL? {
        didSet { refreshProfilePreview() }
    }
    @Published var log = ""
    @Published var running = false {
        didSet { if running { cancelComparisonLoad() } }
    }
    enum QuitState { case idle, pending, approved }
    let patchPresentation: NativePatchPresentation
    @Published var quitState: QuitState = .idle {
        didSet {
            patchPresentation.setQuitPending(quitState != .idle)
            if quitState != .idle { cancelComparisonLoad() }
        }
    }
    private var canBeginOperation: Bool { quitState == .idle && !running && !detecting }
    private var canBeginSession: Bool { canBeginOperation && !runner.isRunning && !patchRunner.isRunning }
    @Published var whiteSession = false
    @Published var showConsole = false
    @Published var currentTitle = "Ready when you are"
    @Published var stageIndex = 0
    @Published var stageCount = 0
    @Published var patchProgress: Double?
    @Published var status = "Idle"
    @Published var error: String?
    @Published var notice: String?
    @Published var currentDirectory: URL?
    @Published var lastProfile: URL?
    @Published var input = ""
    @Published var probeLog = ""
    @Published var waitingForInput = false
    @Published private(set) var inputFocusRequest = 0
    @Published private(set) var sessionLogURL: URL?

    private let runner = TerminalRunner()
    private let patchRunner = TerminalRunner()
    private var patchStartup: Task<Void, Never>?
    private let probe = TerminalRunner()
    private var queue: [Command] = []
    private var cancelled = false
    private var needsCompleteCommandOutput = false
    private var commandOutput = ""
    private static let outputLimit = 1_048_576
    private var probeOverflow = false

    private func receiveProbe(_ text: String, help: Bool) {
        guard !probeOverflow else { return }
        let size = help ? helpText.utf8.count : probeLog.utf8.count
        guard text.utf8.count <= Self.outputLimit - size else {
            probeOverflow = true
            let message = "Tool information exceeded 1 MiB. Check the selected engine."
            if help { helpText = message } else { probeLog = ""; error = message }
            probe.cancel()
            return
        }
        if help { helpText += text } else { probeLog += text }
    }
    private var spotLine = ""
    private var awaitingSpotResult = false
    private var missedSpotResult = false
    private var skippingSpotLine = false
    private var spotInstrument: String?
    private var whiteRecordID: UUID?
    private var activeMeasurementMode: DisplayMeasurementMode = .native
    private var activeObserver = "1931_2"
    private var activeObserverName = "CIE 1931 · 2° (standard)"
    private var activeObserverSHA256: String?
    private var activeCorrectionPath = ""
    private var awakeToken: NSObjectProtocol?
    private var logHandle: FileHandle?
    private var logWriteError: Error?
    private var probeID = UUID()
    private var sessionArchive = SessionReadingArchive()
    private var pendingArchives: [URL: SessionReadingArchive] = [:]
    var unsavedMeasurementURLs: Set<URL> {
        var urls = Set(pendingArchives.keys)
        if referenceSaveError != nil, let pairedReference {
            urls.insert(pairedReference.directory.appendingPathComponent("reference.json", isDirectory: false))
        }
        if hasPendingComparison, let result = pairedResult { urls.insert(result.directory) }
        return urls
    }
    var hasPendingReadingArchives: Bool { !pendingArchives.isEmpty }

    func retryReadingArchives() {
        do {
            for (url, var archive) in pendingArchives {
                try archive.save(to: url)
                pendingArchives.removeValue(forKey: url)
            }
            notice = "Session readings saved"
        } catch { self.error = "Could not save the readings. " + error.localizedDescription }
    }
    private var sessionFailure: String?
    private(set) var lastDisplayRestoreFailure: UUID?

    private func recordDisplayRestoreFailure(_ error: Error) {
        guard error is NativeDisplayRestoreError else { return }
        lastDisplayRestoreFailure = UUID()
        sessionFailure = error.localizedDescription
    }

    var hasActiveWork: Bool { running || runner.isRunning || patchRunner.isRunning || probe.isRunning }

    func stopForQuit(since previousFailure: UUID?) async -> String? {
        if running { stop(discardUnsavedReference: true) }
        else { runner.cancel(); patchRunner.cancel() }
        probe.cancel()
        // Keep the main queue available for terminal completions and escalation,
        // including when shutdown itself is cancelled.
        while hasActiveWork {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
            }
        }
        guard lastDisplayRestoreFailure != previousFailure else { return nil }
        return sessionFailure ?? "The previous display calibration could not be confirmed."
    }

    private var importedProfileURLs: [URL] = []
    private var pendingCorrectionURL: URL?
    private var pendingCorrectionObserver: String?
    private var publishedCorrectionURL: URL?
    private var correctionSaveRequested = false
    private var correctionMeasuring = false
    private var correctionDisplayID: UInt32?
    private var correctionOutputSinceInput = ""
    private var correctionAlignmentRelease: Task<Void, Never>?
    private var correlationTask: Task<Void, Never>?
    private var nativeCorrelationCapture: NativeCorrelationCapture?
    private var nativeCorrelationTask: Task<Void, Never>?
    private let directMeter = NativeI1Pro3Plus()
    private let directColorimeter = NativeI1DisplayPro()
    private var directColorimeterSerial: String?
    private var directCorrection: (url: URL, document: CorrectionDocument)?
    private var directCorrectionSetup: NativeCorrectionSetup?
    private var directTask: Task<Void, Never>?
    private var directSpectrometerIdentity: NativeI1Pro3Plus.Identity?
    private var apertureWatch: Task<Void, Never>?
    private var directPatch: NativeDisplayPatch?
    private var initialSpotSetup: DirectDisplaySetup?
    private var initialSpotGamma: MonitorGammaTable?
    private var directObserver = NativeObserver.standard
    private var spectraArchive = SpectraArchive()
    private var emissiveSlitProfile: SlitFunctionProfile? { slitProfiles[.emissive] }
    private var emissiveSpectralGrid: NativeSpectralGrid { emissiveSlitProfile == nil ? directSpectralGrid : .fine }
    private var nativeOptions: NativeMonitorOptions?
    private var nativeWorkflow: NativeMonitorWorkflow?
    private var nativeAssignment: Task<Void, Never>?
    private let i1Pro3Connections: () -> Set<UInt64>?
    private let readPrintedStripMeterSerial: () async throws -> UInt32
    private var instrumentWatch: Task<Void, Never>?
    private var instrumentAtLaunch: UInt64?
    private var instrumentOutputTail = ""
    private var watchingInstrumentCommand = false
    private let defaults: any StudioPreferences
    private var ready = false

    private struct InstalledProfileCheck {
        let source: URL
        let session: NativeMonitorReport
        let slitFunction: SlitFunction?
        let observer: NativeObserver
    }

    private struct DirectReading: Encodable {
        let date: Date
        let patchPercent: Double
        let calibrationCurvesBypassed: Bool
        let meter: String
        let meterSerial: String?
        let spectroKitEDR: String?
        let measurement: NativeMeterReading
        let uncorrectedMeasurement: NativeMeterReading?
        let correctionPath: String?
        let slitComparison: SlitFunctionComparison?
        let patchRGB: [Double]?
        let displayName: String?
        let displayPresetID: String?
        let readingID: UUID
        let displayUUID: String
        let startingProfileHash: String
        let gammaReadbackAvailable: Bool
        let startingGammaSHA256: String?
        let correctionSHA256: String?
        let displayExposure: NativeDisplayExposure?
        let patchProtocolID: String
        let patchAreaPercent: Int
        let patchSettlingMilliseconds: Int
    }

    private struct SwatchSession: Encodable {
        let meterSerial: UInt32
        let meterFirmware: String
        let illuminant = "D50"
        let observer: String
        let startNanometers = ReflectiveSwatchReading.startNanometers
        let spacingNanometers = ReflectiveSwatchReading.spacingNanometers
        let readings: [ReflectiveSwatchReading]
        let paperReferenceID: UUID?
    }

    private struct AmbientSession: Encodable {
        let meterSerial: UInt32
        let meterFirmware: String
        let observer: String
        let startNanometers = NativeSpectralGrid.standard.startNanometers
        let spacingNanometers: Double
        let spectralIrradianceUnit = "mW/m²/nm"
        let readings: [NativeAmbientReading]
    }

    init(defaults: any StudioPreferences = UserDefaults.standard,
         patchPresentation: NativePatchPresentation? = nil,
         i1Pro3Connections: @escaping () -> Set<UInt64>? = I1Pro3USB.connectionIDs,
         readPrintedStripMeterSerial: @escaping () async throws -> UInt32 = StudioModel.connectedStripMeterSerial) {
        self.patchPresentation = patchPresentation ?? NativePatchPresentation()
        self.defaults = defaults
        self.i1Pro3Connections = i1Pro3Connections
        self.readPrintedStripMeterSerial = readPrintedStripMeterSerial
        if let data = defaults.data(forKey: "calibrationSettings"), let saved = try? JSONDecoder().decode(CalibrationSettings.self, from: data) { settings = saved }
        if let data = defaults.data(forKey: "correctionSettings"), var saved = try? JSONDecoder().decode(CorrectionSettings.self, from: data) {
            if saved.kind == .ccss && saved.source == .direct { saved.source = .instrument }
            correctionSettings = saved
        }
        if let raw = defaults.string(forKey: "correlationColorimeter"), let meter = DirectInstrument(rawValue: raw), meter.isColorimeter {
            correlationColorimeter = meter
        }
        directPatchArea = defaults.string(forKey: "directPatchArea").flatMap(Int.init).flatMap(DirectPatchProtocol.Area.init(rawValue:))
        directPatchDelay = defaults.string(forKey: "directPatchDelay").flatMap(Int.init).flatMap(DirectPatchProtocol.Delay.init(rawValue:))
        if let raw = defaults.string(forKey: "directSpectralGrid"), let grid = NativeSpectralGrid(rawValue: raw) {
            directSpectralGrid = grid
        }
        settings.observer = CIEObserver.commandValue(settings.observer)
        let savedBinaryPath = defaults.string(forKey: "binaryPath") ?? ""
        binaryPath = ToolLocator.directory(preferred: savedBinaryPath)?.path ?? (savedBinaryPath.isEmpty ? "/opt/homebrew/bin" : savedBinaryPath)
        outputPath = defaults.string(forKey: "outputPath") ?? outputPath
        expertDirectory = FileManager.default.fileExists(atPath: outputPath) ? outputPath : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents").path
        if let data = defaults.data(forKey: "whiteReadings") {
            let decoder = JSONDecoder()
            if let saved = try? decoder.decode([WhiteReading].self, from: data) {
                readingHistory = WhiteReadingHistory(restoring: saved)
            } else {
                defaults.set(data, forKey: "whiteReadingsBeforeRecovery")
                let records = try? decoder.decode([RecoverableReading].self, from: data)
                readingHistory = WhiteReadingHistory(restoring: records?.compactMap(\.reading) ?? [])
            }
        }
        importedProfileURLs = (defaults.stringArray(forKey: "importedProfiles") ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
        ready = true
        // Restore a valid saved copy before loading the independently inspected file.
        savedCorrectionURL = validatedCorrectionURL(defaults.string(forKey: "lastSavedCorrectionPath"))
        let correctionPath = defaults.string(forKey: "lastCorrectionPath") ?? settings.correction
        if !correctionPath.isEmpty { try? loadCorrection(URL(fileURLWithPath: correctionPath)) }
        refreshSelectedCorrectionPatch()
        refreshProfiles()
    }

    deinit {
        profileScan?.cancel()
        profilePreview?.cancel()
        comparisonLoad?.cancel()
    }

    func persist() {
        guard ready else { return }
        defaults.set(try? JSONEncoder().encode(settings), forKey: "calibrationSettings")
        defaults.set(try? JSONEncoder().encode(correctionSettings), forKey: "correctionSettings")
        defaults.set(correlationColorimeter.rawValue, forKey: "correlationColorimeter")
        defaults.set(directSpectralGrid.rawValue, forKey: "directSpectralGrid")
        defaults.set(directPatchArea.map { String($0.rawValue) }, forKey: "directPatchArea")
        defaults.set(directPatchDelay.map { String($0.rawValue) }, forKey: "directPatchDelay")
        defaults.set(binaryPath, forKey: "binaryPath")
        defaults.set(outputPath, forKey: "outputPath")
    }

    var displayName: String { discovery.displays.first { $0.id == settings.display }?.name ?? "Display \(settings.display) · manual selection" }
    var instrumentName: String { discovery.instruments.first { $0.id == settings.instrument }?.name ?? "i1Pro3 Plus · connect and refresh" }
    var hasInstrument: Bool { discovery.instruments.contains { $0.id == settings.instrument && !$0.name.contains("/dev/cu.") } }
    var binURL: URL { URL(fileURLWithPath: binaryPath, isDirectory: true) }
    var outputURL: URL { URL(fileURLWithPath: outputPath, isDirectory: true) }
    var plannedCommands: [Command] { (try? legacyCalibrationPlan()) ?? [] }
    var calibrationPreviewError: String? {
        do { _ = try legacyCalibrationPlan(); return nil } catch { return error.localizedDescription }
    }
    var i1ProfilerWhiteTargetNeedsStandardObserver: Bool {
        useI1ProfilerWhiteTarget && i1ProfilerWhiteTarget.calibrationChromaticity != nil
            && CIEObserver.commandValue(settings.observer) != "1931_2"
    }
    var measurementCommand: Command? { measurementMode == .direct ? nil : try? buildMeasurementCommand() }
    var measurementPreviewError: String? {
        guard measurementMode != .direct else { return nil }
        do { _ = try buildMeasurementCommand(); return nil } catch { return error.localizedDescription }
    }
    var isSpotMeasurement: Bool { measurementMode == .spot }
    var takingSpotReadings: Bool { whiteSession && activeMeasurementMode == .spot }
    var usesNativeToolsOnCurrentPage: Bool {
        if directStage != nil || nativeCorrelationStage != nil { return true }
        if whiteSession { return false }
        switch page {
        case .calibration, .settings: return useNativeCalibration
        case .profiles: return useNativeCalibration || selectedProfileMeasuredDisplay != nil
        case .measure: return measurementMode == .direct
        case .swatches, .ambient: return true
        case .corrections: return usesNativeCorrelation
        case .advanced: return false
        }
    }

    var legacyToolStatus: String {
        if available.isEmpty { return "ArgyllCMS unavailable" }
        if let version = ToolLocator.homebrewVersion(in: binURL) { return "ArgyllCMS \(version)" }
        if discovery.version == "Unknown version" { return "ArgyllCMS available" }
        return "ArgyllCMS \(discovery.version)"
    }

    var directSpotPatchVisible: Bool {
        directMeasurementKind == .display && !nativeWorkflowActive && (directStage == .ready || directStage == .reading)
    }

    var canAdjustDirectSpotPatch: Bool {
        !running || (directMeasurementKind == .display && !nativeWorkflowActive && (directStage == .ready || directStage == .reviewing))
    }
    var directPatchPlan: DirectPatchPlan {
        if calibrationGreyscaleActive || (automaticGreyscale && !spectroKitSpot) { return .greyscale }
        let patch: SlitComparisonPatch = directInstrument == .spectrometer && emissiveSlitProfile != nil
            && nativeOptions == nil && !checkingInstalledProfile ? slitComparisonPatch : .neutral
        return .single(level: directPatchLevel, colour: patch)
    }
    private var directSpotRGB: SIMD3<Double> { directPatchPlan.steps[0].rgb }

    var automaticPatchProtocol: DirectPatchProtocol {
        DirectPatchProtocol.automatic(displayName: try? selectedNativeDisplay().localizedName)
    }

    func resolvedPatchProtocol(displayName: String?) -> DirectPatchProtocol {
        let automatic = DirectPatchProtocol.automatic(displayName: displayName)
        return DirectPatchProtocol(area: directPatchArea ?? automatic.area, delay: directPatchDelay ?? automatic.delay)
    }

    var directPatchSettings: DirectPatchSettings {
        let presentation = resolvedPatchProtocol(displayName: try? selectedNativeDisplay().localizedName)
        let spectral = directInstrument == .spectrometer
        return DirectPatchSettings(plan: directPatchPlan,
                                   bypass: !calibrationGreyscaleActive && !spectroKitSpot && bypassDirectCalibration,
                                   grid: spectral ? emissiveSpectralGrid : nil,
                                   exposure: spectral ? nativeDisplayExposure : nil,
                                   presentation: presentation)
    }

    // Only reset the presentation. The session archive, meter calibration, and
    // saved history remain valid when the next capture uses different settings.
    private func clearWhitePresentation() {
        readingHistory.clearPresentation()
        latestSlitComparison = nil
        slitComparisonResults = nil
        i1ProfilerDisplaySpot = nil
        commandReadoutNotice = nil
    }

    // Calibration can publish Direct USB results while White point is set to a legacy method.
    private var presentingDirectMeasurement: Bool {
        measurementMode == .direct || latestReading?.method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true
    }

    private func directSettingsChanged() {
        guard ready else { return }
        if directStage == nil {
            // Another workflow may be running. Only invalidate the displayed result.
            if presentingDirectMeasurement { clearWhitePresentation() }
            return
        }
        guard canAdjustDirectSpotPatch else { return }
        clearWhitePresentation()
        if directStage == .ready {
            directPatch?.update(rgb: directSpotRGB)
            currentTitle = "Ready · " + directPatchSettings.label
        } else if directStage == .reviewing {
            currentTitle = "Show patch · " + directPatchSettings.label
        }
    }

    var missingCalibrationTools: [ArgyllTool] {
        plannedCommands.map(\.tool).filter { !available.contains($0) }
    }
    var canStart: Bool {
        guard canBeginSession, let plan = try? legacyCalibrationPlan() else { return false }
        return plan.allSatisfy { available.contains($0.tool) }
    }
    var canStartMeasurement: Bool {
        if measurementMode == .direct {
            return canBeginSession
        }
        return canBeginSession && available.contains(measurementMode.tool)
            && (measurementMode != .spot || !showWhitePatch || available.contains(.dispwin))
            && measurementPreviewError == nil
    }
    var hasAdditionalCorrectionFlags: Bool {
        !correctionSettings.extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var usesNativeCorrelation: Bool {
        guard correctionSettings.kind == .ccmx else { return false }
        if correctionSettings.source == .direct { return true }
        guard correctionSettings.source == .files else { return false }
        let hasExtraFlags = hasAdditionalCorrectionFlags
        if !hasExtraFlags, CIEObserver.commandValue(settings.observer) == "1931_2" { return true }
        let reference = correctionSettings.referenceFile.isEmpty ? nil
            : try? MonitorMeasurements(url: URL(fileURLWithPath: correctionSettings.referenceFile))
        if reference?.referenceColorimetry == .i1ProfilerModel { return true }
        guard !hasExtraFlags else { return false }
        return reference?.nativeReferenceObserverID != nil
    }

    private func selectedNativeObserver() throws -> NativeObserver {
        try NativeObserver.resolve(CIEObserver.commandValue(settings.observer), file: settings.selectedObserverFile)
    }
    var correctionCommand: Command? { usesNativeCorrelation ? nil : try? buildCorrectionCommand() }
    var correctionPreviewError: String? {
        do {
            if usesNativeCorrelation { try validateNativeCorrelation() }
            else { _ = try buildCorrectionCommand() }
            return nil
        } catch { return error.localizedDescription }
    }
    var canStartCorrection: Bool {
        canBeginSession
            && (usesNativeCorrelation || available.contains(.ccxxmake)) && correctionPreviewError == nil
    }

    private func validateNativeCorrelation() throws {
        if correctionSettings.source == .files {
            guard !hasAdditionalCorrectionFlags else {
                throw ArgumentError.invalid("i1Profiler reference charts use Studio’s native fitter. Clear Additional ccxxmake flags to continue.")
            }
            try correctionSettings.validateFileInputs()
        }
        _ = try correctionSettings.outputName()
        guard !correctionSettings.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArgumentError.invalid("Enter a description for the matrix.")
        }
    }

    private func buildCorrectionCommand() throws -> Command {
        var draft = correctionSettings
        if draft.displayName.isEmpty {
            let id = NativeDisplayPatch.correctionDisplayID(number: settings.display)
            draft.displayName = draft.source == .instrument
                ? NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == id })?.localizedName ?? displayName
                : displayName
        }
        return try draft.command(display: settings.display, instrument: settings.instrument, observer: settings)
    }

    func startCorrection() {
        guard canStartCorrection else { return }
        if correctionSettings.source == .direct {
            startNativeCorrelationCapture()
            return
        }
        if usesNativeCorrelation {
            startNativeCorrelation()
            return
        }
        do {
            let command = try buildCorrectionCommand()
            let directory = try newSession(kind: "Correction")
            try correctionSettings.copyInputs(to: directory)
            try JSONEncoder().encode(correctionSettings).write(to: directory.appendingPathComponent("correction-settings.json"))
            try JSONEncoder().encode(settings).write(to: directory.appendingPathComponent("settings.json"))
            try command.preview.write(to: directory.appendingPathComponent("commands.txt"), atomically: true, encoding: .utf8)
            correctionDisplayID = correctionSettings.source == .instrument
                ? NativeDisplayPatch.correctionDisplayID(number: settings.display) : nil
            let observer = CIEObserver(rawValue: CIEObserver.commandValue(settings.observer))
            pendingCorrectionObserver = correctionSettings.kind == .ccmx ? observer?.rawValue ?? "custom" : nil
            run([command], directory: directory, correctionOutput: directory.appendingPathComponent(try correctionSettings.outputName()))
            if !running { pendingCorrectionObserver = nil }
        } catch { self.error = error.localizedDescription }
    }

    func startSpectroKitComparison() {
        guard canBeginSession, measurementMode == .direct, spectroKitSpot else { return }
        guard !hasPendingComparison else {
            error = "Save or discard the previous comparison before starting a new one."
            return
        }
        startNativeCorrelationCapture(comparison: comparisonChart)
    }

    func completePairedReference(_ pass: SpectroKitComparison.Reference, in directory: URL) {
        pairedReference = (pass, directory)
        patchProgress = nil
        savePairedReference()
    }

    private func savePairedReference(alternateFolder: URL? = nil) {
        guard let reference = pairedReference else { return }
        do {
            let destination = try alternateFolder.map {
                try newSession(kind: "Paired comparison", root: $0, name: "Meter Comparison")
            } ?? reference.directory
            try JSONEncoder().encode(reference.pass).write(
                to: destination.appendingPathComponent("reference.json", isDirectory: false), options: .atomic)
            if destination != reference.directory {
                pairedReference = (reference.pass, destination)
                currentDirectory = destination
                try? logHandle?.close()
                openSessionLog(destination.appendingPathComponent("comparison.log"))
                do { try logHandle?.write(contentsOf: Data(log.utf8)) }
                catch { logWriteError = error }
            }
            referenceSaveError = nil
            appendLog("Saved reference.json.\n")
            currentTitle = "Reference saved. Remove the i1Pro 3 Plus and connect the Display Plus HL."
            nativeCorrelationStage = .betweenMeters
        } catch {
            if alternateFolder == nil, !FileManager.default.fileExists(atPath: reference.directory.path) {
                referenceSaveError = "The session folder is unavailable. Restore it or choose another folder."
            } else {
                referenceSaveError = error.localizedDescription
            }
            appendLog("Reference save failed. \(error.localizedDescription)\n")
            currentTitle = "Save the i1Pro 3 Plus readings before switching meters"
            nativeCorrelationStage = .referenceSaveFailed
        }
    }

    func retryPairedReferenceSave(in alternateFolder: URL? = nil) {
        guard nativeCorrelationStage == .referenceSaveFailed, quitState == .idle else { return }
        savePairedReference(alternateFolder: alternateFolder)
    }

    func completePairedComparison(_ report: SpectroKitComparison, in directory: URL) {
        pairedResult = PairedResult(report: report, directory: directory)
        page = .measure
        savePairedComparison()
        if let failure = pairedResult?.exportError {
            appendLog("Comparison export failed. \(failure)\n")
        } else {
            appendLog("Saved comparison.csv and comparison.json.\n")
        }
    }

    private func savePairedComparison(alternateFolder: URL? = nil) {
        guard var result = pairedResult, result.csv == nil else { return }
        do {
            // Use a fresh subfolder so a recovery export cannot replace another session.
            let destination = try alternateFolder.map {
                try newSession(kind: "Paired comparison", root: $0, name: "Meter Comparison")
            } ?? result.directory
            result.csv = try result.report.save(in: destination)
            result.exportError = nil
            notice = "Saved \(result.report.direct.rows.count) paired readings · typeA.edr"
        } catch {
            result.exportError = error.localizedDescription
            notice = "Comparison complete · Export pending"
        }
        pairedResult = result
    }

    func retryPairedExport(in alternateFolder: URL? = nil) {
        guard canBeginOperation, hasPendingComparison else { return }
        savePairedComparison(alternateFolder: alternateFolder)
        if let result = pairedResult, let csv = result.csv, result.directory == currentDirectory {
            appendLog("Exported comparison.csv and comparison.json to \(csv.deletingLastPathComponent().path)\n")
            if logWriteError == nil {
                status = "Complete"
                currentTitle = notice ?? "Comparison saved"
            }
        }
    }

    func choosePairedExportFolder() {
        let savingReference = nativeCorrelationStage == .referenceSaveFailed
        guard savingReference || (canBeginOperation && pairedResult != nil) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = savingReference
            ? "Choose where to save the reference and the rest of this comparison."
            : "Choose where to create a folder for the comparison CSV and JSON."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        if savingReference {
            retryPairedReferenceSave(in: folder)
        } else if hasPendingComparison {
            retryPairedExport(in: folder)
        } else if let result = pairedResult {
            do {
                let destination = try newSession(kind: "Paired comparison", root: folder, name: "Meter Comparison")
                reveal(try result.report.save(in: destination))
            } catch { self.error = error.localizedDescription }
        }
    }

    func choosePairedComparison() {
        guard canBeginOperation, !hasPendingComparison else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = outputURL.appendingPathComponent("Meter Comparisons")
        panel.message = "Open comparison.json from a saved paired session to recalculate both references."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openPairedComparison(url)
    }

    private func cancelComparisonLoad() {
        guard let comparisonLoad else { return }
        comparisonLoad.cancel()
        self.comparisonLoad = nil
    }

    func openPairedComparison(_ url: URL) {
        guard canBeginOperation, !hasPendingComparison else { return }
        comparisonLoad?.cancel()
        comparisonLoad = readInBackground({
            try SpectroKitComparison.load(from: url)
        }) { model, result in
            model.comparisonLoad = nil
            guard model.canBeginOperation, !model.hasPendingComparison else { return }
            switch result {
            case .success(let report):
                model.comparisonReference = report.selectedReference
                model.pairedResult = PairedResult(report: report, directory: url.deletingLastPathComponent())
                model.page = .measure
            case .failure(let error):
                model.error = error.localizedDescription
            }
        }
    }

    func clearPairedComparison(discardUnsaved: Bool = false) {
        cancelComparisonLoad()
        guard canBeginOperation, let result = pairedResult, !hasPendingComparison || discardUnsaved else { return }
        if hasPendingComparison, result.directory == currentDirectory, logWriteError == nil {
            currentTitle = "Unsaved comparison discarded"
            status = "Stopped"
            notice = nil
        }
        pairedResult = nil
    }

    private func startNativeCorrelationCapture(comparison: SpectroKitComparison.Chart? = nil) {
        do {
            let paired = comparison != nil
            let screen = try selectedNativeDisplay()
            if paired, try spectroKitCorrection(for: screen) != .studioDisplayXDR {
                throw ArgumentError.invalid("Select Studio Display XDR for the typeA.edr comparison.")
            }
            let draft = paired ? CorrectionSettings() : correctionSettings
            let modeled = draft.referenceColorimetry == .i1ProfilerModel
            let standard = modeled || paired
            let observer = standard ? .standard : try selectedNativeObserver()
            let grid = standard ? NativeSpectralGrid.standard : emissiveSpectralGrid
            let slit = standard ? nil : emissiveSlitProfile
            let presentation = resolvedPatchProtocol(displayName: screen.localizedName)
            try presentation.validateSpectrometerChart(minimumReadings: (comparison?.patches ?? NativeCorrelationChart.patches).count)
            let directory = paired
                ? try newSession(kind: "Paired comparison", root: outputURL.appendingPathComponent("Meter Comparisons"), name: screen.localizedName)
                : try newSession(kind: "Direct USB correction", root: measurementChartsDirectory, name: screen.localizedName)
            try slit?.archive(in: directory)
            let capture = try NativeCorrelationCapture(screen: screen, measurementProtocol: presentation,
                                                       presentation: patchPresentation,
                                                       directory: directory, colorimeterName: paired ? DirectInstrument.displayPlusHL.rawValue : correlationColorimeter.rawValue,
                                                       settings: draft, bypassCurves: !paired && bypassCorrectionCalibration,
                                                       reference: directMeter, referenceGrid: grid,
                                                       slitFunction: slit?.function, observer: observer,
                                                       colorimeter: directColorimeter, comparisonChart: comparison,
                                                       onCancel: { [weak self] in self?.stop() })
            if paired {
                clearWhitePresentation()
                pairedResult = nil
            } else {
                resetCorrectionProgress()
                pendingCorrectionObserver = nil
                correlationResult = nil; correlationReportURL = nil; correlationWhiteCheck = nil; correlationSpotWhite = nil
                correlationChartsURL = directory
            }
            nativeCorrelationCapture = capture
            running = true; cancelled = false; sessionFailure = nil
            currentDirectory = directory; currentTitle = "Connect the i1Pro3 Plus and place it on its calibration tile"
            status = "Running"; error = nil; notice = nil; log = ""; patchProgress = nil
            stageIndex = 0; stageCount = 0
            let logURL = directory.appendingPathComponent(paired ? "comparison.log" : "correlation.log")
            openSessionLog(logURL)
            if let comparison {
                appendLog("Paired comparison · \(comparison.title) · \(presentation.id) · current calibration\n")
                appendLog("Initial i1Pro reference · \(comparisonReference.rawValue) · both calculations exported\n")
                appendLog("CIE 1931 2° · i1Pro 3 Plus at 10 nm · Display Plus HL via SpectroKit typeA.edr\n")
            } else {
                appendLog("CCMX patch settings for both meters and the white check · \(presentation.id)\n")
                appendLog(bypassCorrectionCalibration ? "CCMX capture requested linear display curves for all three passes.\n"
                                                      : "CCMX capture uses the current display calibration.\n")
                if modeled { appendLog("CCMX reference: i1Profiler model · Standard 10 nm · CIE 1931 2°\n") }
            }
            awakeToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                               reason: "Capture paired monitor charts")
            nativeCorrelationStage = .tile
        } catch { self.error = error.localizedDescription }
    }

    func calibrateNativeCorrelationMeter() {
        let verifying = nativeCorrelationStage == .verificationTile
        guard nativeCorrelationStage == .tile || verifying, let capture = nativeCorrelationCapture else { return }
        nativeCorrelationStage = .calibrating
        error = nil
        currentTitle = "Calibrate the i1Pro3 Plus"
        runNativeCorrelationCapture {
            let report: NativeI1Pro3Plus.CalibrationReport
            do {
                try await capture.connectReference()
                report = try await capture.calibrateReference()
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                self.retryTileCalibration(error, correlation: verifying ? .verificationTile : .tile)
                return
            }
            try Task.checkCancellation()
            self.appendLog(report.summary + "\n")
            try capture.showAlignment()
            self.currentTitle = "Center the i1Pro3 Plus on the white patch"
            self.nativeCorrelationStage = verifying ? .verificationReady : .referenceReady
        }
    }

    func measureNativeCorrelationReference() {
        guard nativeCorrelationStage == .referenceReady, let capture = nativeCorrelationCapture else { return }
        nativeCorrelationStage = .readingReference
        runNativeCorrelationCapture {
            let pass = try await capture.measureReference {
                self.updateNativeCorrelationProgress("Reference", completed: $0, total: $1)
            }
            if let pass {
                self.completePairedReference(pass, in: capture.directory)
                return
            }
            self.appendLog("Saved reference.ti3.\n")
            self.patchProgress = nil
            self.currentTitle = "Reference chart saved. Return the i1Pro3 Plus to its tile for the white check."
            self.nativeCorrelationStage = .verificationTile
        }
    }

    func verifyNativeCorrelationReferenceWhite() {
        guard nativeCorrelationStage == .verificationReady, let capture = nativeCorrelationCapture else { return }
        nativeCorrelationStage = .readingVerification
        currentTitle = "Measure three independent white readings"
        runNativeCorrelationCapture {
            let check = try await capture.verifyReferenceWhite()
            self.appendLog("Chart and independent reference white agree (\(check.differenceDescription)).\n")
            self.currentTitle = "Reference white verified. Remove the i1Pro3 Plus."
            self.nativeCorrelationStage = .betweenMeters
        }
    }

    func showNativeCorrelationColorimeterPatch() {
        guard nativeCorrelationStage == .betweenMeters, let capture = nativeCorrelationCapture else { return }
        do {
            try capture.showAlignment()
            currentTitle = "Move the \(capture.colorimeterName) to the same center mark"
            nativeCorrelationStage = .colorimeterReady
        } catch {
            nativeCorrelationStage = .stopping
            Task { await finishNativeCorrelationCapture(error: error.localizedDescription) }
        }
    }

    func measureNativeCorrelationColorimeter() {
        guard nativeCorrelationStage == .colorimeterReady, let capture = nativeCorrelationCapture else { return }
        nativeCorrelationStage = .readingColorimeter
        error = nil
        runNativeCorrelationCapture {
            let reference = self.pairedReference
            let comparison: SpectroKitComparison?
            do {
                if capture.comparisonChart != nil {
                    guard let reference else { throw ArgumentError.invalid("Measure the reference chart first.") }
                    comparison = try await capture.measureSpectroKit(reference: reference.pass, selectedReference: self.comparisonReference) {
                        self.updateNativeCorrelationProgress("Display Plus HL", completed: $0, total: $1)
                    }
                } else {
                    comparison = nil
                    try await capture.measureColorimeter { self.updateNativeCorrelationProgress("Colorimeter", completed: $0, total: $1) }
                }
            } catch let failure as NativeDisplayRestoreError {
                throw failure
            } catch {
                await capture.closeColorimeter()
                try Task.checkCancellation()
                try capture.showAlignment()
                self.error = error.localizedDescription
                self.patchProgress = nil
                self.currentTitle = "Check the colorimeter and retry its chart"
                self.nativeCorrelationStage = .colorimeterReady
                return
            }
            if let comparison, let reference {
                try Task.checkCancellation()
                self.completePairedComparison(comparison, in: reference.directory)
                await self.finishNativeCorrelationCapture()
                return
            }
            self.appendLog("Saved colorimeter.ti3.\n")
            self.nativeCorrelationStage = .fitting
            self.currentTitle = "Fit and validate the CCMX"
            self.patchProgress = nil
            let result = try capture.fit()
            self.correlationResult = result.fit
            self.correlationWhiteCheck = result.white
            self.correlationSpotWhite = result.spot
            self.appendLog("Corrected colorimeter white agrees with the independent reference (\(result.spot.differenceDescription)).\n")
            self.correlationReportURL = result.validation
            self.pendingCorrectionURL = result.matrix
            await self.finishNativeCorrelationCapture()
        }
    }

    private func updateNativeCorrelationProgress(_ meter: String, completed: Int, total: Int) {
        currentTitle = "\(meter) patches · \(min(completed + 1, total)) of \(total)"
        patchProgress = Double(completed) / Double(total)
    }

    private func runNativeCorrelationCapture(_ operation: @escaping @MainActor () async throws -> Void) {
        nativeCorrelationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.nativeCorrelationTask = nil }
            do {
                try Task.checkCancellation()
                try await operation()
                if Task.isCancelled, self.nativeCorrelationStage != nil {
                    await self.finishNativeCorrelationCapture()
                }
            } catch {
                self.recordDisplayRestoreFailure(error)
                let message = self.cancelled && !(error is NativeDisplayRestoreError) ? nil : error.localizedDescription
                await self.finishNativeCorrelationCapture(error: message)
            }
        }
    }

    private func finishNativeCorrelationCapture(error message: String? = nil) async {
        await nativeCorrelationCapture?.close()
        pairedReference = nil
        referenceSaveError = nil
        confirmingReferenceDiscard = false
        nativeCorrelationCapture = nil
        nativeCorrelationStage = nil
        patchProgress = nil
        if let message {
            error = message
            appendLog("Native correlation stopped. \(message)\n")
        }
        finish(success: message == nil && !cancelled)
        if status == "Complete", hasPendingComparison, pairedResult?.directory == currentDirectory {
            status = "Complete with warnings"
        }
    }

    private func startNativeCorrelation() {
        do {
            let draft = correctionSettings
            let display = draft.displayName.isEmpty ? ((try? selectedNativeDisplay().localizedName) ?? displayName) : draft.displayName
            let directory = try newSession(kind: "Monitor correlation")
            try draft.copyInputs(to: directory)
            try JSONEncoder().encode(draft).write(to: directory.appendingPathComponent("correction-settings.json"))
            let destination = directory.appendingPathComponent(try draft.outputName())
            let report = directory.appendingPathComponent("near-black-validation.csv")
            let technology = ["l": "LCD", "o": "OLED", "c": "CRT", "m": "Plasma"][draft.technology] ?? ""
            resetCorrectionProgress()
            pendingCorrectionObserver = nil
            correlationResult = nil; correlationReportURL = nil; correlationWhiteCheck = nil; correlationSpotWhite = nil; correlationChartsURL = nil
            running = true; cancelled = false; sessionFailure = nil
            currentDirectory = directory; currentTitle = "Fit monitor correction"
            status = "Running"; error = nil; notice = nil; log = ""
            let logURL = directory.appendingPathComponent("correlation.log")
            openSessionLog(logURL)
            appendLog("Fitting a native 3×3 matrix from paired absolute XYZ. Neutral patches at 0–10% are reserved for validation.\n")
            let work = Task.detached(priority: .userInitiated) {
                let reference = try MonitorMeasurements(url: directory.appendingPathComponent("reference.ti3"))
                let colorimeter = try MonitorMeasurements(url: directory.appendingPathComponent("colorimeter.ti3"))
                let result = try MonitorCorrelation(reference: reference, colorimeter: colorimeter)
                let matrix = try result.ccmx(name: draft.name, display: display, technology: technology,
                                             refresh: draft.refresh, reference: reference, colorimeter: colorimeter)
                _ = try CorrectionDocument(text: matrix)
                return (result, matrix)
            }
            correlationTask = Task { [weak self] in
                guard let self else { return }
                defer { self.correlationTask = nil }
                do {
                    let (result, matrix) = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    try Task.checkCancellation()
                    let document = try CorrectionDocument(text: matrix)
                    let referenceDirectory = URL(fileURLWithPath: draft.referenceFile).deletingLastPathComponent()
                    if let identifier = document.referenceSlitFunctionID {
                        let profile = SlitFunctionProfile.matching(identifier, in: referenceDirectory, selected: self.emissiveSlitProfile)
                        try profile?.archive(in: directory)
                    }
                    try result.validationCSV.write(to: report, atomically: true, encoding: .utf8)
                    try matrix.write(to: destination, atomically: true, encoding: .utf8)
                    self.correlationResult = result; self.correlationReportURL = report
                    self.pendingCorrectionURL = destination
                    self.appendLog("Fit patches: \(result.fitPatchCount). Near-black validation patches within the reference range: \(result.validationCount) of \(result.validation.count).\n")
                    self.finish(success: true)
                } catch {
                    if !self.cancelled {
                        self.error = error.localizedDescription
                        self.appendLog("Correlation failed. \(error.localizedDescription)\n")
                    }
                    self.finish(success: false)
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    func sendCorrectionChoice(_ choice: Int) {
        guard correctionSession, correctionMenuReady, (1...4).contains(choice), choice != 3 || correctionCanSave else { return }
        send(String(choice))
    }

    func selectCorrectionInstrument(_ instrument: DeviceChoice) {
        guard correctionSession, correctionInstrumentChoices.contains(instrument) else { return }
        send(String(instrument.id))
    }

    private func resetCorrectionProgress() {
        correctionMenuReady = false; correctionCanSave = false
        correctionProgress = CorrectionProgress(); correctionInstrumentChoices = []
        correctionSaved = false; correctionSaveRequested = false
        correctionMeasuring = false
        publishedCorrectionURL = nil
    }

    private var correctionApplication: NSRunningApplication? {
        guard let pid = runner.processIdentifier else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    private func revealCorrectionMenu() {
        correctionMeasuring = false
        // Argyll's borderless window can cover Studio even after Argyll returns to the terminal menu.
        correctionApplication?.hide()
        showConsole = true
        if let window = NSApp?.mainWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func updateCorrectionAlignment() {
        guard let display = correctionDisplayID, !cancelled, correctionAlignmentRelease == nil else { return }
        if !CorrectionMenu.awaitsScreenPlacement(in: String(correctionOutputSinceInput.suffix(500))) {
            if let patch = correctionAlignmentPatch {
                patch.close()
                correctionAlignmentPatch = nil
            }
            return
        }
        guard correctionAlignmentPatch == nil,
              let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else { return }
        // Argyll places its positioning window at screen-saver level.
        let level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        correctionAlignmentPatch = NativeDisplayPatch(screen: screen, level: 1, measurementProtocol: .legacy,
                                                      presentation: patchPresentation, showsAlignmentTarget: true, windowLevel: level)
    }

    private func clearCorrectionAlignment() {
        correctionAlignmentRelease?.cancel()
        correctionAlignmentRelease = nil
        if let patch = correctionAlignmentPatch {
            patch.close()
            correctionAlignmentPatch = nil
        }
        correctionOutputSinceInput = ""
    }

    var correctionNextInstruction: String {
        if correctionSaved { return "Correction saved. Choose Finish / Exit to finish and open the checked file." }
        if correctionSettings.kind == .ccss {
            return correctionCanSave ? "Reference readings complete. Choose Save correction, then Finish / Exit. No second meter is needed."
                : "Use the i1Pro3 Plus reference spectrometer. Select that meter, then choose Measure patches. No colorimeter is needed to create a CCSS."
        }
        if correctionCanSave || (correctionProgress.referenceMeasured && correctionProgress.colorimeterMeasured) {
            return "Both meters have finished. Choose Save correction, then Finish / Exit."
        }
        if correctionProgress.referenceMeasured {
            return "i1Pro3 Plus readings complete. Next: select the i1Display Pro (target colorimeter), then choose Measure patches. Save stays unavailable until this second set is complete."
        }
        if correctionProgress.colorimeterMeasured {
            return "Colorimeter readings complete. The reference readings are still missing: select the i1Pro3 Plus, then choose Measure patches."
        }
        return "First use the i1Pro3 Plus reference spectrometer: select that meter, then choose Measure patches. After it finishes, switch to the i1Display Pro and measure the same patches."
    }

    var visibleSavedCorrectionURL: URL? {
        (correctionSession || nativeCorrelationStage != nil) && !correctionSaved ? nil : savedCorrectionURL
    }

    var correctionsDirectory: URL { outputURL.appendingPathComponent("Corrections", isDirectory: true) }
    var measurementChartsDirectory: URL { correctionsDirectory.appendingPathComponent("Measurement Charts", isDirectory: true) }

    private func publishCorrection(_ source: URL) throws -> URL {
        let document = try CorrectionDocument(url: source)
        if document.kind == .ccmx, let observer = pendingCorrectionObserver, document.metadata["OBSERVER"] != observer {
            guard document.metadata["OBSERVER"] == nil, let end = document.text.firstIndex(where: \.isNewline) else {
                throw ArgumentError.invalid("The CCMX observer does not match the selected correction observer.")
            }
            let insertion = document.text.index(after: end)
            var text = document.text
            let declaration = document.text.contains("KEYWORD \"OBSERVER\"") ? "" : "KEYWORD \"OBSERVER\"\n"
            text.insert(contentsOf: declaration + "OBSERVER \"\(observer)\"\n", at: insertion)
            _ = try CorrectionDocument(text: text)
            try text.write(to: source, atomically: true, encoding: .utf8)
        }
        do {
            let data = try Data(contentsOf: source)
            if let publishedCorrectionURL, (try? Data(contentsOf: publishedCorrectionURL)) == data {
                return publishedCorrectionURL
            }
            try FileManager.default.createDirectory(at: correctionsDirectory, withIntermediateDirectories: true)
            try copyCorrectionSlitProfile(for: source, into: correctionsDirectory)
            let stem = source.deletingPathExtension().lastPathComponent
            for index in 1...10_000 {
                let name = index == 1 ? stem : "\(stem)-\(index)"
                let destination = correctionsDirectory.appendingPathComponent(name).appendingPathExtension(source.pathExtension)
                do {
                    try FileManager.default.copyItem(at: source, to: destination)
                    publishedCorrectionURL = destination
                    return destination
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    continue
                }
            }
            throw ArgumentError.invalid("No unused correction filename was available.")
        } catch {
            appendLog("\n[Could not copy correction to Corrections: \(error.localizedDescription)]\n")
            return source
        }
    }

    private func copyCorrectionSlitProfile(for source: URL, into directory: URL) throws {
        guard let id = try CorrectionDocument(url: source).referenceSlitFunctionID else { return }
        let profile = SlitFunctionProfile.matching(id, in: source.deletingLastPathComponent(), selected: emissiveSlitProfile)
        try profile?.archiveBesideCorrections(in: directory)
    }

    private func validatedCorrectionURL(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard let document = try? CorrectionDocument(url: url),
              document.kind.fileExtension == url.pathExtension.lowercased() else { return nil }
        return url
    }

    private func updateSavedCorrectionLocation(_ url: URL) {
        let savedURL = url.standardizedFileURL
        savedCorrectionURL = savedURL
        defaults.set(savedURL.path, forKey: "lastSavedCorrectionPath")
    }

    private func recordSavedCorrection(_ url: URL) {
        updateSavedCorrectionLocation(url)
        appendLog("\n[Saved correction: \(url.standardizedFileURL.path)]\n")
    }

    func showCorrectionHelp() {
        guard !running, !detecting else { return }
        expertTool = .ccxxmake; expertArguments = "-??"; page = .advanced
        loadHelp(extended: true)
    }

    func refresh(discoverLegacy: Bool = true) {
        guard canBeginOperation else { return }
        available = ToolLocator.available(in: binURL)
        refreshProfiles()
        if !discoverLegacy {
            if measurementMode == .native { measurementMode = .direct }
            return
        }
        guard available.contains(.dispcal) else {
            discovery = Discovery(help: "")
            if measurementMode == .native { measurementMode = .direct }
            return
        }
        detecting = true; probeOverflow = false; probeLog = ""
        let token = UUID(); probeID = token
        do {
            try probe.start(executable: binURL.appendingPathComponent("dispcal"), arguments: ["-?"], directory: FileManager.default.homeDirectoryForCurrentUser,
                output: { [weak self] in self?.receiveProbe($0, help: false) }, completion: { [weak self] _ in
                    guard let self else { return }
                    self.detecting = false
                    guard !self.probeOverflow else { return }
                    self.discovery = Discovery(help: self.probeLog)
                    if !self.discovery.displays.contains(where: { $0.id == self.settings.display }), let first = self.discovery.displays.first { self.settings.display = first.id }
                    if !self.hasInstrument, let preferred = self.discovery.preferredInstrument { self.settings.instrument = preferred }
                })
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.detecting, self.probeID == token else { return }; self.probe.cancel()
            }
        } catch { detecting = false; self.error = error.localizedDescription }
    }

    func loadHelp(extended: Bool = false) {
        guard canBeginOperation else { return }
        detecting = true; probeOverflow = false; helpText = ""
        helpFlag = extended ? "-??" : "-?"
        let token = UUID(); probeID = token
        do {
            try probe.start(executable: binURL.appendingPathComponent(expertTool.rawValue), arguments: [helpFlag], directory: FileManager.default.homeDirectoryForCurrentUser,
                output: { [weak self] in self?.receiveProbe($0, help: true) }, completion: { [weak self] _ in self?.detecting = false })
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.detecting, self.probeID == token else { return }; self.probe.cancel()
            }
        } catch { detecting = false; helpText = error.localizedDescription }
    }

    func startCalibration() {
        guard canStart else { return }
        do {
            let plan = try legacyCalibrationPlan()
            guard checkRequiredTools(for: plan) else { return }
            let directory = try newSession(kind: "Calibration")
            try JSONEncoder().encode(settingsForLegacyCalibration).write(to: directory.appendingPathComponent("settings.json"))
            try plan.map(\.preview).joined(separator: "\n").write(to: directory.appendingPathComponent("commands.txt"), atomically: true, encoding: .utf8)
            lastProfile = nil
            run(plan, directory: directory)
        } catch { self.error = error.localizedDescription }
    }

    func importI1ProfilerReference(_ url: URL) {
        do {
            let data = try MeasurementFile.read(url, maximum: 16_777_216, label: "i1Profiler measurement")
            i1ProfilerReference = try I1ProfilerDisplayReference(data: data)
            i1ProfilerReferenceName = url.lastPathComponent
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func chooseI1ProfilerReference() {
        let panel = NSOpenPanel()
        panel.message = "Choose an i1Profiler Display Measurements file."
        panel.allowedContentTypes = [UTType(filenameExtension: "dmxf") ?? .xml]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importI1ProfilerReference(url)
    }

    func clearI1ProfilerReference() {
        i1ProfilerReference = nil
        i1ProfilerReferenceName = nil
    }

    func i1ProfilerReferenceMatches(forChart: Bool) -> [I1ProfilerDisplayReference.Comparison] {
        guard let reference = i1ProfilerReference else { return [] }
        if forChart {
            guard let report = nativeMonitorReport else { return [] }
            let standard = report.observer?.isStandard != false
            let patches = (report.profileChart + report.holdout).compactMap { patch -> MonitorPatchReading? in
                guard let xyz = patch.standardXYZ ?? (standard ? patch.xyz : nil) else { return nil }
                return MonitorPatchReading(rgb: patch.rgb, xyz: xyz)
            }
            let range = report.meter == DirectInstrument.spectrometer.rawValue ? NativeI1Pro3Plus.displayLuminanceRange : nil
            return reference.compare(patches, luminanceRange: range)
        }
        guard let spot = i1ProfilerDisplaySpot, spot.id == latestReading?.id else { return [] }
        return reference.compare(spot.patches, luminanceRange: spot.range)
    }

    var canStartNativeMeasurement: Bool {
        canBeginSession
    }

    var canStartNativeCalibration: Bool {
        canStartNativeMeasurement && (!nativeWorkflowKind.includesCalibration || !i1ProfilerWhiteTargetNeedsStandardObserver)
    }

    var profileTimingWarning: String? {
        guard nativeWorkflowKind == .calibrateAndProfile, directInstrument.isColorimeter,
              !checkingInstalledProfile, let screen = try? selectedNativeDisplay(),
              NativeProfileAssignment.usesColorSyncGamma(NativeDisplayPatch.id(of: screen)) else { return nil }
        let d65 = useI1ProfilerWhiteTarget ? i1ProfilerWhiteTarget == .d65 : nativeWhitePoint == .d65
        return d65 ? resolvedPatchProtocol(displayName: screen.localizedName).installedVerificationWarning : nil
    }

    // The file open in Corrections can differ from the one selected for measurement.
    // Read metadata when the selection changes, never on each SwiftUI redraw.
    private func refreshSelectedCorrectionPatch() {
        let url = URL(fileURLWithPath: settings.correction).standardizedFileURL
        guard !settings.correction.isEmpty, url.pathExtension.lowercased() == "ccmx" else {
            selectedCorrectionPatchID = nil
            return
        }
        let document = url == inspectedCorrectionURL ? correctionDocument : try? CorrectionDocument(url: url)
        selectedCorrectionPatchID = document?.referencePatchProtocolID
    }

    var correctionPatchWarning: String? {
        guard nativeCorrectionURL != nil, !checkingInstalledProfile, !ambientSession, !reflectiveSession,
              let id = selectedCorrectionPatchID, let reference = DirectPatchProtocol(id: id) else { return nil }
        let current = nativeOptions?.measurementProtocol ?? directPatchSettings.presentation
        guard reference != current else { return nil }
        return "The CCMX was measured at \(reference.label). This run uses \(current.label). Match the patch settings or capture a new CCMX for a closer comparison."
    }

    var nativeCorrectionURL: URL? {
        guard directInstrument.isColorimeter, !settings.correction.isEmpty else { return nil }
        return URL(fileURLWithPath: settings.correction)
    }

    func startNativeCalibration() {
        guard canStartNativeCalibration else { return }
        if nativeWorkflowKind == .greyscale {
            startDirectMeasurement(calibrationGreyscale: true)
            return
        }
        let name = settings.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 160 else { error = "Enter a profile name of up to 160 characters."; return }
        let brightness = settings.luminance.trimmingCharacters(in: .whitespacesAndNewlines)
        let y = Double(brightness)
        if nativeWorkflowKind.includesCalibration, !brightness.isEmpty, y.map({ $0 > 1 && $0 <= 10_000 }) != true {
            error = "Enter a target Y greater than 1 and at most 10,000 or leave it blank for the maximum at this white point."
            return
        }
        do {
            let observer = try selectedNativeObserver()
            if directInstrument.isColorimeter, nativeWorkflowKind.includesProfile, !observer.identity.isStandard {
                throw ArgumentError.invalid("Use the i1Pro 3 Plus to build a CIE 1931 ICC while calibrating under an alternate observer.")
            }
            let target: MonitorCalibrationTarget?
            if !nativeWorkflowKind.includesCalibration {
                target = nil
            } else if useI1ProfilerWhiteTarget {
                target = MonitorCalibrationTarget(luminance: y, i1ProfilerWhitePoint: i1ProfilerWhiteTarget, tone: nativeTone)
            } else {
                target = try MonitorCalibrationTarget(luminance: y, whitePoint: nativeWhitePoint, tone: nativeTone,
                                                      whiteChromaticity: observer.whiteChromaticity(nativeWhitePoint))
            }
            let grid = directInstrument == .spectrometer ? emissiveSpectralGrid : nil
            let slit = directInstrument == .spectrometer ? emissiveSlitProfile?.function : nil
            let screen = try selectedNativeDisplay()
            let presentation = resolvedPatchProtocol(displayName: screen.localizedName)
            if directInstrument == .spectrometer {
                try presentation.validateSpectrometerChart(minimumReadings: MonitorCharacterization.chart.count
                                                            + MonitorCharacterization.holdout.count)
            }
            startDirectMeasurement(options: NativeMonitorOptions(displayID: NativeDisplayPatch.id(of: screen),
                                                                 measurementProtocol: presentation, name: name, target: target,
                                                                 buildProfile: nativeWorkflowKind.includesProfile,
                                                                 bypassCurves: useProfileCurveBypass, spectralGrid: grid,
                                                                 slitFunction: slit, observer: observer, exposure: nativeDisplayExposure))
        } catch { self.error = error.localizedDescription }
    }

    func startWhiteMeasurement() {
        guard canBeginSession else { return }
        if measurementMode == .direct {
            startDirectMeasurement(spectroKit: spectroKitSpot)
            return
        }
        if measurementMode != .spot {
            do {
                let command = try buildMeasurementCommand()
                let directory = try newSession(kind: "Display report")
                clearWhitePresentation()
                activeMeasurementMode = measurementMode
                run([command], directory: directory, white: true)
            } catch { self.error = error.localizedDescription }
            return
        }
        do {
            let command = try buildMeasurementCommand()
            let directory = try newSession(kind: "White point")
            clearWhitePresentation()
            spotLine = ""
            skippingSpotLine = false
            awaitingSpotResult = false
            missedSpotResult = false
            spotInstrument = nil
            whiteRecordID = nil
            commandReadoutNotice = SpotreadReadoutPolicy(arguments: command.arguments).notice
            activeMeasurementMode = .spot
            run([command], directory: directory, white: true)
        } catch { self.error = error.localizedDescription }
    }

    // Wait to launch spotread (including -O) until dispwin has
    // announced its white patch and the display has had time to settle.
    private func startWhitePatch(in directory: URL) {
        currentTitle = "Preparing white patch"
        let patch = settings.whitePatch()
        var tail = ""
        var announced = false
        patchStartup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.failSession("The white patch did not become ready. Check the display and dispwin output.")
        }
        do {
            try patchRunner.start(executable: binURL.appendingPathComponent(patch.tool.rawValue),
                                  arguments: patch.arguments, directory: directory, output: { [weak self] text in
                guard let self, self.currentDirectory == directory, self.running else { return }
                self.appendLog("[white patch] " + text)
                guard !announced, self.patchStartup != nil else { return }
                let output = tail + text
                tail = String(output.suffix(256))
                guard output.range(of: #"(?im)^[ \t]*Patch no 1 color[ \t]+1(?:\.0+)?[ \t]+1(?:\.0+)?[ \t]+1(?:\.0+)?[ \t]*[\r\n]"#,
                                   options: .regularExpression) != nil else { return }
                announced = true
                self.patchStartup?.cancel()
                self.patchStartup = Task { [weak self] in
                    do { try await Task.sleep(for: NativePatchProtocol.settlingTime) } catch { return }
                    guard let self, self.running, self.currentDirectory == directory,
                          self.patchRunner.isRunning, !self.cancelled, self.sessionFailure == nil else { return }
                    self.patchStartup = nil
                    self.nextCommand()
                }
            }, completion: { [weak self] code in
                guard let self, self.currentDirectory == directory, self.running, self.whiteSession,
                      !self.cancelled, self.sessionFailure == nil else { return }
                self.failSession("The white patch closed (exit \(code)). Measurement has been stopped. Check the selected display and start a new session to reopen the patch.")
            })
            patchRunner.send("\n") { [weak self] success in
                guard let self, !success, self.currentDirectory == directory, !self.cancelled else { return }
                self.failSession("The white patch could not accept its start command.")
            }
        } catch { failSession(error.localizedDescription) }
    }

    func startReflectiveMeasurement() {
        guard canStartNativeMeasurement else { return }
        startDirectMeasurement(kind: .swatch)
    }

    func startAmbientMeasurement() {
        guard canStartNativeMeasurement else { return }
        startDirectMeasurement(kind: .ambient)
    }

    private func startDirectMeasurement(options: NativeMonitorOptions? = nil, kind: DirectMeasurementKind = .display,
                                        calibrationGreyscale: Bool = false, spectroKit: Bool = false) {
        do {
            let observer = try spectroKit ? NativeObserver.standard : options?.observer ?? selectedNativeObserver()
            let correctionURL = kind == .display && !spectroKit ? nativeCorrectionURL : nil
            let correction = try correctionURL.map { url in
                let document: CorrectionDocument
                do { document = try CorrectionDocument(url: url) }
                catch { throw ArgumentError.invalid("Could not read the selected correction \(url.lastPathComponent). Choose it again or clear it.") }
                guard url.pathExtension.lowercased() == "ccmx", document.kind == .ccmx else {
                    throw ArgumentError.invalid("Direct USB colorimeter measurements require a .ccmx correction.")
                }
                try document.validateNativeObserver(observer.identity)
                guard document.metadata["DISPLAY_TYPE_BASE_ID"] == "1", document.metadata["DISPLAY_TYPE_REFRESH"] != "YES",
                      directInstrument.acceptsNativeCorrectionInstrument(document) else {
                    throw ArgumentError.invalid("Choose a CCMX for the \(directInstrument.rawValue)’s non-refresh base mode (1).")
                }
                return (url: url, document: document)
            }
            if kind == .display, directInstrument.isColorimeter, !observer.identity.isStandard, correction == nil {
                throw ArgumentError.invalid("Use the i1Pro 3 Plus or apply a Direct USB CCMX for the selected observer.")
            }
            let directory: URL
            switch kind {
            case .swatch: directory = try newSession(kind: "Printed swatches", name: "Printed swatches")
            case .ambient: directory = try newSession(kind: "Ambient light", name: "Ambient light")
            case .display:
                directory = try newSession(kind: options == nil ? "Direct USB" : "Native monitor calibration",
                                           name: calibrationGreyscale ? "Greyscale" : nil)
            }
            let instrument = kind == .display ? directInstrument : .spectrometer
            let mode: SlitFunction.Mode
            switch kind {
            case .display: mode = .emissive
            case .ambient: mode = .ambient
            case .swatch: mode = .init(condition: reflectiveCondition)
            }
            let slitProfile = instrument == .spectrometer ? slitProfiles[mode] : nil
            if kind == .swatch {
                for condition in ReflectiveCondition.allCases {
                    try slitProfiles[.init(condition: condition)]?.archive(in: directory)
                }
            } else {
                try slitProfile?.archive(in: directory)
            }
            if options != nil, let correction, let id = correction.document.referenceSlitFunctionID {
                let profile = SlitFunctionProfile.matching(id, in: correction.url.deletingLastPathComponent(),
                                                          selected: emissiveSlitProfile)
                try profile?.archive(in: directory)
            }
            directCorrection = correction
            if let correction { selectedCorrectionPatchID = correction.document.referencePatchProtocolID }
            directObserver = observer
            nativeOptions = options
            calibrationGreyscaleActive = calibrationGreyscale
            nativeWorkflowActive = options != nil || calibrationGreyscale
            directMeasurementKind = kind
            switch kind {
            case .swatch:
                reflectiveDirectory = directory
                reflectiveReadings = []
                currentSwatch = nil
                densityPaper = nil
                showConsole = false
            case .ambient:
                ambientDirectory = directory
                ambientReadings = []
                currentAmbientReading = nil
                showConsole = false
            case .display:
                clearWhitePresentation()
                sessionArchive = SessionReadingArchive()
            }
            if options != nil {
                lastProfile = nil; nativeMonitorReport = nil; nativeMonitorFolder = nil
                nativeInstalledProfileReport = nil; nativeInstalledProfileFolder = nil
            }
            running = true; cancelled = false; sessionFailure = nil
            currentDirectory = directory
            currentTitle = "Connect the \(instrument.rawValue)"
            status = "Running"; error = nil; notice = nil
            stageIndex = 0; stageCount = 0; spectraArchive = SpectraArchive(); log = ""; patchProgress = nil
            let logURL = directory.appendingPathComponent("native-meter.log")
            openSessionLog(logURL)
            awakeToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                               reason: "Direct USB measurement")
            directStage = .opening
            runDirectOperation {
                if instrument == .spectrometer {
                    let meter = try await self.directMeter.connect()
                    try Task.checkCancellation()
                    self.appendLog("Connected to i1Pro3 Plus \(meter.serial), firmware \(meter.firmware).\n")
                    if let slitProfile {
                        try slitProfile.function.validate(meterSerial: meter.serial, mode: mode)
                        self.appendLog("Slit-function profile \(slitProfile.function.identifier).\n")
                    }
                    self.directSpectrometerIdentity = meter
                    if kind != .display {
                        self.watchMeterAperture()
                    }
                    self.currentTitle = "Place the spectrometer on its calibration tile"
                    self.directStage = .tile
                } else if spectroKit {
                    let screen = try self.selectedNativeDisplay()
                    let display = NativeDisplayPatch.id(of: screen)
                    let correction = try self.spectroKitCorrection(for: screen)
                    let meter = try await SpectroKitSpot.connect(correction: correction)
                    try Task.checkCancellation()
                    let current = try self.selectedNativeDisplay()
                    guard display == NativeDisplayPatch.id(of: current),
                          try self.spectroKitCorrection(for: current) == correction else {
                        throw ArgumentError.invalid("The selected display changed. Restart the SpectroKit session.")
                    }
                    self.spectroKitMeter = meter
                    self.directColorimeterSerial = meter.serial
                    self.appendLog("SpectroKit · Display Plus HL · CIE 1931 2° · EDR " + meter.edr + "\n")
                    try self.showDirectPatch()
                } else {
                    let firmware = try await self.directColorimeter.connect()
                    self.directColorimeterSerial = await self.directColorimeter.serialNumber
                    try Task.checkCancellation()
                    self.appendLog("Connected to \(self.directInstrument.rawValue), firmware \(firmware).\n")
                    try self.showDirectPatch()
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    func retryTileCalibration(_ failure: Error, correlation: NativeCorrelationStage? = nil) {
        error = failure.localizedDescription
        appendLog("Calibration rejected. \(failure.localizedDescription)\n")
        switch failure {
        case TileCalibrationError.storage:
            currentTitle = "Check session folder access and free disk space, then retry"
        case TileCalibrationError.configuration:
            currentTitle = "Check the meter and its calibration settings before retrying"
        case TileCalibrationError.connection:
            currentTitle = "Reconnect the original spectrometer and retry"
        case TileCalibrationError.reference, is ReflectiveCalibrationRequired:
            currentTitle = "Reseat the meter and calibrate again"
        default:
            currentTitle = "Check the calibration error and retry"
        }
        if let correlation {
            nativeCorrelationStage = correlation
        } else {
            directStage = .tile
        }
    }

    func calibrateDirectMeter() {
        guard directStage == .tile, let directory = currentDirectory else { return }
        if ambientSession { ambientLiftedFromTile = false; ambientDiffuserConfirmed = false }
        directStage = .calibrating
        currentTitle = reflectiveSession ? "Measure the white calibration tile" : "Calibrate wavelength and dark reference"
        error = nil
        let condition = reflectiveCondition
        runDirectOperation {
            let report: NativeI1Pro3Plus.CalibrationReport
            do {
                if self.ambientSession {
                    report = try await self.directMeter.calibrateAmbient(diagnosticsDirectory: directory)
                } else if self.reflectiveSession {
                    report = try await self.directMeter.calibrateReflection(condition: condition, diagnosticsDirectory: directory)
                } else {
                    if self.checkingInstalledProfile {
                        let meter: NativeI1Pro3Plus.Identity
                        do { meter = try await self.directMeter.connect() }
                        catch {
                            if error is CancellationError || error is TileCalibrationError { throw error }
                            throw TileCalibrationError.connection(error.localizedDescription)
                        }
                        do { try self.pendingNativeProfileCheck?.slitFunction?.validate(meterSerial: meter.serial) }
                        catch { throw TileCalibrationError.configuration(error.localizedDescription) }
                    }
                    report = try await self.directMeter.calibrate(diagnosticsDirectory: directory)
                }
            } catch {
                if self.checkingInstalledProfile { await self.directMeter.close() }
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                guard self.checkingInstalledProfile || error is ArgumentError || error is TileCalibrationError
                        || error is ReflectiveCalibrationRequired else {
                    throw error
                }
                self.retryTileCalibration(error)
                return
            }
            try Task.checkCancellation()
            self.appendLog(report.summary + "\n")
            if self.ambientSession {
                self.appendLog("Ambient dark and wavelength calibration complete.\n")
                self.currentTitle = "Lift the meter off the tile before attaching the diffuser"
                self.directStage = .ready
            } else if self.reflectiveSession {
                self.appendLog("Reflective white calibration complete for \(condition.usesPolarizer ? "M3" : "M0–M2").\n")
                self.currentTitle = "Place the meter on a printed swatch"
                self.directStage = .ready
            } else {
                self.appendLog("Dark and wavelength calibration complete.\n")
                try self.showDirectPatch()
            }
        }
    }

    private func showDirectPatch() throws {
        let cancel: () -> Void = { [weak self] in self?.stop() }
        if let pending = pendingNativeProfileCheck {
            let display = try NativeProfileAssignment.display(for: pending.session.displayUUID)
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else {
                throw ArgumentError.invalid("The profiled display is disconnected.")
            }
            guard let recorded = pending.session.recordedPatchProtocol else {
                throw ArgumentError.invalid("The original patch settings are missing or unsupported.")
            }
            directPatch = NativeDisplayPatch(screen: screen, level: 1, measurementProtocol: recorded, presentation: patchPresentation,
                                             showsAlignmentTarget: true, onCancel: cancel)
            appendLog("ICC verification using recorded patch settings · \(recorded.id)\n")
            currentTitle = "Center the i1Pro3 Plus on the white patch"
            directStage = .ready
            return
        }

        let screen = try selectedNativeDisplay()
        let displayID = NativeDisplayPatch.id(of: screen)
        if let options = nativeOptions, displayID != options.displayID {
            throw ArgumentError.invalid("The selected display changed. Restart calibration on the intended display.")
        }
        directDisplayID = displayID
        if let correction = directCorrection {
            let label = correction.document.metadata["DISPLAY"] ?? ""
            let legacyManualLabel = TextMatch.first(#"^(Display \d+ · manual selection)$"#, in: label) != nil
            guard correction.document.metadata["DISPLAY_UUID"] != nil || legacyManualLabel
                    || label.localizedCaseInsensitiveContains(screen.localizedName) else {
                throw ArgumentError.invalid("Choose a CCMX measured on \(screen.localizedName).")
            }
            directCorrectionSetup = try bindCorrection(correction.document, screen: screen)
            appendLog("CCMX active: \(correction.url.path)\n")
        }
        if let options = nativeOptions {
            let meter = directInstrument
            let grid = options.spectralGrid
            let slit = options.slitFunction
            let workflow = try NativeMonitorWorkflow(screen: screen, measurementProtocol: options.measurementProtocol,
                                                     presentation: patchPresentation, meter: meter.rawValue,
                                                     correction: directCorrection?.url.lastPathComponent, spectralGrid: grid,
                                                     correctionReferenceSpectralGrid: directCorrection?.document.referenceSpectralGrid,
                                                     correctionReferenceColorimetry: directCorrection?.document.referenceColorimetry,
                                                     verificationSlitFunctionID: slit?.identifier ?? directCorrection?.document.referenceSlitFunctionID,
                                                     lowLightLimit: meter == .spectrometer || directCorrection != nil ? 0.2 : 0,
                                                     observer: options.observer, onCancel: cancel) { [unowned self] bypass in
                let (reading, _) = try await self.readDirectMeter(grid: grid ?? .standard, slitFunction: slit, exposure: options.exposure, bypass: bypass)
                return reading
            }
            if let warning = correctionPatchWarning { appendLog(warning + "\n") }
            appendLog("Monitor chart patch settings · \(options.measurementProtocol.id)\n")
            nativeWorkflow = workflow
            directPatch = workflow.patch
        } else {
            initialSpotSetup = try DirectDisplaySetup.current(display: directDisplayID)
            initialSpotGamma = try? NativeDisplayGamma.read(directDisplayID)
            if initialSpotGamma == nil {
                appendLog("Gamma readback unavailable. Only display, preset and ICC identity can be checked.\n")
            }
            directPatch = NativeDisplayPatch(screen: screen, level: directSpotRGB.x,
                                             measurementProtocol: resolvedPatchProtocol(displayName: screen.localizedName),
                                             presentation: patchPresentation, showsAlignmentTarget: true, onCancel: cancel)
            directPatch?.update(rgb: directSpotRGB)
        }
        appendLog("Test patch on \(screen.localizedName).\n")
        currentTitle = "Center the meter on the display patch"
        directStage = .ready
    }

    private func bindCorrection(_ document: CorrectionDocument, screen: NSScreen) throws -> NativeCorrectionSetup {
        guard let serial = directColorimeterSerial else {
            throw ArgumentError.invalid("The connected colorimeter did not report a serial number. Take uncorrected readings or use a meter that can identify itself.")
        }
        let fingerprint = SHA256.hash(data: Data(document.text.utf8)).map { String(format: "%02x", $0) }.joined()
        let serialKey = "nativeCorrectionSerial." + fingerprint
        let displayKey = "nativeCorrectionDisplay." + fingerprint
        let setupKey = "nativeCorrectionSetup." + fingerprint
        let current = try NativeCorrectionSetup.current(display: NativeDisplayPatch.id(of: screen))
        let capturedDisplay = document.metadata["DISPLAY_UUID"]
        let capturedPreset = document.metadata["DISPLAY_PRESET_ID"]
        try NativeCorrectionSetup(display: capturedDisplay ?? current.display, preset: capturedPreset ?? current.preset).validate(current: current)
        let saved = defaults.data(forKey: setupKey).flatMap { try? JSONDecoder().decode(NativeCorrectionSetup.self, from: $0) }
        if let saved {
            try saved.validate(current: current)
        } else if let legacyDisplay = defaults.string(forKey: displayKey), legacyDisplay != current.display {
            throw ArgumentError.invalid("This CCMX is bound to a different physical display.")
        }
        let expected = document.declaredInstrumentSerial ?? defaults.string(forKey: serialKey)
        if let expected, expected != serial {
            throw ArgumentError.invalid("This correction belongs to colorimeter \(expected). The connected meter is \(serial).")
        }
        let completeSetup = capturedDisplay != nil && capturedPreset != nil && document.nativeObserverCompatibility != .unspecified
        guard expected == nil || (saved == nil && !completeSetup) else { return current }
        let alert = NSAlert()
        alert.messageText = "Confirm the CCMX measurement setup"
        let setup = "Confirm that this correction was measured on this \(screen.localizedName) with the current preset and this \(directInstrument.rawValue) (serial \(serial))."
        alert.informativeText = document.nativeObserverCompatibility == .unspecified
            ? setup + " This file has no observer tag. Confirm it was made with CIE 1931 2°." : setup
        alert.addButton(withTitle: "Bind and use correction")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            cancelled = true
            throw CancellationError()
        }
        try Task.checkCancellation()
        try current.validate(current: NativeCorrectionSetup.current(display: NativeDisplayPatch.id(of: screen)))
        defaults.set(try JSONEncoder().encode(current), forKey: setupKey)
        defaults.set(serial, forKey: serialKey)
        return current
    }

    func takeDirectReading() {
        guard directStage == .ready, nativeOptions == nil, !checkingInstalledProfile,
              let patch = directPatch, let directory = currentDirectory else { return }
        let spectroKit = spectroKitMeter
        if spectroKit == nil, let warning = correctionPatchWarning { appendLog(warning + "\n") }
        let captureSettings = directPatchSettings
        let presentation = captureSettings.presentation
        // Use the same snapshot for bypass probes, every patch and the archived results.
        patch.measurementProtocol = presentation
        let plan = captureSettings.plan
        let fromCalibration = calibrationGreyscaleActive
        let bypass = captureSettings.bypass
        let grid = captureSettings.grid ?? .standard
        let slit = directInstrument == .spectrometer ? emissiveSlitProfile?.function : nil
        let exposure = captureSettings.exposure ?? .standard
        directStage = .reading
        clearWhitePresentation()
        currentTitle = "Measuring · " + captureSettings.label
        runDirectOperation {
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == self.directDisplayID }) else {
                throw ArgumentError.invalid("The selected display is disconnected.")
            }
            let display = self.directDisplayID
            guard let setup = self.initialSpotSetup else {
                throw ArgumentError.invalid("Restart the session to identify the display setup.")
            }
            try patch.refreshColorSpace()
            let correctionHash = self.directCorrection.map { item in
                SHA256.hash(data: Data(item.document.text.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            let gammaHash = try self.initialSpotGamma.map { table in
                NativeProfileAssignment.fingerprint(try JSONEncoder().encode(table.channels))
            }
            let serial = self.directSpectrometerIdentity.map { String($0.serial) } ?? self.directColorimeterSerial
            typealias Sample = (NativeMeterReading, NativeMeterReading?, SlitFunctionComparison?)
            var referencePatches: [MonitorPatchReading] = []
            var pending: [(DirectPatchPlan.Step, Sample, Date)] = []

            @MainActor func save(_ step: DirectPatchPlan.Step, _ sample: Sample, _ date: Date) throws {
                let (reading, raw, comparison) = sample
                var record = WhiteReading(native: reading, instrument: self.directInstrument.rawValue, observer: self.directObserver,
                                          meterLuminanceMaximum: self.directInstrument.displayLuminanceRange?.upperBound,
                                          calibrationCurvesBypassed: bypass)
                record.date = date
                record.method = captureSettings.method
                if let spectroKit {
                    record.method? += " · SpectroKit"
                    record.spectroKitEDR = spectroKit.edr
                }
                record.patchProtocolID = presentation.id
                if let comparison {
                    record.method? += " · " + comparison.primaryLabel
                }
                record.correctionPath = self.directCorrection?.url.path ?? ""
                let rgb = step.rgb
                if rgb == SIMD3(repeating: 1) {
                    record.directWhite = DirectWhiteConditions(
                        display: setup.display, preset: setup.preset, profile: setup.profileHash, gamma: gammaHash,
                        bypass: bypass, serial: serial, grid: captureSettings.grid, exposure: captureSettings.exposure,
                        slit: slit?.identifier, correction: correctionHash, sample: reading,
                        presentation: presentation)
                }
                let data = DirectReading(date: date, patchPercent: step.percent, calibrationCurvesBypassed: bypass,
                                         meter: self.directInstrument.rawValue,
                                         meterSerial: serial, spectroKitEDR: spectroKit?.edr,
                                         measurement: reading, uncorrectedMeasurement: raw, correctionPath: self.directCorrection?.url.path,
                                         slitComparison: comparison, patchRGB: [rgb.x, rgb.y, rgb.z],
                                         displayName: screen.localizedName, displayPresetID: setup.preset,
                                         readingID: record.id, displayUUID: setup.display,
                                         startingProfileHash: setup.profileHash,
                                         gammaReadbackAvailable: self.initialSpotGamma != nil,
                                         startingGammaSHA256: gammaHash, correctionSHA256: correctionHash,
                                         displayExposure: captureSettings.exposure,
                                         patchProtocolID: presentation.id, patchAreaPercent: presentation.area.rawValue,
                                         patchSettlingMilliseconds: presentation.delay.rawValue)
                let results = directory.appendingPathComponent("spectra.json")
                try self.spectraArchive.append(data, to: results)
                try self.saveReading(record, greyscalePercent: plan == .greyscale ? Int(step.percent) : nil)
                if let xyz = reading.standardXYZ ?? (self.directObserver.identity.isStandard ? reading.xyz : nil) {
                    referencePatches.append(MonitorPatchReading(rgb: rgb, xyz: xyz))
                    self.i1ProfilerDisplaySpot = (record.id, referencePatches, self.directInstrument.displayLuminanceRange)
                }
                if self.whitePointReading?.id == record.id {
                    self.latestSlitComparison = comparison
                    self.slitComparisonResults = comparison == nil ? nil : results
                }
                self.appendLog("Patch \(step.percent)% · XYZ \(reading.x), \(reading.y), \(reading.z).\n")
            }

            @MainActor func validateSetup() throws {
                try setup.validate(DirectDisplaySetup.current(display: display))
                if let original = self.initialSpotGamma {
                    let current = try NativeDisplayGamma.read(display)
                    guard original.matches(current, tolerance: DirectCurveBypass.tolerance) else {
                        throw ArgumentError.invalid("Display curves changed during this session. Restore the original curves or restart.")
                    }
                }
            }

            @MainActor func capture(_ curves: DirectCurveBypass?) async throws {
                // During bypass, verify the intentional temporary assignment instead
                // of comparing it with the original ICC until restoration completes.
                @MainActor func verify() throws {
                    if let curves { try curves.verify() }
                    else { try validateSetup() }
                }
                try await plan.run(verify: verify) { step, number, total -> Sample in
                    if plan == .greyscale {
                        self.currentTitle = "Greyscale \(number) of \(total) · \(Int(step.percent))%"
                        self.patchProgress = Double(number - 1) / Double(total)
                    }
                    return try await patch.measure(rgb: step.rgb) {
                        try verify()
                        if let slit {
                            let pair = try await self.directMeter.measureSlitComparison(using: slit, observer: self.directObserver, exposure: exposure)
                            return (pair.corrected, nil, pair)
                        }
                        if let spectroKit {
                            let correction = try self.spectroKitCorrection(for: screen)
                            return (try await SpectroKitSpot.measure(spectroKit, correction: correction), nil, nil)
                        }
                        let (reading, raw) = try await self.readDirectMeter(grid: grid, exposure: exposure, bypass: curves)
                        return (reading, raw, nil)
                    }
                } accept: { step, sample in
                    if curves != nil {
                        // Publish bypassed samples only after the original curves have been restored.
                        pending.append((step, sample, Date()))
                    } else {
                        try save(step, sample, Date())
                    }
                }
            }

            if bypass {
                try validateSetup()
                self.appendLog("Checking display calibration curves for Direct USB bypass.\n")
                let curves = try DirectCurveBypass.prepare(display: self.directDisplayID, directory: directory)
                self.currentTitle = "Check display curves with three gray readings"
                try await curves.measure(patch: patch, readGray: self.readDirectGray) { try await capture(curves) }
                try patch.refreshColorSpace()
                try validateSetup()
                try Task.checkCancellation()
                self.appendLog("Optical curve check passed. Original calibration confirmed.\n")
                for (step, sample, date) in pending { try save(step, sample, date) }
            } else {
                try await capture(nil)
            }
            self.patchProgress = nil
            let title = plan == .greyscale ? "Greyscale saved · " + self.greyscaleSummary : "Saved · " + captureSettings.label
            if fromCalibration {
                self.notice = title
                await self.endDirectMeasurement()
            } else {
                self.hideDirectSpotPatch(patch, title: title)
            }
        }
    }

    func takeReflectiveReading() {
        guard reflectiveSession, directStage == .ready,
              let meter = directSpectrometerIdentity, let directory = reflectiveDirectory else { return }
        directStage = .reading
        currentTitle = "Measure the printed swatch"
        currentSwatch = nil
        error = nil
        let condition = reflectiveCondition
        let slit = slitProfiles[.init(condition: condition)]?.function
        runDirectOperation {
            let reading: ReflectiveSwatchReading
            do {
                reading = try await self.directMeter.measureReflection(condition: condition, slitFunction: slit, observer: self.directObserver)
            } catch is ReflectiveCalibrationRequired {
                try Task.checkCancellation()
                self.directStage = .tile
                self.currentTitle = "Recalibrate the meter on its white tile"
                return
            } catch let failure as ArgumentError {
                try Task.checkCancellation()
                self.error = failure.localizedDescription
                self.directStage = .ready
                self.currentTitle = "Place the meter on a printed swatch"
                return
            }
            try Task.checkCancellation()
            let readings = self.reflectiveReadings + [reading]
            try self.saveSwatches(readings, paper: self.densityPaper, meter: meter, directory: directory)
            self.reflectiveReadings = readings
            self.currentSwatch = reading
            self.currentTitle = "Swatch \(readings.count) saved"
            self.directStage = .ready
        }
    }

    func setDensityPaper(_ reading: ReflectiveSwatchReading?) {
        guard reflectiveSession, directStage == .ready,
              let meter = directSpectrometerIdentity, let directory = reflectiveDirectory else { return }
        if let reading, ReflectiveDensity(swatch: reading) == nil {
            error = "Measure an unprinted area with measurable reflectance before setting the paper reference."
            return
        }
        do {
            try saveSwatches(reflectiveReadings, paper: reading, meter: meter, directory: directory)
            densityPaper = reading
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveSwatches(_ readings: [ReflectiveSwatchReading], paper: ReflectiveSwatchReading?,
                              meter: NativeI1Pro3Plus.Identity, directory: URL) throws {
        let record = SwatchSession(meterSerial: meter.serial, meterFirmware: meter.firmware,
                                   observer: directObserver.identity.name, readings: readings, paperReferenceID: paper?.id)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: directory.appendingPathComponent("swatches.json"), options: .atomic)
    }

    var canPreparePrintedStrip: Bool { canBeginSession }

    func choosePrintedStripLayout() {
        guard canPreparePrintedStrip else { return }
        let panel = NSOpenPanel()
        panel.message = "Choose the .ti2 layout that matches your printed chart."
        if let type = UTType(filenameExtension: "ti2") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PrintedStripChart.validateLayout(at: url)
            printedStripLayout = url
            printedStripImage = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func createPrintedStripChart(letter: Bool) {
        guard canPreparePrintedStrip, available.contains(.targen), available.contains(.printtarg) else { return }
        do {
            let directory = try newSession(kind: "Printed strip target", name: "Printed strip target")
            let plan = [
                Command(.targen, ["-d2", "-f36", "-g9", "strip"], title: "Generate strip patches", expectedFiles: ["strip.ti1"]),
                Command(.printtarg, ["-v", "-i3p", "-t300", "-p", letter ? "Letter" : "A4", "strip"],
                        title: "Lay out i1Pro 3 Plus strips", expectedFiles: ["strip.ti2", "strip.tif"])
            ]
            run(plan, directory: directory, printedStrip: .create)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func scanPrintedStripChart(resume: Bool = false) {
        let previous = resume ? printedStripResult : nil
        let layout = previous.map { $0.url.deletingLastPathComponent().appendingPathComponent("strip.ti2") } ?? printedStripLayout
        guard canPreparePrintedStrip, available.contains(.chartread), let layout, !resume || previous != nil else { return }
        do {
            let count = try PrintedStripChart.validateLayout(at: layout)
            let directory = try newSession(kind: "Printed strip scan", name: "Printed strip scan")
            try FileManager.default.copyItem(at: layout, to: directory.appendingPathComponent("strip.ti2"))
            run([Command(.chartread, ["-?"], title: "Find the i1Pro 3 Plus")],
                directory: directory, printedStrip: .measure(condition: previous?.condition ?? printedStripCondition,
                                                             expected: count, resuming: previous))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private nonisolated static func connectedStripMeterSerial() async throws -> UInt32 {
        let meter = NativeI1Pro3Plus()
        let identity = try await meter.connect()
        await meter.close()
        return identity.serial
    }

    private func identifyPrintedStripMeter(port: Int, condition: ReflectiveCondition,
                                           resuming previous: PrintedStripResult?, directory: URL) throws {
        guard let connections = i1Pro3Connections(), connections.count == 1, let connectionID = connections.first else {
            throw ArgumentError.invalid("Connect one i1Pro 3 Plus by USB before starting the strip scan.")
        }
        currentTitle = "Read the strip meter’s serial number"
        printedStripMeterTask = Task { [weak self] in
            guard let self else { return }
            defer { self.printedStripMeterTask = nil }
            do {
                let serial = try await self.readPrintedStripMeterSerial()
                try Task.checkCancellation()
                guard serial != 0 else {
                    throw ArgumentError.invalid("The i1Pro 3 Plus did not report a usable serial number.")
                }
                guard self.i1Pro3Connections() == [connectionID] else {
                    throw ArgumentError.invalid("The meter connection changed during strip scan setup. Start the scan again.")
                }
                if let previous {
                    guard serial == previous.meterSerial else {
                        throw ArgumentError.invalid("Reconnect the original meter (serial \(previous.meterSerial)) to resume this scan. The connected meter is serial \(serial).")
                    }
                    let seed = directory.appendingPathComponent("strip.ti3")
                    try FileManager.default.copyItem(at: previous.url, to: seed)
                    guard try PrintedStripChart.measuredIDs(at: seed, layout: directory.appendingPathComponent("strip.ti2")) == previous.ids else {
                        throw ArgumentError.invalid("The saved patch IDs have changed. Check the original scan before resuming.")
                    }
                }
                self.printedStripMeter = (connectionID, serial)
                self.appendLog("[Strip meter serial \(serial)]\n")
                self.queue.append(PrintedStripChart.scan(port: port, condition: condition, resume: previous != nil))
                self.stageCount += 1
                self.nextCommand()
            } catch {
                self.queue = []
                self.finish(success: false)
                if !self.cancelled { self.error = error.localizedDescription }
            }
        }
    }

    func recalibrateReflection() {
        guard reflectiveSession, directStage == .ready else { return }
        currentSwatch = nil
        directStage = .tile
        currentTitle = "Place the spectrometer on its calibration tile"
    }

    private func watchMeterAperture() {
        apertureWatch?.cancel()
        apertureWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.directMeasurementKind != .display else { return }
                if self.directStage == .tile || self.directStage == .ready {
                    let aperture = try? await self.directMeter.reflectiveAperture()
                    guard !Task.isCancelled else { return }
                    if aperture != self.meterAperture { self.meterAperture = aperture }
                    if self.ambientSession, self.directStage == .ready {
                        if aperture == .standard, !self.ambientLiftedFromTile {
                            self.ambientLiftedFromTile = true
                            self.currentTitle = "Attach the ambient diffuser"
                        }
                        if aperture != .standardReference, self.ambientDiffuserConfirmed {
                            self.ambientDiffuserConfirmed = false
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    var canConfirmAmbientDiffuser: Bool {
        ambientSession && directStage == .ready && ambientLiftedFromTile && meterAperture == .standardReference
    }

    func confirmAmbientDiffuser() {
        guard canConfirmAmbientDiffuser else { return }
        ambientDiffuserConfirmed = true
        currentTitle = "Point the diffuser toward the light you want to check"
    }

    func takeAmbientReading() {
        guard canConfirmAmbientDiffuser, ambientDiffuserConfirmed, let directory = ambientDirectory,
              let meter = directSpectrometerIdentity else { return }
        directStage = .reading
        currentTitle = "Measuring ambient light"
        currentAmbientReading = nil
        error = nil
        let slit = slitProfiles[.ambient]?.function
        runDirectOperation {
            let reading: NativeAmbientReading
            do {
                reading = try await self.directMeter.measureAmbient(slitFunction: slit, observer: self.directObserver)
            } catch let failure as ArgumentError {
                try Task.checkCancellation()
                self.error = failure.localizedDescription
                self.directStage = .ready
                self.currentTitle = "Check the diffuser and measurement setup"
                return
            }
            try Task.checkCancellation()
            let readings = self.ambientReadings + [reading]
            let grid = slit?.mode.grid ?? .standard
            let session = AmbientSession(meterSerial: meter.serial, meterFirmware: meter.firmware,
                                         observer: self.directObserver.identity.name,
                                         spacingNanometers: grid.spacingNanometers, readings: readings)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(session).write(to: directory.appendingPathComponent("ambient.json"), options: .atomic)
            self.ambientReadings = readings
            self.currentAmbientReading = reading
            self.currentTitle = "Ambient reading saved"
            self.directStage = .ready
        }
    }

    func recalibrateAmbient() {
        guard ambientSession, directStage == .ready else { return }
        currentAmbientReading = nil
        ambientDiffuserConfirmed = false
        directStage = .tile
        currentTitle = "Remove the diffuser and place the meter on its tile"
    }

    func showDirectSpotPatch() {
        guard directStage == .reviewing, let patch = directPatch else { return }
        guard NSScreen.screens.contains(where: { NativeDisplayPatch.id(of: $0) == directDisplayID }) else {
            error = "The selected display is disconnected."
            stop()
            return
        }
        patch.update(rgb: directSpotRGB)
        patch.showForAlignment()
        currentTitle = "Ready · " + directPatchSettings.label
        directStage = .ready
    }

    func closeDirectSpotPatch() {
        guard directSpotPatchVisible, let patch = directPatch else { return }
        if directStage == .reading { stop(); return }
        hideDirectSpotPatch(patch, title: "Patch closed")
    }

    private func hideDirectSpotPatch(_ patch: NativeDisplayPatch, title: String) {
        patch.close()
        currentTitle = title
        directStage = .reviewing
    }

    // Compare the same meter’s uncorrected luminance at all three probe levels.
    private func readDirectGray() async throws -> NativeMeterReading {
        if directInstrument == .spectrometer { return try await directMeter.measure() }
        return try await directColorimeter.measure()
    }

    private func readDirectMeter(grid: NativeSpectralGrid,
                                 slitFunction: SlitFunction? = nil,
                                 exposure: NativeDisplayExposure = .standard,
                                 bypass: DirectCurveBypass? = nil) async throws -> (reading: NativeMeterReading, raw: NativeMeterReading?) {
        if directInstrument == .spectrometer {
            return (try await directMeter.measure(grid: grid, slitFunction: slitFunction, observer: directObserver, exposure: exposure), nil)
        }
        guard let correction = directCorrection else { return (try await directColorimeter.measure(), nil) }
        guard let setup = directCorrectionSetup else {
            throw ArgumentError.invalid("The CCMX has no confirmed display setup.")
        }
        func validateSetup() throws {
            if let bypass { try bypass.validateCorrection(setup, display: directDisplayID) }
            else { try setup.validate(current: NativeCorrectionSetup.current(display: directDisplayID)) }
        }
        try validateSetup()
        let raw = try await directColorimeter.measure()
        try validateSetup()
        return (try correction.document.correctedReading(raw, observer: directObserver), raw)
    }

    func measureNativeChart() {
        if calibrationGreyscaleActive {
            takeDirectReading()
            return
        }
        if let pending = pendingNativeProfileCheck {
            measureInstalledProfile(pending)
            return
        }
        guard directStage == .ready, let options = nativeOptions, let workflow = nativeWorkflow,
              let directory = currentDirectory else { return }
        directStage = .reading
        runDirectOperation {
            let (report, profile) = try await workflow.run(name: options.name, target: options.target, profile: options.buildProfile,
                                                          bypassCurves: options.bypassCurves,
                                                          exposure: options.spectralGrid == nil ? nil : options.exposure,
                                                          directory: directory, readGray: self.readDirectGray) { title, progress in
                self.currentTitle = title; self.patchProgress = progress
            }
            self.nativeMonitorReport = report; self.nativeMonitorFolder = directory
            self.lastProfile = profile
            if let unavailable = report.calibrationUnavailable {
                self.notice = "ICC profile created for the current display response. \(unavailable)"
            } else if report.calibrationCurvesBypassed == true {
                self.notice = "ICC saved with linear curves. Original display calibration restored."
            } else if report.targetsMet == false {
                self.notice = "The measured calibration missed one or more targets."
            } else {
                self.notice = report.calibrated ? "Calibration verified and saved" : "ICC profile measured and saved"
            }
            await self.endDirectMeasurement()
        }
    }

    private func measureInstalledProfile(_ pending: InstalledProfileCheck) {
        guard directStage == .ready, let patch = directPatch, let directory = currentDirectory else { return }
        directStage = .reading
        runDirectOperation {
            let result = try await NativeInstalledProfileVerification.run(
                source: pending.source, session: pending.session, patch: patch, directory: directory,
                meter: self.directMeter, slitFunction: pending.slitFunction, observer: pending.observer
            ) { title in self.currentTitle = title }
            self.nativeInstalledProfileReport = result
            self.nativeInstalledProfileFolder = directory
            if result.keptCorrection {
                self.notice = "Installed ICC verified and 6% gray correction saved."
            } else if result.passed {
                self.notice = "Installed ICC verified. 6% gray and D65 white are within tolerance."
            } else {
                await self.endDirectMeasurement(error: "The ICC missed the optical checks. The previous display profile and curves were restored.")
                return
            }
            await self.endDirectMeasurement()
        }
    }

    private func runDirectOperation(_ operation: @escaping @MainActor () async throws -> Void) {
        directTask = Task { [weak self] in
            guard let self else { return }
            defer { self.directTask = nil }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch {
                self.recordDisplayRestoreFailure(error)
                let message = self.cancelled && !(error is NativeDisplayRestoreError) ? nil : error.localizedDescription
                if let message { self.appendLog("Native measurement stopped. \(message)\n") }
                await self.endDirectMeasurement(error: message)
            }
        }
    }

    private func endDirectMeasurement(error message: String? = nil) async {
        let returnToProfiles = checkingInstalledProfile && !useNativeCalibration
        directPatch?.close(); directPatch = nil
        apertureWatch?.cancel()
        apertureWatch = nil
        meterAperture = nil
        await directMeter.close()
        await directColorimeter.close()
        directColorimeterSerial = nil
        spectroKitMeter = nil
        directCorrection = nil
        directCorrectionSetup = nil
        initialSpotSetup = nil
        initialSpotGamma = nil
        directSpectrometerIdentity = nil; directMeasurementKind = .display
        ambientLiftedFromTile = false; ambientDiffuserConfirmed = false
        nativeOptions = nil; nativeWorkflow = nil; nativeWorkflowActive = false
        calibrationGreyscaleActive = false
        pendingNativeProfileCheck = nil; directStage = nil
        if returnToProfiles { page = .profiles }
        if let message { error = message }
        finish(success: message == nil)
    }

    private func selectedNativeDisplay() throws -> NSScreen {
        let selected = directDisplayID == 0 ? NSScreen.main : NSScreen.screens.first { NativeDisplayPatch.id(of: $0) == directDisplayID }
        guard let selected else { throw ArgumentError.invalid("The selected display is disconnected.") }
        return selected
    }

    func installNativeProfile(_ url: URL, report: NativeMonitorReport?) {
        guard canBeginOperation else { return }
        running = true; cancelled = false; status = "Running"; error = nil; sessionFailure = nil
        notice = nil
        nativeInstalledProfileReport = nil; nativeInstalledProfileFolder = nil
        currentTitle = "Assign ICC profile in ColorSync"
        nativeAssignment = Task { [weak self] in
            guard let self else { return }
            defer { self.nativeAssignment = nil }
            do {
                let display: UInt32
                let name: String
                if let report {
                    display = try NativeProfileAssignment.display(for: report.displayUUID)
                    name = report.displayName
                } else {
                    let screen = try self.selectedNativeDisplay()
                    display = NativeDisplayPatch.id(of: screen)
                    name = screen.localizedName
                }
                try Task.checkCancellation()
                let opticallyVerifiable = report?.calibrated == true && report?.requested?.whitePoint == .d65
                    && NativeProfileAssignment.usesColorSyncGamma(display)
                if let report, opticallyVerifiable, report.canVerifyWithCurrentPatchProtocol {
                    _ = try NativeProfileAssignment.validatedProfile(at: url, calibrated: true, report: report,
                                                                      formulaSampleCount: NativeDisplayGamma.read(display).count)
                    try self.beginInstalledProfileCheck(source: url, report: report)
                } else {
                    let timing = opticallyVerifiable ? report?.recordedPatchProtocol?.installedVerificationWarning : nil
                    if let timing {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "Install on \(name) without optical verification?"
                        alert.informativeText = timing + " Installing now applies the ICC and its curves without measuring the display."
                        alert.addButton(withTitle: "Cancel")
                        alert.addButton(withTitle: "Install without verification")
                        guard alert.runModal() == .alertSecondButtonReturn else {
                            self.cancelled = true
                            throw CancellationError()
                        }
                        try Task.checkCancellation()
                    }
                    try await NativeProfileAssignment.install(url, display: display, report: report)
                    if timing != nil {
                        self.notice = "ICC profile active on \(name). Installed without optical verification because of the recorded settling time."
                    } else {
                        self.notice = opticallyVerifiable
                            ? "ICC profile active on \(name). Optical verification was skipped because the original patch settings are missing or unsupported."
                            : "ICC profile active on \(name)"
                    }
                    self.finish(success: true)
                }
            } catch {
                self.recordDisplayRestoreFailure(error)
                if !self.cancelled || error is NativeDisplayRestoreError { self.error = error.localizedDescription }
                self.finish(success: false)
            }
        }
    }

    private func beginInstalledProfileCheck(source: URL, report: NativeMonitorReport) throws {
        let identity = report.observer ?? NativeObserver.standard.identity
        let imported = identity.id == ObserverFile.appleSelection ? settings.appleObserver : settings.customObserver
        let matchingImport = imported.flatMap { $0.sha256 == identity.sha256 ? $0 : nil }
        let observer = try NativeObserver.resolve(identity.id, file: matchingImport ?? report.observerFile)
        guard observer.matches(identity) else {
            throw ArgumentError.invalid("Optical verification needs the exact observer recorded by the original calibration.")
        }
        let slit = try report.verificationSlitFunctionID.map { identifier in
            guard identifier.hasPrefix("v\(SlitFunction.algorithmVersion):") else {
                throw ArgumentError.invalid("Repeat the original calibration or CCMX reference capture with the current slit-correction algorithm before optical verification.")
            }
            guard let profile = SlitFunctionProfile.matching(identifier, in: source.deletingLastPathComponent(),
                                                              selected: emissiveSlitProfile) else {
                throw ArgumentError.invalid("Load the original emissive slit profile in Calibration or restore slit-function.json beside the ICC and retry.")
            }
            return profile
        }
        let directory = try newSession(kind: "Installed ICC verification")
        try slit?.archive(in: directory)
        currentDirectory = directory
        log = ""
        openSessionLog(directory.appendingPathComponent("verification.log"))
        pendingNativeProfileCheck = InstalledProfileCheck(source: source, session: report, slitFunction: slit?.function, observer: observer)
        nativeWorkflowActive = true
        page = .calibration
        patchProgress = nil
        currentTitle = "Connect the i1Pro3 Plus and place it on its calibration tile"
        directStage = .tile
        awakeToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                           reason: "Verify installed display calibration")
    }

    func performDisplayOperation(_ title: String, completion: @escaping () -> Void = {},
                                 operation: @escaping @MainActor () async throws -> Void) {
        guard canBeginOperation else { return }
        running = true
        cancelled = false
        sessionFailure = nil
        error = nil
        notice = nil
        status = "Running"
        currentTitle = title
        nativeAssignment = Task {
            do {
                try Task.checkCancellation()
                try await operation()
                status = cancelled ? "Stopped" : "Complete"
            } catch {
                recordDisplayRestoreFailure(error)
                if cancelled && !(error is NativeDisplayRestoreError) {
                    status = "Stopped"
                } else {
                    self.error = error.localizedDescription
                    status = "Failed"
                }
            }
            nativeAssignment = nil
            running = false
            currentTitle = status
            completion()
        }
    }

    func applyNativeGamma(report: NativeMonitorReport, directory: URL, restore: Bool) {
        performDisplayOperation(restore ? "Restore original curves" : "Apply saved curves") { [self] in
            let display = try NativeProfileAssignment.display(for: report.displayUUID)
            let xdr = NativeProfileAssignment.usesColorSyncGamma(display)
            let receipt = directory.appendingPathComponent("applied-curves-profile.sha256")
            let receipts = xdr ? (try? String(contentsOf: receipt, encoding: .utf8)) : nil
            let activeHash = NativeProfileAssignment.fingerprint(display: display)
            let hasReceipt = activeHash.map { receipts?.split(whereSeparator: \.isNewline).contains(Substring($0)) == true } ?? false
            try NativeProfileAssignment.verifyDisplayPreset(report, display: display,
                                                          allowedProfileHash: hasReceipt ? activeHash : nil)
            let path = directory.appendingPathComponent(restore ? "original-gamma.json" : "calibrated-gamma.json")
            let table = try JSONDecoder().decode(MonitorGammaTable.self, from: Data(contentsOf: path))
            try await NativeProfileAssignment.applySafely(table, display: display, receipt: xdr ? receipt : nil)
            notice = restore ? "Original gamma curves restored" : "Saved calibration curves applied"
        }
    }

    func finishDirectMeasurement() {
        guard directStage != nil, !nativeWorkflowActive else { return }
        guard directStage == .ready || directStage == .tile || directStage == .reviewing else { stop(); return }
        directStage = .stopping
        Task { await endDirectMeasurement() }
    }

    func runReport(raw: Bool) {
        guard !running else { return }
        measurementMode = raw ? .native : .calibrated
        startWhiteMeasurement()
    }

    private func buildMeasurementCommand() throws -> Command {
        try validateLegacyMeasurementCorrection()
        if measurementMode == .spot { return try settings.whiteMeasurement(extra: whiteExtra) }
        return try settings.report(raw: measurementMode == .native, extra: reportExtra)
    }

    private func legacyCalibrationPlan() throws -> [Command] {
        try validateLegacyMeasurementCorrection()
        return try settingsForLegacyCalibration.plan(base: "monitor")
    }

    private var settingsForLegacyCalibration: CalibrationSettings {
        var planSettings = settings
        planSettings.i1ProfilerWhitePoint = useI1ProfilerWhiteTarget ? i1ProfilerWhiteTarget : nil
        return planSettings
    }

    private func validateLegacyMeasurementCorrection() throws {
        guard !settings.correction.isEmpty,
              let document = try? CorrectionDocument(url: URL(fileURLWithPath: settings.correction)),
              document.requiresDirectUSB else { return }
        throw ArgumentError.invalid("This CCMX requires Direct USB. Switch to Direct USB or clear the correction to measure with ArgyllCMS.")
    }

    func runExpert() {
        guard canBeginOperation else { return }
        do {
            let arguments = try Arguments.parse(expertArguments)
            let directory = URL(fileURLWithPath: expertDirectory, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ArgumentError.invalid("Choose an existing working folder for this command.")
            }
            run([Command(expertTool, arguments, title: expertTool.rawValue)], directory: directory)
        } catch { self.error = error.localizedDescription }
    }

    func runProfile(_ url: URL, action: String) {
        guard canBeginOperation else { return }
        do {
            // Always revalidate the current files before an action, independent of the UI preview.
            let report = try Self.nativeProfileReport(for: url)
            if report != nil || useNativeCalibration {
                if action == "install" { installNativeProfile(url, report: report); return }
                let display: UInt32
                if let report { display = try NativeProfileAssignment.display(for: report.displayUUID) }
                else { display = try NativeDisplayPatch.id(of: selectedNativeDisplay()) }
                if action == "verify" {
                    try NativeProfileAssignment.verifyInstalled(url, display: display, report: report)
                    notice = "The ICC profile and any embedded gamma curves match the active display."
                } else {
                    performDisplayOperation("Load ICC calibration curves") { [self] in
                        try await NativeProfileAssignment.loadCurves(from: url, display: display, report: report)
                        notice = "ICC calibration curves loaded"
                    }
                }
                return
            }
            let args: [String]
            switch action {
            case "install": args = ["-v", "-d\(settings.display)", "-Su", "-I", url.path]
            case "verify": args = ["-v", "-d\(settings.display)", "-V", url.path]
            default: args = ["-v", "-d\(settings.display)", url.path]
            }
            run([Command(.dispwin, args, title: action == "install" ? "Install profile for current user" : action == "verify" ? "Verify loaded calibration curves" : "Load calibration curves")], directory: url.deletingLastPathComponent())
        } catch { self.error = error.localizedDescription }
    }

    private func refreshProfilePreview() {
        profilePreview?.cancel()
        profilePreview = nil
        selectedProfileMeasuredDisplay = nil
        guard let url = selectedProfileURL else { return }
        profilePreview = readInBackground({
            try Self.nativeProfileReport(for: url)?.displayName
        }) { model, result in
            model.selectedProfileMeasuredDisplay = try? result.get()
            model.profilePreview = nil
        }
    }

    func showProfileInLibrary(_ url: URL) {
        selectedProfileURL = url.standardizedFileURL
        page = .profiles
    }

    private nonisolated static func nativeProfileReport(for url: URL) throws -> NativeMonitorReport? {
        if url.lastPathComponent == "monitor-shadow-refined.icc" {
            let metadata = url.deletingLastPathComponent().appendingPathComponent("post-activation-shadow.json")
            guard let data = try? MeasurementFile.read(metadata, maximum: 16_777_216, label: "verification report"),
                  let verification = try? JSONDecoder().decode(NativeInstalledProfileReport.self, from: data),
                  verification.keptCorrection, let measured = verification.measuredSession else {
                throw ArgumentError.invalid("This refined ICC has no verified display identity. Repeat verification with the original monitor.icc.")
            }
            try measured.validateProfileData(Data(contentsOf: url))
            return measured
        }
        guard url.lastPathComponent == "monitor.icc" else { return nil }
        let reportURL = url.deletingLastPathComponent().appendingPathComponent("monitor-report.json")
        let report: NativeMonitorReport
        do {
            let data = try MeasurementFile.read(reportURL, maximum: 16_777_216, label: "monitor report")
            report = try JSONDecoder().decode(NativeMonitorReport.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw ArgumentError.invalid("Could not read the ICC’s session report. Restore monitor-report.json to use the measured display and verification settings.")
        }
        try report.validateProfileData(Data(contentsOf: url))
        return report
    }

    func restoreInstalled() {
        if useNativeCalibration {
            guard !running, !detecting else { return }
            performDisplayOperation("Reload installed calibration") { [self] in
                try await NativeProfileAssignment.restoreInstalledCurves(display: NativeDisplayPatch.id(of: selectedNativeDisplay()))
                notice = "Active ICC calibration curves reloaded"
            }
            return
        }
        run([Command(.dispwin, ["-v", "-d\(settings.display)", "-L"], title: "Reload installed profile calibration")], directory: FileManager.default.homeDirectoryForCurrentUser)
    }

    private func checkRequiredTools(for plan: [Command]) -> Bool {
        let missing = plan.map(\.tool).filter { !ToolLocator.isExecutable(binURL.appendingPathComponent($0.rawValue)) }
        guard missing.isEmpty else {
            error = "Missing tools: " + missing.map(\.rawValue).joined(separator: ", ")
            return false
        }
        return true
    }

    private func run(_ plan: [Command], directory: URL, white: Bool = false, correctionOutput: URL? = nil,
                     printedStrip: PrintedStripOperation? = nil) {
        guard canBeginSession else { return }
        guard checkRequiredTools(for: plan) else { return }
        queue = plan; stageIndex = 0; stageCount = plan.count
        cancelled = false; sessionFailure = nil; running = true; whiteSession = white
        pendingCorrectionURL = correctionOutput; correctionSession = correctionOutput != nil
        printedStripOperation = printedStrip
        printedStripActive = printedStrip != nil
        resetCorrectionProgress()
        if white {
            activeObserver = CIEObserver.commandValue(settings.observer)
            activeObserverName = settings.observerLabel
            activeObserverSHA256 = settings.selectedObserverFile?.sha256
            activeCorrectionPath = settings.correction
        }
        currentDirectory = directory; log = ""; patchProgress = nil; showConsole = true
        sessionArchive = SessionReadingArchive()
        // Unique log filenames also protect existing files in expert working folders.
        let logURL = directory.appendingPathComponent("ArgyllStudio-\(UUID().uuidString.prefix(8)).log")
        openSessionLog(logURL)
        if white { appendLog("[Observer: \(activeObserverName); data SHA-256: \(activeObserverSHA256 ?? (CIEObserver(rawValue: activeObserver) != nil ? "built-in" : "not recorded"))]\n") }
        status = "Running"; notice = nil; error = nil; waitingForInput = false
        inputFocusRequest += 1
        awakeToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "ArgyllCMS monitor measurement")
        if white, activeMeasurementMode == .spot, showWhitePatch {
            startWhitePatch(in: directory)
        } else {
            nextCommand()
        }
    }

    private func nextCommand() {
        guard !cancelled, !queue.isEmpty, let directory = currentDirectory else { finish(success: !cancelled); return }
        let command = queue.removeFirst()
        needsCompleteCommandOutput = (whiteSession && activeMeasurementMode != .spot)
            || command.tool == .dispwin || command.isHelpRequest
        stageIndex += 1; currentTitle = command.title; commandOutput = ""; patchProgress = nil
        let stripMeter = command.tool == .chartread && !command.isHelpRequest ? printedStripMeter : nil
        if let stripMeter, i1Pro3Connections() != [stripMeter.connectionID] {
            queue = []
            finish(success: false)
            error = "The meter connection changed before the strip scan started. Start the scan again."
            return
        }
        watchingInstrumentCommand = [.dispcal, .dispread, .spotread, .ccxxmake, .chartread].contains(command.tool) && !command.isHelpRequest
        instrumentOutputTail = ""
        instrumentAtLaunch = nil
        if watchingInstrumentCommand, command.tool != .ccxxmake, let ids = i1Pro3Connections(), ids.count == 1 {
            instrumentAtLaunch = ids.first
        }
        appendLog("\n› \(command.preview)\nWorking folder: \(directory.path)\n\n")
        do {
            try runner.start(executable: binURL.appendingPathComponent(command.tool.rawValue), arguments: command.arguments, directory: directory,
                output: { [weak self] text in self?.receive(text) }, completion: { [weak self] code in
                    guard let self else { return }
                    self.instrumentWatch?.cancel()
                    self.instrumentWatch = nil
                    self.waitingForInput = false
                    self.appendLog("\n[\(command.tool.rawValue) exited with status \(code)]\n")
                    if self.whiteSession, self.activeMeasurementMode == .spot, self.commandReadoutNotice == nil,
                       self.sessionFailure == nil, !self.cancelled {
                        self.receiveSpotLines("", atEOF: true)
                    }
                    if self.sessionFailure != nil { self.finish(success: false); return }
                    if self.cancelled { self.finish(success: false); return }
                    let usageRequested = command.isHelpRequest && (command.arguments.count == 1 || self.commandOutput.localizedCaseInsensitiveContains("usage requested"))
                    if code != 0, !(usageRequested && code == 1) { self.queue = []; self.finish(success: false); self.error = "\(command.tool.rawValue) exited with status \(code). See the session log for details."; return }
                    if let failure = CommandResults.failure(for: command, output: self.commandOutput) {
                        self.queue = []; self.finish(success: false); self.error = failure; return
                    }
                    if self.whiteSession, self.activeMeasurementMode == .spot, self.commandReadoutNotice == nil,
                       self.awaitingSpotResult || self.missedSpotResult {
                        self.failSession("Spotread announced a result without valid absolute Yxy values. See the session log.")
                        self.finish(success: false)
                        return
                    }
                    if command.tool == .dispwin, command.arguments.contains("-V") {
                        self.notice = "Verification passed: the selected calibration curves match this display."
                    }
                    if self.whiteSession, self.activeMeasurementMode != .spot {
                        guard var reading = WhiteReading(reportOutput: self.commandOutput, method: self.activeMeasurementMode.rawValue, observer: self.activeObserver) else {
                            self.queue = []; self.finish(success: false)
                            self.error = "Argyll did not return a complete monitor report with white level and chromaticity. See the session output for details."
                            return
                        }
                        if self.activeMeasurementMode == .native,
                           self.commandOutput.range(of: #"(?im)can't be sure colou?rs are native|(?:unable to|cannot|can't|failed to|could not)[^\r\n]*(?:video[ -]?lut|bypass[^\r\n]*calibration)"#,
                                                    options: .regularExpression) != nil {
                            self.commandReadoutNotice = "Argyll could not bypass video calibration on this display. These measurements describe the available as-is response; native response is not confirmed. See the warning in the console."
                            reading.method = "Native requested · bypass unconfirmed"
                        }
                        reading.date = Date()
                        self.recordMeasurementSettings(on: &reading)
                        do { try self.saveReading(reading) }
                        catch {
                            self.failSession(error.localizedDescription)
                            self.finish(success: false)
                            return
                        }
                        self.notice = self.commandReadoutNotice != nil ? "Display report complete · see native-response warning" : self.activeMeasurementMode == .native ? "Native display report complete · dispcal -R -v" : "Current calibration report complete · dispcal -r -v"
                    }
                    let missing = command.expectedFiles.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
                    if !missing.isEmpty {
                        let message: String
                        if self.correctionSession, self.correctionSettings.source == .instrument {
                            let readings = self.correctionSettings.kind == .ccmx ? "the i1Pro3 Plus first and the i1Display Pro second" : "the i1Pro3 Plus"
                            message = "No correction was saved. In one creation session, measure with \(readings), choose Save correction, then Finish / Exit. This session has ended; start a new creation session and repeat the readings."
                        } else {
                            message = "The command finished but did not create: \(missing.joined(separator: ", ")). If output filenames were overridden, use Command lab."
                        }
                        self.queue = []; self.finish(success: false)
                        self.error = message
                        return
                    }
                    do {
                        for filename in command.expectedFiles {
                            try CommandResults.validateOutput(directory.appendingPathComponent(filename))
                        }
                        if command.tool == .printtarg, case .create = self.printedStripOperation {
                            try PrintedStripChart.validateLayout(at: directory.appendingPathComponent("strip.ti2"))
                        }
                        if command.tool == .chartread, command.isHelpRequest,
                           case .measure(let condition, _, let previous) = self.printedStripOperation {
                            let port = try PrintedStripChart.meterPort(in: self.commandOutput)
                            try self.identifyPrintedStripMeter(port: port, condition: condition, resuming: previous, directory: directory)
                            return
                        } else if command.tool == .chartread, case .measure(let condition, let expected, let prior) = self.printedStripOperation {
                            guard let stripMeter, self.i1Pro3Connections()?.contains(stripMeter.connectionID) == true else {
                                throw ArgumentError.invalid("The original meter disconnected before the strip scan completed.")
                            }
                            let url = directory.appendingPathComponent("strip.ti3")
                            let ids = try PrintedStripChart.measuredIDs(at: url, layout: directory.appendingPathComponent("strip.ti2"))
                            if let prior, !prior.ids.isSubset(of: ids) {
                                throw ArgumentError.invalid("The resumed scan lost previously measured patches. The previous scan was retained.")
                            }
                            let measured = ids.count
                            guard measured <= expected else { throw ArgumentError.invalid("The result has more patches than the chart layout.") }
                            self.printedStripResult = PrintedStripResult(url: url, ids: ids, total: expected,
                                                                        condition: condition, meterSerial: stripMeter.serial)
                            self.notice = measured == expected ? "Strip measurements saved" : "Partial strip measurements saved"
                        }
                    } catch {
                        self.queue = []
                        self.finish(success: false)
                        self.error = error.localizedDescription
                        return
                    }
                    if command.expectedFiles.contains("monitor.icc") { self.lastProfile = directory.appendingPathComponent("monitor.icc") }
                    self.nextCommand()
                })
            if let stripMeter { watchInstrument(stripMeter.connectionID) }
        } catch { queue = []; finish(success: false); self.error = error.localizedDescription }
    }

    private func receive(_ text: String) {
        guard sessionFailure == nil else { return }
        appendLog(text)
        if watchingInstrumentCommand, !cancelled {
            let recent = instrumentOutputTail + text
            if recent.contains("icoms_usb_transaction:"),
               recent.range(of: #"icoms_usb_transaction:[^\r\n]*failed with 0xe00002(?:c0|d9)\b"#, options: .regularExpression) != nil {
                instrumentDisconnected()
                return
            }
            if let id = instrumentAtLaunch, instrumentWatch == nil,
               recent.range(of: #"Instrument Type:\s*X-Rite i1 Pro 3"#, options: .regularExpression) != nil {
                watchInstrument(id)
            }
            instrumentOutputTail = String(recent.suffix(160))
        }
        let spot = whiteSession && activeMeasurementMode == .spot
        if !needsCompleteCommandOutput || spot || correctionSession {
            commandOutput = String((commandOutput + text).suffix(4000))
        } else {
            guard text.utf8.count <= Self.outputLimit - commandOutput.utf8.count else {
                failSession("Command output exceeded the 1 MiB parsing limit. See the session log.")
                return
            }
            commandOutput += text
        }
        let wasWaiting = waitingForInput
        if correctionSession {
            let correctionWindow = correctionOutputSinceInput + text
            correctionOutputSinceInput = String(correctionWindow.suffix(4000))
            correctionMenuReady = !cancelled && CorrectionMenu.isReady(in: correctionOutputSinceInput)
            correctionCanSave = correctionMenuReady && CorrectionMenu.canSave(in: correctionOutputSinceInput)
            correctionProgress = CorrectionProgress(output: correctionWindow, previous: correctionProgress)
            correctionInstrumentChoices = correctionProgress.instrumentChoices
            updateCorrectionAlignment()
            if correctionMenuReady, correctionMeasuring { revealCorrectionMenu() }
            if correctionMenuReady, correctionSaveRequested {
                if let url = pendingCorrectionURL, (try? CorrectionDocument(url: url)) != nil {
                    do {
                        recordSavedCorrection(try publishCorrection(url))
                        correctionSaved = true
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                correctionSaveRequested = false
            }
        }
        let promptOutput = correctionSession ? correctionOutputSinceInput : commandOutput
        waitingForInput = OutputParser.awaitingInput(in: String(promptOutput.suffix(2000)))
        if waitingForInput && !wasWaiting { inputFocusRequest += 1 }
        patchProgress = correctionMenuReady ? nil : OutputParser.progress(in: String(promptOutput.suffix(4000)))
        if spot, !cancelled, commandReadoutNotice == nil { receiveSpotLines(text) }
    }

    private func receiveSpotLines(_ text: String, atEOF: Bool = false) {
        // PTY reads can split a number or deliver many records together.
        let pieces = text.components(separatedBy: .newlines)
        var changed = false
        for (index, piece) in pieces.enumerated() {
            if !skippingSpotLine {
                spotLine += piece
                // A spotread record is a short text line. Retain the full raw output in the session log.
                if spotLine.utf8.count > 65_536 {
                    if awaitingSpotResult || spotLine.localizedCaseInsensitiveContains("Result is") {
                        missedSpotResult = true
                        awaitingSpotResult = false
                    }
                    spotLine = ""
                    skippingSpotLine = true
                    whiteRecordID = nil
                }
            }
            guard atEOF || index < pieces.count - 1 else { break }
            if !skippingSpotLine {
                changed = processSpotLine(spotLine) || changed
            }
            spotLine = ""
            skippingSpotLine = false
        }
        if changed {
            do { try persistReadings() }
            catch { failSession(error.localizedDescription) }
        }
    }

    private func processSpotLine(_ line: String) -> Bool {
        if let instrument = TextMatch.first(#"(?:Instrument Type|Product Name):[ \t]*([^\r\n]+)"#, in: line) {
            spotInstrument = instrument.trimmingCharacters(in: .whitespaces)
        }
        // A reference may appear before the result on the same line, or between
        // an announcement and its continuation. Only consume the actual result.
        let candidate: String
        if let marker = line.range(of: #"\bResult is\b"#, options: [.regularExpression, .caseInsensitive]) {
            if line.range(of: #"\bResult is\b"#, options: [.regularExpression, .caseInsensitive],
                          range: marker.upperBound..<line.endIndex) != nil {
                missedSpotResult = true
                awaitingSpotResult = false
                whiteRecordID = nil
                return false
            }
            if awaitingSpotResult { missedSpotResult = true }
            awaitingSpotResult = true
            whiteRecordID = nil
            candidate = String(line[marker.lowerBound...])
        } else {
            if awaitingSpotResult, line.range(of: #"^\s*,?\s*(?:XYZ|Yxy)\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
                return false
            }
            candidate = line
        }
        // A reference may also follow a partial XYZ result. Leave the result
        // pending until its own Yxy continuation arrives.
        let end = candidate.range(of: #"\b(?:reference|ref)\b"#, options: [.regularExpression, .caseInsensitive])?.lowerBound
        let measurement = String(candidate[..<(end ?? candidate.endIndex)])
        if awaitingSpotResult, var reading = WhiteReading(output: measurement, observer: activeObserver) {
            awaitingSpotResult = false
            reading.method = DisplayMeasurementMode.spot.rawValue
            recordMeasurementSettings(on: &reading)
            appendReading(reading)
            whiteRecordID = end == nil && reading.cct == nil ? reading.id : nil
            return true
        }
        // A late CCT can precede a reference on this same line.
        defer { if end != nil { whiteRecordID = nil } }
        if let id = whiteRecordID, var last = sessionArchive.latestReading, last.id == id,
                  measurement.range(of: #"^\s*,?\s*(?:CCT|Correlated\s+color\s+temperature)\s*[:=]"#,
                                    options: [.regularExpression, .caseInsensitive]) != nil,
                  let temperature = WhiteReading.temperature(in: measurement), last.cct != temperature {
            whiteRecordID = nil
            last.cct = temperature
            last.source += "\n" + measurement
            sessionArchive.record(last)
            readingHistory.updateLatest(last)
            return true
        }
        return false
    }

    private func watchInstrument(_ id: UInt64) {
        instrumentWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let ids = self.i1Pro3Connections(), !ids.contains(id) {
                    self.instrumentDisconnected()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func instrumentDisconnected() {
        failSession("The instrument disconnected. Reconnect it, refresh the instrument list, and start a new measurement.")
    }

    private func recordMeasurementSettings(on reading: inout WhiteReading) {
        reading.observer = activeObserver
        reading.observerName = activeObserverName
        reading.observerSHA256 = activeObserverSHA256
        reading.correctionPath = activeCorrectionPath
        if activeMeasurementMode == .spot {
            reading.instrumentName = spotInstrument
            return
        }
        reading.instrumentName = TextMatch.first(#"(?:Instrument Type|Product Name):[ \t]*([^\r\n]+)"#, in: commandOutput)?
            .trimmingCharacters(in: .whitespaces)
    }

    func deleteWhiteReadings(_ ids: Set<UUID>) {
        var updated = readingHistory
        updated.remove(ids)
        guard updated.rows.count != readings.count else { return }
        do {
            try persistReadingHistory(updated.rows)
        } catch {
            self.error = "Could not delete the reading. " + error.localizedDescription
            return
        }
        let previousSummary = whitePointReading?.id
        if latestReading?.id != updated.latest?.id || greyscaleReadings.contains(where: { ids.contains($0.id) }) {
            i1ProfilerDisplaySpot = nil
        }
        readingHistory = updated
        if previousSummary != whitePointReading?.id {
            commandReadoutNotice = nil
            latestSlitComparison = nil
            slitComparisonResults = nil
        }
    }

    var greyscaleSummary: String {
        let below = greyscaleReadings.filter { $0.reading.isBelowMeterLuminanceRange == true }.count
        let total = "\(greyscaleReadings.count) of \(DirectPatchPlan.levels.count) levels"
        return below == 0 ? total : "\(total) · \(below) below range"
    }

    func saveReading(_ reading: WhiteReading, greyscalePercent: Int? = nil) throws {
        // An archive write can fail after the history commit. Keep the same ID in
        // both views so retrying the archive needs no second append.
        appendReading(reading, greyscalePercent: greyscalePercent)
        try persistReadings()
    }

    private func appendReading(_ reading: WhiteReading, greyscalePercent: Int? = nil) {
        let row = readingHistory.append(reading, greyscalePercent: greyscalePercent)
        sessionArchive.record(row)
    }

    private func persistReadings() throws {
        do {
            try persistReadingHistory(readings)
            if let directory = currentDirectory {
                let url = directory.appendingPathComponent("readings.json")
                do { try sessionArchive.save(to: url) }
                catch { pendingArchives[url] = sessionArchive; throw error }
            }
        } catch {
            throw ArgumentError.invalid("Could not save the readings. " + error.localizedDescription)
        }
    }

    private func persistReadingHistory(_ history: [WhiteReading]) throws {
        defaults.set(try JSONEncoder().encode(history), forKey: "whiteReadings")
    }

    private func finish(success: Bool) {
        patchStartup?.cancel()
        patchStartup = nil
        patchProgress = nil
        defer { pendingCorrectionObserver = nil }
        clearCorrectionAlignment()
        correctionDisplayID = nil
        correctionMeasuring = false
        patchRunner.cancel()
        if let token = awakeToken { ProcessInfo.processInfo.endActivity(token); awakeToken = nil }
        running = false; whiteSession = false; waitingForInput = false
        correctionSession = false; correctionMenuReady = false; correctionCanSave = false
        correctionInstrumentChoices = []
        var succeeded = success
        var correctionCompleted = false
        if success, !cancelled, let url = pendingCorrectionURL {
            do {
                let saved = try publishCorrection(url)
                try loadCorrection(saved)
                if !correctionSaved || savedCorrectionURL != saved.standardizedFileURL { recordSavedCorrection(saved) }
                correctionSaved = true; correctionCompleted = true; page = .corrections
                notice = "\(correctionDocument?.kind.rawValue ?? "Correction") saved to \(saved.path)"
            } catch { succeeded = false; self.error = "The correction output could not be validated: " + error.localizedDescription }
        }
        pendingCorrectionURL = nil
        if let operation = printedStripOperation, success, !cancelled, let directory = currentDirectory {
            switch operation {
            case .create:
                printedStripLayout = directory.appendingPathComponent("strip.ti2")
                printedStripImage = directory.appendingPathComponent("strip.tif")
                notice = "Chart ready to print"
            case .measure:
                break
            }
        }
        printedStripOperation = nil
        printedStripMeter = nil
        printedStripActive = false
        status = sessionFailure != nil ? "Failed" : cancelled ? "Stopped" : succeeded ? "Complete" : "Failed"
        currentTitle = status == "Failed" ? "Session needs attention" : cancelled ? "Session stopped" : correctionCompleted ? "Correction saved" : notice ?? "Session complete"
        do { try logHandle?.close() }
        catch { logWriteError = error }
        logHandle = nil
        if let logWriteError {
            let warning = "Session log incomplete. " + logWriteError.localizedDescription
            if status == "Complete" {
                status = "Complete with warnings"
                currentTitle = "Session log incomplete"
            }
            error = [error, warning].compactMap { $0 }.joined(separator: "\n")
        }
        refreshProfiles()
    }

    func stop(discardUnsavedReference: Bool = false) {
        if nativeCorrelationStage == .referenceSaveFailed && !discardUnsavedReference {
            confirmingReferenceDiscard = true
            return
        }
        cancelled = true; queue = []
        clearCorrectionAlignment()
        if let stage = nativeCorrelationStage {
            guard stage != .stopping else { return }
            nativeCorrelationStage = .stopping
            nativeCorrelationCapture?.closePatch()
            if let nativeCorrelationTask { nativeCorrelationTask.cancel() }
            else { Task { await finishNativeCorrelationCapture() } }
            return
        }
        if let nativeAssignment { nativeAssignment.cancel(); return }
        if let stage = directStage {
            guard stage != .stopping else { return }
            directStage = .stopping
            directPatch?.close(); directPatch = nil
            if let directTask { directTask.cancel() }
            else { Task { await endDirectMeasurement() } }
            return
        }
        if let printedStripMeterTask { printedStripMeterTask.cancel(); return }
        correlationTask?.cancel()
        instrumentWatch?.cancel()
        runner.cancel(); patchRunner.cancel()
        // No spotread completion callback exists while waiting on dispwin.
        if patchStartup != nil { finish(success: false) }
    }
    private func failSession(_ message: String) {
        guard running, sessionFailure == nil else { return }
        sessionFailure = message; error = message; queue = []
        clearCorrectionAlignment()
        appendLog("\n[Session failed: \(message)]\n")
        runner.cancel(); patchRunner.cancel()
        // No spotread completion callback exists while waiting on dispwin.
        if patchStartup != nil { finish(success: false) }
    }

    var acceptsTerminalInput: Bool {
        running && runner.isRunning && !cancelled && sessionFailure == nil
    }

    func send(_ value: String, completion: @escaping () -> Void = {}) {
        guard !value.isEmpty, acceptsTerminalInput, correctionAlignmentRelease == nil else { return }
        if correctionSession, correctionMenuReady {
            // Send line/Return appends line endings; preserve the terminal bytes
            // while tracking the same single menu action as the named buttons.
            let choice = value.trimmingCharacters(in: .newlines)
            if choice == "3", correctionCanSave { correctionSaveRequested = true }
            if choice == "2" {
                correctionSaved = false
                correctionMeasuring = true
                if let app = correctionApplication, app.isHidden { app.unhide() }
            }
        }
        let session = sessionLogURL
        let commandStage = stageIndex
        let delivered: (Bool) -> Void = { [weak self] success in
            guard let self, self.sessionLogURL == session, self.stageIndex == commandStage else { return }
            if success { completion() }
            else if self.acceptsTerminalInput { self.failSession("The terminal could not accept the input.") }
        }
        correctionOutputSinceInput = ""
        if let patch = correctionAlignmentPatch {
            patch.close()
            correctionAlignmentPatch = nil
            correctionAlignmentRelease = Task { [weak self] in
                // Let the display settle after removing the marker before Argyll can read.
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self else { return }
                self.correctionAlignmentRelease = nil
                guard self.acceptsTerminalInput, self.sessionLogURL == session, self.stageIndex == commandStage else { return }
                self.runner.send(value, completion: delivered)
            }
        } else {
            runner.send(value, completion: delivered)
        }
        waitingForInput = false; correctionMenuReady = false; correctionCanSave = false
        correctionInstrumentChoices = []
    }
    func sendInput(newline: Bool = true) {
        let original = input
        send(original + (newline ? "\n" : "")) { [weak self] in
            if self?.input == original { self?.input = "" }
        }
    }
    func clearOutput() { log = "" }
    private func openSessionLog(_ url: URL) {
        sessionLogURL = url
        logHandle = nil
        logWriteError = nil
        do {
            try Data().write(to: url, options: .withoutOverwriting)
            logHandle = try FileHandle(forWritingTo: url)
        } catch { logWriteError = error }
    }

    var completeSessionLog: String {
        get throws {
            if let logWriteError {
                throw ArgumentError.invalid("The session log is incomplete. " + logWriteError.localizedDescription)
            }
            guard let url = sessionLogURL else { return log }
            return try String(contentsOf: url, encoding: .utf8)
        }
    }

    func appendLog(_ value: String) {
        if logWriteError == nil {
            do {
                let data = Data(value.utf8)
                if let logHandle {
                    try logHandle.write(contentsOf: data)
                } else if !running, let url = sessionLogURL {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                }
            } catch { logWriteError = error }
        }
        log += value
        // Bound the visible tail in bytes. Keep the on-disk session log intact.
        if log.utf8.count > 300_000 {
            let tail = log.utf8.suffix(250_000).drop(while: { $0 & 0xc0 == 0x80 })
            log = String(decoding: tail, as: UTF8.self)
        }
    }

    private func newSession(kind: String, root: URL? = nil, name: String? = nil) throws -> URL {
        let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let display = (name ?? settings.name).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let directory = (root ?? outputURL).appendingPathComponent("\(date.string(from: Date()))_\(display.isEmpty ? kind : display)_\(UUID().uuidString.prefix(5))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // A newer request cancels both the worker and delivery, including errors from obsolete files.
    func readInBackground<Value>(_ read: @escaping @Sendable () throws -> Value,
                                         priority: TaskPriority = .userInitiated, after delay: Duration = .zero,
                                         completion: @escaping @MainActor (StudioModel, Result<Value, Error>) -> Void) -> Task<Void, Never> {
        Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: priority, operation: read)
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            completion(self, result)
        }
    }

    func refreshProfiles(after delay: Duration = .zero) {
        let root = outputURL, imported = importedProfileURLs
        profileScan?.cancel()
        profileScan = readInBackground({
            try ProfileFile.discover(in: root, imported: imported)
        }, priority: .utility, after: delay) { model, result in
            model.profileScan = nil
            if case .success(let profiles) = result {
                model.profiles = profiles
                if model.selectedProfileURL != nil { model.refreshProfilePreview() }
            }
        }
    }

    func chooseFolder(for target: String) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.message = target == "binary" ? "Choose the folder containing dispcal, spotread, and the other ArgyllCMS executables." : "Choose a working folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch target {
        case "binary": binaryPath = url.path; refresh()
        case "expert": expertDirectory = url.path
        default: outputPath = url.path; expertDirectory = url.path; refreshProfiles()
        }
    }

    func openCorrectionsFolder() { openCorrectionDirectory(correctionsDirectory) }

    func openCorrectionDirectory(_ directory: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        } catch { self.error = error.localizedDescription }
    }

    func chooseCorrection() {
        guard !running, !detecting else { return }
        let folder = FileManager.default.fileExists(atPath: correctionsDirectory.path) ? correctionsDirectory : nil
        guard let url = chooseColorFile(extensions: ["ccmx", "ccss"], directory: folder,
            message: "Choose the correction measured for your colorimeter and display. Direct USB uses CCMX files.") else { return }
        do { try loadCorrection(url, apply: true) } catch { self.error = error.localizedDescription }
    }

    func loadCorrection(_ url: URL, apply: Bool = false) throws {
        guard !running else { throw ArgumentError.invalid("Finish the running command before changing correction files.") }
        let document = try CorrectionDocument(url: url)
        guard document.kind.fileExtension == url.pathExtension.lowercased() else { throw ArgumentError.invalid("The correction filename extension does not match its CCMX/CCSS contents.") }
        correctionDocument = document; inspectedCorrectionURL = url.standardizedFileURL
        defaults.set(url.standardizedFileURL.path, forKey: "lastCorrectionPath")
        if validatedCorrectionURL(savedCorrectionURL?.path) == nil {
            updateSavedCorrectionLocation(url)
        }
        if apply { settings.correction = url.standardizedFileURL.path }
        if settings.correction == url.standardizedFileURL.path {
            selectedCorrectionPatchID = document.referencePatchProtocolID
        }
    }

    func copySavedCorrectionPath() {
        guard let url = savedCorrectionURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    func saveCorrectionCopy() {
        guard let source = savedCorrectionURL, !running, !detecting else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = source.lastPathComponent
        panel.allowedContentTypes = [UTType(filenameExtension: source.pathExtension) ?? .data]
        panel.allowsOtherFileTypes = false
        panel.message = "Save a copy of your correction in a folder you can find easily."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do { try saveCorrectionCopy(to: destination) } catch { self.error = error.localizedDescription }
    }

    func saveCorrectionCopy(to destination: URL) throws {
        guard let source = savedCorrectionURL, !running, !detecting else {
            throw ArgumentError.invalid("Finish creation before saving a copy of the correction.")
        }
        let document = try CorrectionDocument(url: source)
        guard destination.pathExtension.lowercased() == document.kind.fileExtension else {
            throw ArgumentError.invalid("Save this correction with the .\(document.kind.fileExtension) extension.")
        }
        if source.standardizedFileURL != destination.standardizedFileURL {
            try copyCorrectionSlitProfile(for: source, into: destination.deletingLastPathComponent())
            try Data(contentsOf: source).write(to: destination, options: .atomic)
        }
        recordSavedCorrection(destination)
        notice = "Correction copy saved to \(destination.path)"
    }

    func chooseCorrectionInput(reference: Bool) {
        guard !running, !detecting else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = reference ? "Choose the reference .ti3 measurements. CCSS creation requires spectral data (dispread -s)." : "Choose the matching colorimeter .ti3 measurements of the same patches."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if reference { correctionSettings.referenceFile = url.path } else { correctionSettings.colorimeterFile = url.path }
    }

    func slitProfileName(mode: SlitFunction.Mode) -> String? { slitProfiles[mode]?.name }

    func chooseSlitFunction(mode: SlitFunction.Mode = .emissive) {
        guard !running, !detecting else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose the measured \(mode.rawValue) slit-function profile for your i1Pro 3 Plus."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try loadSlitFunction(url, mode: mode) }
        catch { self.error = error.localizedDescription }
    }

    func loadSlitFunction(_ url: URL, mode: SlitFunction.Mode) throws {
        guard !running, !detecting else {
            throw ArgumentError.invalid("Finish the running session before changing the slit function.")
        }
        let profile = try SlitFunctionProfile(url: url)
        try profile.function.validate(mode: mode)
        let changed = slitProfiles[mode]?.function.identifier != profile.function.identifier
        slitProfiles[mode] = profile
        if changed { slitProfileChanged(mode) }
        error = nil
    }

    func clearSlitFunction(mode: SlitFunction.Mode = .emissive) {
        guard !running, !detecting else { return }
        if slitProfiles.removeValue(forKey: mode) != nil { slitProfileChanged(mode) }
    }

    private func slitProfileChanged(_ mode: SlitFunction.Mode) {
        switch mode {
        case .emissive:
            if directInstrument == .spectrometer { directSettingsChanged() }
        case .ambient: currentAmbientReading = nil
        default:
            if mode == .init(condition: reflectiveCondition) { currentSwatch = nil }
        }
    }

    func chooseObserver(directUSB: Bool = false) {
        guard !running, !detecting else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = settings.observer == ObserverFile.appleSelection
            ? "Import Apple CMF 2026 X/Y/Z sensitivity curves obtained from Apple or your vendor. A white-point coordinate file is not sufficient. Accepted: Argyll .cmf or uniformly sampled wavelength_nm,x_bar,y_bar,z_bar CSV."
            : "Import an Argyll .cmf file, or CSV with wavelength_nm,x_bar,y_bar,z_bar columns."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try importObserver(url, apple: settings.observer == ObserverFile.appleSelection, directUSB: directUSB) }
        catch { self.error = error.localizedDescription }
    }

    func importObserver(_ source: URL, apple: Bool, directory: URL? = nil, directUSB: Bool = false) throws {
        guard !running, !detecting else { throw ArgumentError.invalid("Finish the running command before replacing observer data.") }
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ArgyllStudio/Observers", isDirectory: true)
        let file = try ObserverFile.importFile(source, directory: folder, directUSB: directUSB)
        var updated = settings
        if apple { updated.appleObserver = file; updated.observer = ObserverFile.appleSelection }
        else { updated.customObserver = file; updated.observer = ObserverFile.customSelection }
        settings = updated
        notice = "Observer data imported. Format and file integrity checked; the source identity is supplied by you."
    }

    func importProfile() {
        guard let url = chooseColorFile(extensions: ["icc", "icm"], message: "Choose an ICC monitor profile.") else { return }
        do {
            try addProfile(url)
            showProfileInLibrary(url)
        } catch { self.error = error.localizedDescription }
    }

    private func chooseColorFile(extensions: Set<String>, directory: URL? = nil, message: String) -> URL? {
        let panel = NSOpenPanel()
        let filter = ColorFilePickerFilter(extensions: extensions)
        panel.delegate = filter
        panel.canChooseDirectories = false
        panel.directoryURL = directory
        panel.message = message
        return withExtendedLifetime(filter) { panel.runModal() == .OK ? panel.url : nil }
    }

    func addProfile(_ source: URL) throws {
        let url = source.standardizedFileURL
        guard ["icc", "icm"].contains(url.pathExtension.lowercased()) else { throw ArgumentError.invalid("Choose an .icc or .icm profile.") }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else { throw ArgumentError.invalid("Choose an ICC profile file.") }
        if !importedProfileURLs.contains(url) { importedProfileURLs.append(url) }
        defaults.set(importedProfileURLs.map(\.path), forKey: "importedProfiles")
        refreshProfiles()
    }

    func exportLog() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "ArgyllStudio-session.log"
        if panel.runModal() == .OK, let url = panel.url {
            do { try completeSessionLog.write(to: url, atomically: true, encoding: .utf8) } catch { self.error = error.localizedDescription }
        }
    }

    var lastGreyscaleRows: [WhiteReading] { greyscaleExport?.rows ?? [] }
    var greyscaleExportRows: [WhiteReading] {
        guard let export = greyscaleExport, export.isComplete else { return [] }
        return export.rows
    }

    func exportGreyscale() {
        guard let export = greyscaleExport else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = export.filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try WhiteReading.csv(export.rows).write(to: url, atomically: true, encoding: .utf8) }
        catch { self.error = error.localizedDescription }
    }

    func exportReadings() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "white-point-readings.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = WhiteReading.csv(readings)
        do { try csv.write(to: url, atomically: true, encoding: .utf8) } catch { self.error = error.localizedDescription }
    }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
