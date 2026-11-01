import AppKit
import SwiftUI
import ArgyllCore
import UniformTypeIdentifiers

enum Page: String, CaseIterable, Identifiable {
    case calibration = "Calibration", measure = "White point", corrections = "Corrections", profiles = "Profiles", advanced = "Command lab", settings = "Settings"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .calibration: return "display"
        case .measure: return "scope"
        case .corrections: return "waveform.path"
        case .profiles: return "square.stack.3d.up"
        case .advanced: return "terminal"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct ProfileFile: Identifiable {
    var id: String { url.path }
    var url: URL
    var date: Date
    var size: Int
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
    @Published var page: Page = .calibration
    @Published var settings = CalibrationSettings() { didSet { persist() } }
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
    @Published private(set) var savedCorrectionURL: URL?
    @Published private(set) var correctionSession = false
    @Published private(set) var correctionMenuReady = false
    @Published private(set) var correctionCanSave = false
    @Published private(set) var correctionProgress = CorrectionProgress()
    @Published private(set) var correctionInstrumentChoices: [DeviceChoice] = []
    @Published private(set) var correctionSaved = false
    @Published var binaryPath = "/opt/homebrew/bin" { didSet { persist() } }
    @Published var outputPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/ArgyllStudio").path { didSet { persist() } }
    @Published var discovery = Discovery(help: "")
    @Published var available: [ArgyllTool] = []
    @Published var detecting = false
    @Published var helpText = "Select a tool and load its installed command-line help."
    @Published private(set) var helpFlag = "-?"
    @Published var expertTool: ArgyllTool = .dispcal
    @Published var expertArguments = "-?"
    @Published var expertDirectory = ""
    @Published var whiteExtra = ""
    @Published var reportExtra = ""
    @Published var measurementMode: DisplayMeasurementMode = .native
    @Published var showWhitePatch = true
    @Published private(set) var whiteReadoutNotice: String?
    @Published var latestReading: WhiteReading?
    @Published var readings: [WhiteReading] = []
    @Published var profiles: [ProfileFile] = []
    @Published var log = ""
    @Published var running = false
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
    private let probe = TerminalRunner()
    private var queue: [Command] = []
    private var cancelled = false
    private var commandOutput = ""
    private var whiteResultCount = 0
    private var whiteRecordID: UUID?
    private var activeMeasurementMode: DisplayMeasurementMode = .native
    private var activeObserver = "1931_2"
    private var activeObserverName = "CIE 1931 · 2° (standard)"
    private var activeObserverSHA256: String?
    private var awakeToken: NSObjectProtocol?
    private var logHandle: FileHandle?
    private var probeID = UUID()
    private var sessionStarted = Date()
    private var sessionFailure: String?
    private var importedProfileURLs: [URL] = []
    private var pendingCorrectionURL: URL?
    private var correctionSaveRequested = false
    private let defaults: any StudioPreferences
    private var ready = false

    init(defaults: any StudioPreferences = UserDefaults.standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "calibrationSettings"), let saved = try? JSONDecoder().decode(CalibrationSettings.self, from: data) { settings = saved }
        if let data = defaults.data(forKey: "correctionSettings"), let saved = try? JSONDecoder().decode(CorrectionSettings.self, from: data) { correctionSettings = saved }
        settings.observer = CIEObserver.commandValue(settings.observer)
        let savedBinaryPath = defaults.string(forKey: "binaryPath") ?? ""
        binaryPath = ToolLocator.directory(preferred: savedBinaryPath)?.path ?? (savedBinaryPath.isEmpty ? "/opt/homebrew/bin" : savedBinaryPath)
        outputPath = defaults.string(forKey: "outputPath") ?? outputPath
        expertDirectory = FileManager.default.fileExists(atPath: outputPath) ? outputPath : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents").path
        if let data = defaults.data(forKey: "whiteReadings"), let saved = try? JSONDecoder().decode([WhiteReading].self, from: data) { readings = saved; latestReading = saved.last }
        importedProfileURLs = (defaults.stringArray(forKey: "importedProfiles") ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
        ready = true
        // Restore a valid saved copy before loading the independently inspected file.
        savedCorrectionURL = validatedCorrectionURL(defaults.string(forKey: "lastSavedCorrectionPath"))
        let correctionPath = defaults.string(forKey: "lastCorrectionPath") ?? settings.correction
        if !correctionPath.isEmpty { try? loadCorrection(URL(fileURLWithPath: correctionPath)) }
        refreshProfiles()
    }

    func persist() {
        guard ready else { return }
        defaults.set(try? JSONEncoder().encode(settings), forKey: "calibrationSettings")
        defaults.set(try? JSONEncoder().encode(correctionSettings), forKey: "correctionSettings")
        defaults.set(binaryPath, forKey: "binaryPath")
        defaults.set(outputPath, forKey: "outputPath")
    }

    var displayName: String { discovery.displays.first { $0.id == settings.display }?.name ?? "Display \(settings.display) · manual selection" }
    var instrumentName: String { discovery.instruments.first { $0.id == settings.instrument }?.name ?? "i1Pro3 Plus · connect and refresh" }
    var hasInstrument: Bool { discovery.instruments.contains { $0.id == settings.instrument && !$0.name.contains("/dev/cu.") } }
    var binURL: URL { URL(fileURLWithPath: binaryPath, isDirectory: true) }
    var outputURL: URL { URL(fileURLWithPath: outputPath, isDirectory: true) }
    var plannedCommands: [Command] { (try? settings.plan(base: "monitor")) ?? [] }
    var calibrationPreviewError: String? {
        do { _ = try settings.plan(base: "monitor"); return nil } catch { return error.localizedDescription }
    }
    var measurementCommand: Command? { try? buildMeasurementCommand() }
    var measurementPreviewError: String? {
        do { _ = try buildMeasurementCommand(); return nil } catch { return error.localizedDescription }
    }
    var isSpotMeasurement: Bool { measurementMode == .spot }
    var takingSpotReadings: Bool { whiteSession && activeMeasurementMode == .spot }
    var canStart: Bool { !running && !detecting && !runner.isRunning && !patchRunner.isRunning && available.contains(.dispcal) && calibrationPreviewError == nil }
    var canStartMeasurement: Bool {
        !running && !detecting && !runner.isRunning && !patchRunner.isRunning && available.contains(measurementMode.tool)
            && (measurementMode != .spot || !showWhitePatch || available.contains(.dispwin))
            && measurementPreviewError == nil
    }
    var correctionCommand: Command? { try? buildCorrectionCommand() }
    var correctionPreviewError: String? {
        do { _ = try buildCorrectionCommand(); return nil } catch { return error.localizedDescription }
    }
    var canStartCorrection: Bool {
        !running && !detecting && !runner.isRunning && !patchRunner.isRunning
            && available.contains(.ccxxmake) && correctionPreviewError == nil
    }

    private func buildCorrectionCommand() throws -> Command {
        var draft = correctionSettings
        if draft.displayName.isEmpty { draft.displayName = displayName }
        return try draft.command(display: settings.display, instrument: settings.instrument, observer: settings)
    }

    func startCorrection() {
        guard canStartCorrection else { return }
        do {
            let command = try buildCorrectionCommand()
            let directory = try newSession(kind: "Correction")
            try correctionSettings.copyInputs(to: directory)
            try JSONEncoder().encode(correctionSettings).write(to: directory.appendingPathComponent("correction-settings.json"))
            try JSONEncoder().encode(settings).write(to: directory.appendingPathComponent("settings.json"))
            try command.preview.write(to: directory.appendingPathComponent("commands.txt"), atomically: true, encoding: .utf8)
            run([command], directory: directory, correctionOutput: directory.appendingPathComponent(try correctionSettings.outputName()))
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
        correctionSession && !correctionSaved ? nil : savedCorrectionURL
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

    func refresh() {
        guard !running, !detecting else { return }
        available = ToolLocator.available(in: binURL)
        refreshProfiles()
        guard available.contains(.dispcal) else { discovery = Discovery(help: ""); error = "Choose the ArgyllCMS bin folder in Settings."; return }
        detecting = true; probeLog = ""
        let token = UUID(); probeID = token
        do {
            try probe.start(executable: binURL.appendingPathComponent("dispcal"), arguments: ["-?"], directory: FileManager.default.homeDirectoryForCurrentUser,
                output: { [weak self] in self?.probeLog += $0 }, completion: { [weak self] _ in
                    guard let self else { return }
                    self.detecting = false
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
        guard !running, !detecting else { return }
        detecting = true; helpText = ""
        helpFlag = extended ? "-??" : "-?"
        let token = UUID(); probeID = token
        do {
            try probe.start(executable: binURL.appendingPathComponent(expertTool.rawValue), arguments: [helpFlag], directory: FileManager.default.homeDirectoryForCurrentUser,
                output: { [weak self] in self?.helpText += $0 }, completion: { [weak self] _ in self?.detecting = false })
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.detecting, self.probeID == token else { return }; self.probe.cancel()
            }
        } catch { detecting = false; helpText = error.localizedDescription }
    }

    func startCalibration() {
        guard canStart else { return }
        do {
            try settings.validate()
            let directory = try newSession(kind: "Calibration")
            let plan = try settings.plan(base: "monitor")
            try JSONEncoder().encode(settings).write(to: directory.appendingPathComponent("settings.json"))
            try plan.map(\.preview).joined(separator: "\n").write(to: directory.appendingPathComponent("commands.txt"), atomically: true, encoding: .utf8)
            lastProfile = nil
            run(plan, directory: directory)
        } catch { self.error = error.localizedDescription }
    }

    func startWhiteMeasurement() {
        guard !running, !detecting, !runner.isRunning, !patchRunner.isRunning else { return }
        if measurementMode != .spot {
            do {
                let command = try buildMeasurementCommand()
                let directory = try newSession(kind: "Display report")
                latestReading = nil; whiteResultCount = 0; whiteRecordID = nil; whiteReadoutNotice = nil
                activeMeasurementMode = measurementMode
                run([command], directory: directory, white: true)
            } catch { self.error = error.localizedDescription }
            return
        }
        do {
            let command = try settings.whiteMeasurement(extra: whiteExtra)
            let directory = try newSession(kind: "White point")
            latestReading = nil; whiteResultCount = 0; whiteRecordID = nil
            whiteReadoutNotice = SpotreadReadoutPolicy(arguments: command.arguments).notice
            activeMeasurementMode = .spot
            run([command], directory: directory, white: true)
            if showWhitePatch, running {
                let patch = settings.whitePatch()
                try patchRunner.start(executable: binURL.appendingPathComponent(patch.tool.rawValue), arguments: patch.arguments, directory: directory,
                    output: { [weak self] text in self?.appendLog("[white patch] " + text) }, completion: { [weak self] code in
                        guard let self, self.running, self.whiteSession, !self.cancelled, self.sessionFailure == nil else { return }
                        self.failSession("The white patch closed (exit \(code)). Measurement has been stopped. Check the selected display and start a new session to reopen the patch.")
                    })
                // dispwin -m waits for an initial Return before showing its first patch.
                patchRunner.send("\n")
            }
        } catch {
            if running { failSession(error.localizedDescription) } else { self.error = error.localizedDescription }
        }
    }

    func runReport(raw: Bool) {
        guard !running else { return }
        measurementMode = raw ? .native : .calibrated
        startWhiteMeasurement()
    }

    private func buildMeasurementCommand() throws -> Command {
        if measurementMode == .spot { return try settings.whiteMeasurement(extra: whiteExtra) }
        return try settings.report(raw: measurementMode == .native, extra: reportExtra)
    }

    func runExpert() {
        guard !running, !detecting else { return }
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
        let args: [String]
        switch action {
        case "install": args = ["-v", "-d\(settings.display)", "-Su", "-I", url.path]
        case "verify": args = ["-v", "-d\(settings.display)", "-V", url.path]
        default: args = ["-v", "-d\(settings.display)", url.path]
        }
        run([Command(.dispwin, args, title: action == "install" ? "Install profile for current user" : action == "verify" ? "Verify loaded calibration curves" : "Load calibration curves")], directory: url.deletingLastPathComponent())
    }

    func restoreInstalled() {
        run([Command(.dispwin, ["-v", "-d\(settings.display)", "-L"], title: "Reload installed profile calibration")], directory: FileManager.default.homeDirectoryForCurrentUser)
    }

    private func run(_ plan: [Command], directory: URL, white: Bool = false, correctionOutput: URL? = nil) {
        guard !running, !detecting, !runner.isRunning, !patchRunner.isRunning else { return }
        let missing = plan.map(\.tool).filter { !FileManager.default.isExecutableFile(atPath: binURL.appendingPathComponent($0.rawValue).path) }
        guard missing.isEmpty else { error = "Missing tools: " + missing.map(\.rawValue).joined(separator: ", "); return }
        queue = plan; stageIndex = 0; stageCount = plan.count
        cancelled = false; sessionFailure = nil; running = true; whiteSession = white
        pendingCorrectionURL = correctionOutput; correctionSession = correctionOutput != nil
        resetCorrectionProgress()
        if white {
            activeObserver = CIEObserver.commandValue(settings.observer)
            activeObserverName = settings.observerLabel
            activeObserverSHA256 = settings.selectedObserverFile?.sha256
        }
        currentDirectory = directory; log = ""; patchProgress = nil; showConsole = true
        sessionStarted = Date()
        // Unique log filenames also protect existing files in expert working folders.
        let logURL = directory.appendingPathComponent("ArgyllStudio-\(UUID().uuidString.prefix(8)).log")
        sessionLogURL = logURL
        if FileManager.default.createFile(atPath: logURL.path, contents: nil) { logHandle = try? FileHandle(forWritingTo: logURL) }
        if white { appendLog("[Observer: \(activeObserverName); data SHA-256: \(activeObserverSHA256 ?? (CIEObserver(rawValue: activeObserver) != nil ? "built-in" : "not recorded"))]\n") }
        status = "Running"; notice = nil; error = nil; waitingForInput = false
        inputFocusRequest += 1
        awakeToken = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "ArgyllCMS monitor measurement")
        nextCommand()
    }

    private func nextCommand() {
        guard !cancelled, !queue.isEmpty, let directory = currentDirectory else { finish(success: !cancelled); return }
        let command = queue.removeFirst()
        stageIndex += 1; currentTitle = command.title; commandOutput = ""; patchProgress = nil
        appendLog("\n› \(command.preview)\nWorking folder: \(directory.path)\n\n")
        do {
            try runner.start(executable: binURL.appendingPathComponent(command.tool.rawValue), arguments: command.arguments, directory: directory,
                output: { [weak self] text in self?.receive(text) }, completion: { [weak self] code in
                    guard let self else { return }
                    self.waitingForInput = false
                    self.appendLog("\n[\(command.tool.rawValue) exited with status \(code)]\n")
                    if self.sessionFailure != nil { self.finish(success: false); return }
                    if self.cancelled { self.finish(success: false); return }
                    let usageRequested = command.isHelpRequest && (command.arguments.count == 1 || self.commandOutput.localizedCaseInsensitiveContains("usage requested"))
                    if code != 0, !(usageRequested && code == 1) { self.queue = []; self.finish(success: false); self.error = "\(command.tool.rawValue) exited with status \(code). See the session log for details."; return }
                    if let failure = CommandResults.failure(for: command, output: self.commandOutput) {
                        self.queue = []; self.finish(success: false); self.error = failure; return
                    }
                    if command.tool == .dispwin, command.arguments.contains("-V") {
                        self.notice = "Verification passed: the selected calibration curves match this display."
                    }
                    if self.whiteSession, self.activeMeasurementMode != .spot {
                        guard var reading = WhiteReading(reportOutput: self.commandOutput, method: self.activeMeasurementMode.rawValue) else {
                            self.queue = []; self.finish(success: false)
                            self.error = "Argyll did not return a complete monitor report with white level and chromaticity. See the session output for details."
                            return
                        }
                        if self.activeMeasurementMode == .native,
                           self.commandOutput.contains("can't be sure colors are native") {
                            self.whiteReadoutNotice = "Argyll could not bypass video calibration on this display. These measurements describe the available as-is response; native response is not confirmed. See the warning in the console."
                            reading.method = "Native requested · bypass unconfirmed"
                        }
                        reading.date = Date()
                        self.setObserver(on: &reading)
                        self.saveReading(reading)
                        self.notice = self.whiteReadoutNotice != nil ? "Display report complete · see native-response warning" : self.activeMeasurementMode == .native ? "Native display report complete · dispcal -R -v" : "Current calibration report complete · dispcal -r -v"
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
                    if command.expectedFiles.contains("monitor.icc") { self.lastProfile = directory.appendingPathComponent("monitor.icc") }
                    self.nextCommand()
                })
        } catch { queue = []; finish(success: false); self.error = error.localizedDescription }
    }

    private func receive(_ text: String) {
        appendLog(text)
        commandOutput += text
        let wasWaiting = waitingForInput
        waitingForInput = OutputParser.awaitingInput(in: String(commandOutput.suffix(2000)))
        correctionMenuReady = correctionSession && CorrectionMenu.isReady(in: String(commandOutput.suffix(4000)))
        correctionCanSave = correctionSession && CorrectionMenu.canSave(in: String(commandOutput.suffix(4000)))
        if correctionSession {
            correctionProgress = CorrectionProgress(output: commandOutput)
            correctionInstrumentChoices = correctionProgress.instrumentChoices
            if correctionMenuReady, correctionSaveRequested {
                if let url = pendingCorrectionURL, (try? CorrectionDocument(url: url)) != nil {
                    correctionSaved = true
                    recordSavedCorrection(url)
                }
                correctionSaveRequested = false
            }
        }
        if waitingForInput && !wasWaiting { inputFocusRequest += 1 }
        patchProgress = OutputParser.progress(in: String(commandOutput.suffix(4000)))
        guard whiteSession, activeMeasurementMode == .spot, !cancelled, sessionFailure == nil, whiteReadoutNotice == nil,
              var reading = OutputParser.latestWhite(in: commandOutput) else { return }
        reading.method = DisplayMeasurementMode.spot.rawValue
        setObserver(on: &reading)
        let count = commandOutput.components(separatedBy: "Result is").count - 1
        if count != whiteResultCount || whiteRecordID == nil {
            whiteResultCount = count; whiteRecordID = reading.id; readings.append(reading)
            if readings.count > 100 { readings.removeFirst(readings.count - 100) }
        } else if let index = readings.firstIndex(where: { $0.id == whiteRecordID }) {
            reading.id = readings[index].id; reading.date = readings[index].date; readings[index] = reading
        }
        latestReading = reading
        persistReadings()
    }

    private func setObserver(on reading: inout WhiteReading) {
        reading.observer = activeObserver
        reading.observerName = activeObserverName
        reading.observerSHA256 = activeObserverSHA256
    }

    private func saveReading(_ reading: WhiteReading) {
        readings.append(reading)
        if readings.count > 100 { readings.removeFirst(readings.count - 100) }
        latestReading = reading
        persistReadings()
    }

    private func persistReadings() {
        defaults.set(try? JSONEncoder().encode(readings), forKey: "whiteReadings")
        if let directory = currentDirectory { try? JSONEncoder().encode(readings.filter { $0.date >= sessionStarted }).write(to: directory.appendingPathComponent("readings.json")) }
    }

    private func finish(success: Bool) {
        patchRunner.cancel()
        if let token = awakeToken { ProcessInfo.processInfo.endActivity(token); awakeToken = nil }
        running = false; whiteSession = false; waitingForInput = false
        correctionSession = false; correctionMenuReady = false; correctionCanSave = false
        correctionInstrumentChoices = []
        var succeeded = success
        var correctionCompleted = false
        if success, !cancelled, let url = pendingCorrectionURL {
            do {
                try loadCorrection(url)
                if !correctionSaved || savedCorrectionURL != url.standardizedFileURL { recordSavedCorrection(url) }
                correctionSaved = true; correctionCompleted = true; page = .corrections
                notice = "\(correctionDocument?.kind.rawValue ?? "Correction") saved to \(url.path)"
            } catch { succeeded = false; self.error = "The correction output could not be validated: " + error.localizedDescription }
        }
        pendingCorrectionURL = nil
        status = sessionFailure != nil ? "Failed" : cancelled ? "Stopped" : succeeded ? "Complete" : "Failed"
        currentTitle = status == "Failed" ? "Session needs attention" : cancelled ? "Session stopped" : correctionCompleted ? "Correction saved" : notice ?? "Session complete"
        try? logHandle?.close(); logHandle = nil
        refreshProfiles()
    }

    func stop() { cancelled = true; queue = []; runner.cancel(); patchRunner.cancel() }
    private func failSession(_ message: String) {
        guard running, sessionFailure == nil else { return }
        sessionFailure = message; error = message; queue = []
        appendLog("\n[Session failed: \(message)]\n")
        runner.cancel(); patchRunner.cancel()
    }

    func send(_ value: String) {
        guard !cancelled, sessionFailure == nil else { return }
        if correctionSession, correctionMenuReady {
            // Send line/Return appends line endings; preserve the terminal bytes
            // while tracking the same single menu action as the named buttons.
            let choice = value.trimmingCharacters(in: .newlines)
            if choice == "3", correctionCanSave { correctionSaveRequested = true }
            if choice == "2" { correctionSaved = false }
        }
        runner.send(value); waitingForInput = false; correctionMenuReady = false; correctionCanSave = false
        correctionInstrumentChoices = []
    }
    func sendInput() { send(input + "\n"); input = "" }
    func clearOutput() { log = "" }
    var completeSessionLog: String {
        if let url = sessionLogURL, let saved = try? String(contentsOf: url, encoding: .utf8) { return saved }
        return log
    }
    func appendLog(_ value: String) {
        // Bound the live view; the complete output is also streamed into the session file.
        if let data = value.data(using: .utf8) {
            if let handle = logHandle {
                try? handle.write(contentsOf: data)
            } else if !running, let url = sessionLogURL {
                // Copy/export actions can add entries after finish() closes the session handle.
                do {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } catch { /* Keep the live console available if the log is no longer writable. */ }
            }
        }
        log += value
        if log.count > 300000 { log = String(log.suffix(250000)) }
    }

    private func newSession(kind: String) throws -> URL {
        let date = DateFormatter(); date.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = settings.name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let directory = outputURL.appendingPathComponent("\(date.string(from: Date()))_\(name.isEmpty ? kind : name)_\(UUID().uuidString.prefix(5))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func refreshProfiles() {
        let enumerator = FileManager.default.enumerator(at: outputURL, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles])
        let discovered = enumerator?.compactMap { $0 as? URL } ?? []
        var unique: [String: ProfileFile] = [:]
        for item in discovered + importedProfileURLs {
            let url = item.standardizedFileURL
            guard ["icc", "icm"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            unique[url.path] = ProfileFile(url: url, date: values.contentModificationDate ?? .distantPast, size: values.fileSize ?? 0)
        }
        profiles = unique.values.sorted { $0.date == $1.date ? $0.url.path < $1.url.path : $0.date > $1.date }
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

    func chooseCorrection(apply: Bool = true) {
        guard !running, !detecting else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowedContentTypes = []
        panel.message = "Choose a .ccmx or .ccss correction file. Spectrometers such as the i1Pro3 Plus normally use no colorimeter correction."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try loadCorrection(url, apply: apply) } catch { self.error = error.localizedDescription }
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
    }

    func useInspectedCorrection() {
        guard let url = inspectedCorrectionURL, !running, !detecting else { return }
        do { try loadCorrection(url, apply: true) } catch { self.error = error.localizedDescription }
    }

    func useSavedCorrection() {
        guard let url = savedCorrectionURL, !running, !detecting else { return }
        do { try loadCorrection(url, apply: true) } catch { self.error = error.localizedDescription }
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

    func chooseObserver() {
        guard !running, !detecting else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = settings.observer == ObserverFile.appleSelection
            ? "Import Apple CMF 2026 X/Y/Z sensitivity curves obtained from Apple or your vendor. A white-point coordinate file is not sufficient. Accepted: Argyll .cmf or uniformly sampled wavelength_nm,x_bar,y_bar,z_bar CSV."
            : "Import an Argyll .cmf file, or CSV with wavelength_nm,x_bar,y_bar,z_bar columns."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try importObserver(url, apple: settings.observer == ObserverFile.appleSelection) }
        catch { self.error = error.localizedDescription }
    }

    func importObserver(_ source: URL, apple: Bool, directory: URL? = nil) throws {
        guard !running, !detecting else { throw ArgumentError.invalid("Finish the running command before replacing observer data.") }
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ArgyllStudio/Observers", isDirectory: true)
        let file = try ObserverFile.importFile(source, directory: folder)
        var updated = settings
        if apple { updated.appleObserver = file; updated.observer = ObserverFile.appleSelection }
        else { updated.customObserver = file; updated.observer = ObserverFile.customSelection }
        settings = updated
        notice = "Observer data imported. Format and file integrity checked; the source identity is supplied by you."
    }

    func importProfile() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        panel.message = "Choose an ICC monitor profile."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try addProfile(url) } catch { self.error = error.localizedDescription }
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
    func exportReadings() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "white-point-readings.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = WhiteReading.csv(readings)
        do { try csv.write(to: url, atomically: true, encoding: .utf8) } catch { self.error = error.localizedDescription }
    }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
