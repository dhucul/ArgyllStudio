import SwiftUI
import ArgyllCore

struct ExpertView: View {
    @ObservedObject var model: StudioModel
    var body: some View {
        PageIntro(eyebrow: "05 / Full command access", title: "Every flag. Your workflow.", detail: "Use the installed monitor, profile, spectral, and video LUT tools with their full command-line arguments.")
        Panel(title: "Command builder", icon: "terminal") {
            HStack(alignment: .top, spacing: 20) {
                FormField(label: "ArgyllCMS tool") {
                    Picker("ArgyllCMS tool", selection: $model.expertTool) { ForEach(ArgyllTool.allCases) { tool in Text(tool.rawValue + (model.available.contains(tool) ? "" : " · missing")).tag(tool) } }
                        .disabled(model.detecting)
                        .onChange(of: model.expertTool) { _, _ in model.loadHelp() }
                }.frame(width: 210)
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.expertTool.summary).font(.system(size: 13, weight: .medium))
                    Link("Open official tool documentation ↗", destination: model.expertTool.documentationURL).font(.system(size: 11)).foregroundStyle(Palette.accent)
                }.padding(.top, 4).frame(maxWidth: .infinity, alignment: .leading)
            }
            FormField(label: "Arguments", hint: "Arguments only, without the tool name. Quote paths containing spaces. Every flag is available here.") {
                TextEditor(text: $model.expertArguments).font(.system(size: 13, design: .monospaced)).scrollContentBackground(.hidden)
                    .padding(10).frame(height: 95).background(Palette.inset, in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.line))
            }
            HStack {
                FormField(label: "Working folder") { TextField("Folder path", text: $model.expertDirectory).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced)) }
                Button("Choose…") { model.chooseFolder(for: "expert") }.buttonStyle(SmallButton()).padding(.top, 22)
            }
            Hint(text: "Arguments go directly to the executable. Shell operators, wildcards, $variables, and ~ are literal text; use absolute paths or paths relative to the working folder. Options such as -C and -M retain Argyll’s own external-command behaviour.")
            Text("This command uses exactly the entered arguments. Include the display (-d), instrument (-c), and any other settings you need; controls on other screens are not added.")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            if model.expertTool == .dispwin {
                Hint(text: "dispwin -r tests video-LUT loading and beeps; it does not measure white point. Uppercase -R belongs to dispcal's native display report.")
            }
            HStack {
                Button { model.loadHelp() } label: { Label("Load installed help (-?)", systemImage: "questionmark.circle") }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
                Spacer()
                Button { model.runExpert() } label: { Label("Run command", systemImage: "play.fill") }.buttonStyle(PrimaryButton()).disabled(model.running || model.detecting || !model.available.contains(model.expertTool))
            }
        }.disabled(model.running)
        Panel(title: "Installed command-line reference", subtitle: "\(model.expertTool.rawValue) \(model.helpFlag)") {
            ScrollView([.vertical, .horizontal]) {
                Text(model.helpText).font(.system(size: 11, design: .monospaced)).foregroundStyle(Color.white.opacity(0.75)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(15)
            }.frame(minHeight: 260, maxHeight: 420).background(Palette.inset, in: RoundedRectangle(cornerRadius: 8))
        }
        Panel(title: "Load an example", icon: "text.alignleft") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 12) {
                example("Native display report · -R", .dispcal, "-R -v -d\(model.settings.display) -c\(model.settings.instrument)")
                example("Current display report", .dispcal, "-v -r -d\(model.settings.display) -c\(model.settings.instrument)")
                example("Spot measurement", .spotread, "-v -e -x -T -c\(model.settings.instrument)")
                example("Inspect an ICC profile", .iccdump, "-v 2 \"/absolute/path/to/profile.icc\"")
                example("Reload installed curves", .dispwin, "-v -d\(model.settings.display) -L")
            }
        }
    }
    private func example(_ name: String, _ tool: ArgyllTool, _ args: String) -> some View {
        Button(name) { model.expertTool = tool; model.expertArguments = args; model.loadHelp() }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
    }
}

struct SettingsView: View {
    @ObservedObject var model: StudioModel
    var body: some View {
        PageIntro(eyebrow: "Workspace settings", title: "Connected to your tools.", detail: "Argyll Studio uses your local ArgyllCMS installation. No Argyll binaries are bundled or downloaded.")
        Panel(title: "ArgyllCMS installation", subtitle: model.legacyToolStatus, icon: "shippingbox") {
            HStack {
                FormField(label: "Executable folder") { TextField("/opt/homebrew/bin", text: $model.binaryPath).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)) }
                Button("Choose…") { model.chooseFolder(for: "binary") }.buttonStyle(SmallButton()).padding(.top, 20)
                Button("Check") { model.refresh() }.buttonStyle(SmallButton()).padding(.top, 20)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), alignment: .leading)], alignment: .leading, spacing: 14) {
                ForEach(ArgyllTool.allCases) { tool in
                    HStack(spacing: 8) {
                        Image(systemName: model.available.contains(tool) ? "checkmark.circle.fill" : "minus.circle").foregroundStyle(model.available.contains(tool) ? Palette.green : Palette.secondary)
                        Text(tool.rawValue).font(.system(size: 11, design: .monospaced))
                    }
                }
            }.padding(.top, 10)
        }.disabled(model.running || model.detecting)
        Panel(title: "Session files", icon: "folder") {
            HStack {
                FormField(label: "Calibration and measurement folder") { TextField("Output folder", text: $model.outputPath).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)) }
                Button("Choose…") { model.chooseFolder(for: "output") }.buttonStyle(SmallButton()).padding(.top, 20)
            }
            Text("Each guided session gets a new folder. Calibration curves, measurements, profiles, commands, and the session log are kept together.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }.disabled(model.running)
        Panel(title: "Manual device selection", icon: "number") {
            HStack(spacing: 35) {
                Stepper("Display \(model.settings.display)", value: $model.settings.display, in: 1...32)
                Stepper("Instrument port \(model.settings.instrument)", value: $model.settings.instrument, in: 1...50)
            }.font(.system(size: 12))
            Hint(text: "Numbers match dispcal -? from this app. A listed serial port does not mean a measuring instrument is connected. Choose your USB i1Pro3 Plus after refreshing.")
            Text("ArgyllCMS 3.5.0 accepts ports 1–50 for dispcal/dispread, and 1–40 for spotread.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
            DisclosureGroup("Device discovery output") {
                ScrollView { Text(model.probeLog).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 220).padding(.top, 12)
            }.font(.system(size: 12))
        }.disabled(model.running)
        HStack {
            Link("ArgyllCMS documentation ↗", destination: URL(string: "https://www.argyllcms.com/doc/ArgyllDoc.html")!)
            Spacer()
            Text("Argyll Studio \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.1") · Independent macOS frontend").foregroundStyle(Palette.secondary)
        }.font(.system(size: 11))
    }
}

struct ConsoleView: View {
    @ObservedObject var model: StudioModel
    @State private var follow = true
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "terminal").foregroundStyle(Palette.accent)
                Text(model.currentTitle).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if model.running { ProgressView().controlSize(.mini) }
                if let progress = model.patchProgress { ProgressView(value: progress).frame(width: 90); Text("\(Int(progress * 100))%").font(.system(size: 10, design: .monospaced)) }
                Spacer()
                Toggle("Follow output", isOn: $follow).toggleStyle(.checkbox).font(.system(size: 10))
                    .help("Keep the latest output and prompts visible. Turn off to read earlier output; turn on to jump back to the latest output.")
                Button("Clear output") { model.clearOutput() }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    .help("Clear displayed text. The full session log, command state, and readings are retained.")
                Button("Export log") { model.exportLog() }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    .help("Export the complete session log, including text cleared from the display.")
                Button { model.showConsole = false } label: { Image(systemName: "xmark").font(.system(size: 10)) }.buttonStyle(.plain)
            }.padding(.horizontal, 20).padding(.vertical, 10)
            if model.correctionSession {
                ScrollView {
                    CorrectionSessionControls(model: model).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18).padding(.bottom, 10)
                }.frame(height: !model.correctionInstrumentChoices.isEmpty ? 175 : model.correctionSaved ? 165 : 120)
            } else if !model.running && model.correctionSaved {
                SavedCorrectionLocationView(model: model, compact: true)
                    .padding(.horizontal, 18).padding(.bottom, 10)
            }
            TerminalOutputView(text: model.log, follow: follow, running: model.acceptsTerminalInput, waitingForInput: model.waitingForInput,
                               focusRequest: model.inputFocusRequest, onInput: { model.send($0) })
            if model.running {
                HStack(spacing: 8) {
                    if model.acceptsTerminalInput {
                        if model.waitingForInput { Image(systemName: "hand.tap").foregroundStyle(Palette.accent).help("Argyll is waiting. Press a key or use Continue. Esc or Q may abort as described in the prompt.") }
                        Button("Continue (Space)") { model.send(" ") }.buttonStyle(SmallButton())
                            .disabled(model.correctionMenuReady || !model.correctionInstrumentChoices.isEmpty)
                            .help("Answer calibration and placement prompts. At the correction menu, choose an action or a meter above.")
                        Button("Return") { model.send("\n") }.buttonStyle(SmallButton()).help("Send a newline, like pressing Return in Terminal.")
                        Button("Esc") { model.send("\u{1b}") }.buttonStyle(SmallButton()).help("Send Escape. Follow the current Argyll prompt for its effect.")
                        TextField("Text or menu choice", text: $model.input).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced)).onSubmit { model.sendInput() }
                        Button("Send keys") { model.sendInput(newline: false) }.buttonStyle(SmallButton()).help("Send the entered characters exactly, without Return; use for a single menu choice.")
                        Button("Send line") { model.sendInput() }.buttonStyle(SmallButton()).help("Send the entered text followed by Return; use for a line of values or a filename.")
                        Menu {
                            Button("Interrupt · Ctrl+C") { model.send("\u{3}") }
                            Button("End input · Ctrl+D") { model.send("\u{4}") }
                            Button("Tab") { model.send("\t") }
                        } label: { Image(systemName: "keyboard") }.fixedSize().help("Additional terminal keys. Click the output area to send keys directly.")
                    }
                    Button("Stop") { model.stop() }.buttonStyle(SmallButton()).foregroundStyle(.red.opacity(0.9)).help("Stop the current process and cancel remaining workflow steps.")
                }.padding(.horizontal, 15).padding(.vertical, 9)
                if model.acceptsTerminalInput {
                    Text(model.correctionMenuReady ? "Choose Select meter, Measure patches, Save correction or Finish / Exit above." : !model.correctionInstrumentChoices.isEmpty ? "Choose a meter above. The app sends its device number without Return." : model.waitingForInput ? "Waiting for input · press any key outside text fields, or click Continue. Read the prompt before using Esc or Q." : "Click the output area to send keyboard input directly. ⌘C copies selected output; text fields keep normal editing.")
                        .font(.system(size: 10)).foregroundStyle(Palette.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.bottom, 8)
                }
            }
        }.background(Palette.sidebar).overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
    }
}
