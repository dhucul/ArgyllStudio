import SwiftUI
import AppKit
import ArgyllCore

@main
enum StudioEntryPoint {
    @MainActor static func main() {
        SpectroKitSpot.handleHelperRequest()
        ArgyllStudioApp.main()
    }
}

struct ArgyllStudioApp: App {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model = StudioModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--self-check") {
            let directory = ToolLocator.directory()
            let count = directory.map { ToolLocator.available(in: $0).count } ?? 0
            print("ArgyllStudio: \(count) tools found in \(directory?.path ?? "no installation")")
            do {
                let plan = try CalibrationSettings().plan(base: "monitor")
                print(plan.map(\.preview).joined(separator: "\n"))
                exit(directory == nil ? 1 : 0)
            } catch { print(error.localizedDescription); exit(1) }
        }
    }

    var body: some Scene {
        WindowGroup(id: "studio") {
            StudioView(model: model, refreshDevices: delegate.refreshDevices)
                .disabled(model.quitState != .idle)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
                .frame(minWidth: 1120, minHeight: 780)
                .onAppear {
                    delegate.model = model
                    delegate.openStudioWindow = { [openWindow] in openWindow(id: "studio") }
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    delegate.recoverDisplay { model.refresh(discoverLegacy: false) }
                }
                .onChange(of: model.useNativeCalibration) { _, native in
                    if !native, model.discovery.displays.isEmpty { model.refresh() }
                }
                .alert("Session needs attention", isPresented: Binding(
                    get: { model.quitState == .idle && model.error != nil },
                    set: { if !$0 && model.quitState == .idle { model.error = nil } }
                )) {
                    if model.hasPendingReadingArchives {
                        Button("Retry saving readings") { model.retryReadingArchives() }
                    }
                    Button("OK") { model.error = nil }
                } message: { Text(model.error ?? "") }
        }
        .defaultSize(width: 1280, height: 900)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Argyll Studio") {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Argyll Studio", .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1", .credits: NSAttributedString(string: "A native monitor workspace for ArgyllCMS.\nIndependent software. ArgyllCMS by Graeme W. Gill.")])
                }
            }
            CommandGroup(after: .newItem) {
                Button("Refresh devices", action: delegate.refreshDevices)
                    .keyboardShortcut("r").disabled(model.running || model.detecting)
                Button("Measure white point") { model.page = .measure }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Show session console") { model.showConsole.toggle() }.keyboardShortcut("j")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: StudioModel?
    var openStudioWindow: (() -> Void)?
    private var pendingQuitReply: ((Bool) -> Void)?
    private var answerStandaloneAlert: ((NSButton) -> Void)?

    var pendingDisplayJournals: @MainActor () throws -> [URL] = NativeColorSyncCalibration.pendingJournals
    var recoverSessions: @MainActor ([URL]) async throws -> Void = NativeColorSyncCalibration.recoverInterruptedSessions

    func refreshDevices() {
        recoverDisplay { [weak model] in model?.refresh() }
    }

    func recoverDisplay(completion: @escaping () -> Void = {}) {
        guard let model, model.quitState == .idle, !model.running, !model.detecting else { return }
        do {
            let journals = try pendingDisplayJournals()
            guard !journals.isEmpty else { completion(); return }
            model.performDisplayOperation("Recover display calibration", completion: completion) { [recoverSessions] in
                try await recoverSessions(journals)
            }
        } catch {
            model.error = error.localizedDescription
            completion()
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) { recoverDisplay() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        model?.quitState != .pending
    }

    private func confirmStop() async -> Bool {
        let alert = NSAlert()
        let pending = model?.unsavedMeasurementURLs.isEmpty == false
        alert.messageText = pending ? "Quit with unsaved measurements?" : "Stop active work and quit?"
        alert.informativeText = pending
            ? "Quitting stops any active work and discards unsaved measurements. Choose Keep working to retry saving."
            : "Quitting will stop the session and any remaining profiling steps."
        if model?.patchPresentation.interruptedForQuit == true {
            alert.informativeText += "\n\nThe fullscreen measurement was interrupted. Start a fresh measurement if you keep working."
        }
        alert.addButton(withTitle: "Keep working")
        let stopButton = alert.addButton(withTitle: pending ? "Discard updates and quit" : "Stop and quit")
        // Use a standalone alert so a system quit event can join a pending local
        // confirmation, even when the last Studio window has already closed.
        return await withCheckedContinuation { continuation in
            alert.layout()
            answerStandaloneAlert = { button in
                alert.window.orderOut(nil)
                continuation.resume(returning: button === stopButton)
            }
            for button in alert.buttons {
                button.target = self
                button.action = #selector(answerConfirmation(_:))
            }
            alert.window.styleMask.remove(.closable)
            // Argyll's positioning marker can sit one level above its screen-saver window.
            alert.window.level = model?.correctionAlignmentVisible == true
                ? NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2) : .modalPanel
            alert.window.center()
            NSApp.activate(ignoringOtherApps: true)
            alert.window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func answerConfirmation(_ button: NSButton) {
        let answer = answerStandaloneAlert
        answerStandaloneAlert = nil
        answer?(button)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let senderPID = event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        let externalQuit = event?.eventClass == kCoreEventClass && event?.eventID == kAEQuitApplication
            && senderPID != ProcessInfo.processInfo.processIdentifier
        let reply: (Bool) -> Void = { sender.reply(toApplicationShouldTerminate: $0) }
        return requestTermination(deferredReply: externalQuit ? reply : nil, confirmStop: {
            await self.confirmStop()
        }, reportRestoreFailure: { message in
            let alert = NSAlert()
            alert.messageText = "Display restoration needs attention"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            sender.activate(ignoringOtherApps: true)
            alert.runModal()
        }, resume: {
            if !sender.windows.contains(where: { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain }) {
                self.openStudioWindow?()
            }
        }, terminate: { sender.terminate(nil) })
    }

    func requestTermination(deferredReply: ((Bool) -> Void)? = nil, confirmStop: @escaping () async -> Bool,
                            reportRestoreFailure: @escaping (String) -> Void, resume: @escaping () -> Void,
                            terminate: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard let model, model.quitState != .approved,
              model.quitState == .pending || model.hasActiveWork || !model.unsavedMeasurementURLs.isEmpty else { return .terminateNow }
        // The sender of a quit Apple event (including loginwindow) needs the final decision.
        if let deferredReply { pendingQuitReply = deferredReply }
        let response: NSApplication.TerminateReply = pendingQuitReply == nil ? .terminateCancel : .terminateLater
        guard model.quitState == .idle else { return response }
        model.quitState = .pending
        let previousFailure = model.lastDisplayRestoreFailure
        Task {
            let initialPending = model.unsavedMeasurementURLs
            let confirmed = await confirmStop()
            // Stopping discards an in-memory reference, so check for new failures before cleanup too.
            let canStop = confirmed && model.unsavedMeasurementURLs.isSubset(of: initialPending)
            let failure = canStop ? await model.stopForQuit(since: previousFailure) : nil
            let allowQuit = canStop && failure == nil && model.unsavedMeasurementURLs.isSubset(of: initialPending)
            let reply = pendingQuitReply
            pendingQuitReply = nil
            if allowQuit {
                model.quitState = .approved
                if let reply { reply(true) }
                else { terminate() }
            } else {
                reply?(false)
                if let failure {
                    reportRestoreFailure(failure)
                    if model.error == failure { model.error = nil }
                }
                model.quitState = .idle
                if model.hasPendingComparison || model.referenceSaveError != nil { model.page = .measure }
                if model.hasPendingReadingArchives {
                    model.error = "Some reading archives are unsaved. Retry saving before quitting."
                }
                resume()
            }
        }
        return response
    }
}
