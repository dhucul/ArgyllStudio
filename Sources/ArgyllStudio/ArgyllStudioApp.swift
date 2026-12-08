import SwiftUI
import AppKit
import ArgyllCore

@main
struct ArgyllStudioApp: App {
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
        WindowGroup {
            StudioView(model: model)
                .preferredColorScheme(.dark)
                .tint(Palette.accent)
                .frame(minWidth: 1120, minHeight: 780)
                .onAppear {
                    delegate.model = model
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    delegate.recoverDisplay { model.refresh(discoverLegacy: false) }
                }
                .onChange(of: model.useNativeCalibration) { _, native in
                    if !native, model.discovery.displays.isEmpty { model.refresh() }
                }
                .alert("Session needs attention", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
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
                Button("Refresh devices") { delegate.recoverDisplay { model.refresh() } }.keyboardShortcut("r").disabled(model.running)
                Button("Measure white point") { model.page = .measure }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Show session console") { model.showConsole.toggle() }.keyboardShortcut("j")
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: StudioModel?
    func recoverDisplay(completion: @escaping () -> Void = {}) {
        guard let model, !model.running, !model.detecting else { return }
        do {
            let journals = try NativeColorSyncCalibration.pendingJournals()
            guard !journals.isEmpty else { completion(); return }
            model.performDisplayOperation("Recover display calibration", completion: completion) {
                try await NativeColorSyncCalibration.recoverInterruptedSessions(journals)
            }
        } catch {
            model.error = error.localizedDescription
            completion()
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) { recoverDisplay() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.running else { return .terminateNow }
        let previousFailure = model.lastDisplayRestoreFailure
        let alert = NSAlert(); alert.messageText = "Stop the active measurement session?"
        alert.informativeText = "Quitting will stop the session and any remaining profiling steps."
        alert.addButton(withTitle: "Keep working"); alert.addButton(withTitle: "Stop and quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        Task {
            let restored = await model.stopForQuit(since: previousFailure)
            sender.reply(toApplicationShouldTerminate: restored)
            if !restored, !sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                let alert = NSAlert()
                alert.messageText = "Display restoration needs attention"
                alert.informativeText = model.error ?? "The previous display calibration could not be confirmed."
                sender.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
        return .terminateLater
    }
}
