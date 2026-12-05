import SwiftUI
import ArgyllCore

struct CIEObserverPicker: View {
    @ObservedObject var model: StudioModel
    var native = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Observer / CMF", selection: $model.settings.observer) {
                ForEach(native ? NativeObserver.builtInChoices : CIEObserver.allCases) { observer in
                    Text(observer.title).tag(observer.rawValue)
                }
                Divider()
                Text(model.settings.appleObserver == nil ? "Apple CMF 2026 · import required" : "Apple CMF 2026 · imported")
                    .tag(ObserverFile.appleSelection)
                Text("Custom CMF file…").tag(ObserverFile.customSelection)
                if !isKnownSelection {
                    Text(native ? "Choose a Direct USB observer" : "Custom · \(model.settings.observerLabel)").tag(model.settings.observer)
                }
            }
            .help("Match the observer to the display preset. Studio Display XDR general-use presets use Apple CMF 2026; reference presets use CIE 1931. Selecting Apple requires the actual sensitivity data, not just white-point coordinates.")
            if isFileSelection {
                if let file = model.settings.selectedObserverFile {
                    Text("\(file.originalName) · \(file.bands) bands · \(Int(file.startNM))–\(Int(file.endNM)) nm")
                        .font(.system(size: 10)).foregroundStyle(Palette.secondary).lineLimit(2)
                        .help("Imported file SHA-256: \(file.sha256). Format validation does not verify the publisher's identity.")
                } else {
                    Text("Required observer data has not been imported. Measurements are disabled until a valid file is available.")
                        .font(.system(size: 11)).foregroundStyle(Palette.accent).fixedSize(horizontal: false, vertical: true)
                }
                Button(model.settings.selectedObserverFile == nil ? "Import CMF or CSV…" : "Replace observer data…") { model.chooseObserver(directUSB: native) }
                    .buttonStyle(SmallButton()).disabled(model.running || model.detecting)
                if let file = model.settings.selectedObserverFile {
                    Button("Reveal observer file") { model.reveal(URL(fileURLWithPath: file.path)) }
                        .buttonStyle(SmallButton())
                }
                if model.settings.observer == ObserverFile.appleSelection {
                    Text("Use data obtained from Apple or your vendor. Apple's D65 target is x 0.3144, y 0.3302; those coordinates alone cannot define a CMF.")
                        .font(.system(size: 10)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    Link("Apple measurement guidance", destination: URL(string: "https://support.apple.com/105101")!)
                        .font(.system(size: 11))
                }
            }
        }
    }

    private var isFileSelection: Bool { [ObserverFile.appleSelection, ObserverFile.customSelection].contains(model.settings.observer) }
    private var isKnownSelection: Bool {
        let observers = native ? NativeObserver.builtInChoices : CIEObserver.allCases
        return observers.contains { $0.rawValue == model.settings.observer } || isFileSelection
    }
}
