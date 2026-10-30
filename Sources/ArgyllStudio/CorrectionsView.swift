import SwiftUI
import ArgyllCore

struct CorrectionsView: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        HStack(spacing: 18) {
            PageIntro(eyebrow: "03 / Colorimeter corrections", title: "Create a correction file.",
                      detail: "Use your i1Pro3 Plus as the reference spectrometer. CCSS needs that instrument alone; CCMX also needs the colorimeter you want to correct.")
            Spacer(minLength: 0)
            createButton
        }
        Panel(title: "Correction type & source", icon: "waveform.path") {
            Picker("Correction type", selection: $model.correctionSettings.kind) {
                ForEach(CorrectionKind.allCases) { kind in Text(kind.rawValue + " · ." + kind.fileExtension).tag(kind) }
            }.pickerStyle(.segmented)
            Text(model.correctionSettings.kind.detail).font(.system(size: 12)).foregroundStyle(Palette.secondary)
            Picker("Source", selection: $model.correctionSettings.source) {
                ForEach(CorrectionSource.allCases) { source in Text(source.rawValue).tag(source) }
            }.pickerStyle(.segmented)
            HStack(alignment: .top, spacing: 18) {
                FormField(label: "Description (-E)", hint: "Descriptive name stored inside the correction") {
                    TextField("Display correction", text: $model.correctionSettings.name).textFieldStyle(.roundedBorder)
                }
                FormField(label: "Output filename", hint: ".\(model.correctionSettings.kind.fileExtension) is added automatically; each run uses a new session folder") {
                    TextField("display-correction", text: $model.correctionSettings.fileName).textFieldStyle(.roundedBorder)
                }
            }
            HStack(alignment: .top, spacing: 18) {
                FormField(label: "Display make & model (-I)", hint: "Blank uses the selected monitor's name") {
                    TextField(model.displayName, text: $model.correctionSettings.displayName).textFieldStyle(.roundedBorder)
                }
                FormField(label: "Display technology (-t)", hint: "Generic LCD is appropriate when a more specific backlight type is unknown") {
                    HStack {
                        Picker("Display technology", selection: $model.correctionSettings.technology) {
                            Text("LCD · l").tag("l"); Text("OLED · o").tag("o")
                            Text("CRT · c").tag("c"); Text("Plasma · m").tag("m"); Text("Unknown · u").tag("u")
                            if !["l", "o", "c", "m", "u"].contains(model.correctionSettings.technology) {
                                Text("Custom · " + model.correctionSettings.technology).tag(model.correctionSettings.technology)
                            }
                        }
                        TextField("Code", text: $model.correctionSettings.technology).textFieldStyle(.roundedBorder).frame(width: 50)
                            .help("Enter another single-character technology code from ccxxmake -??.")
                    }
                }
            }
            if model.correctionSettings.source == .files { inputFiles }
            else { measurementControls }
            if model.correctionSettings.kind == .ccmx {
                FormField(label: "Reference observer (-o)", hint: "Shared observer selection. CIE 1931 uses Argyll's default; other choices require reference spectra. 1964_10c is unavailable in this tool.") {
                    CIEObserverPicker(model: model)
                }
            } else {
                Text("CCSS stores display spectra, so no observer flag is applied. A CCSS is separate from an Apple CMF 2026 observer file.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
            FormField(label: "Additional ccxxmake flags", hint: "Options without a named control go here. Command lab keeps unrestricted CLI access.") {
                TextField("For example: -N or -D 1", text: $model.correctionSettings.extra)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
            }
        }.disabled(model.running || model.detecting)
        Panel(title: "Command to run", subtitle: "ccxxmake", icon: "terminal") {
            CommandPreviewView(commands: model.correctionCommand.map { [$0] } ?? [], error: model.correctionPreviewError)
            if !model.available.contains(.ccxxmake) { Hint(text: "ccxxmake is missing from the selected ArgyllCMS folder. Choose a complete installation in Settings.") }
            HStack {
                createButton
                Spacer()
                Button("Installed help & technology codes (-??)") { model.showCorrectionHelp() }
                    .buttonStyle(SmallButton()).disabled(model.running || model.detecting || !model.available.contains(.ccxxmake))
                Link("Official reference", destination: ArgyllTool.ccxxmake.documentationURL).font(.system(size: 11))
            }
        }
        if model.correctionSettings.source == .instrument {
            Panel(title: "Measure, save, then finish", icon: "list.number") {
                Text("1 · Select the i1Pro3 Plus.  2 · Measure its patches and follow the white-reference prompts.  3 · Save the correction.  4 · Exit to finish and check the saved file.")
                    .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                if model.correctionSettings.kind == .ccmx {
                    Text("For CCMX, repeat 1 and 2 with the target colorimeter before saving. Use its intended base display mode (-y), and keep the monitor in the same preset and state for both instruments.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Hint(text: "The console has 1–4 action buttons when ccxxmake's main menu is visible. At calibration or placement prompts use Continue or the keyboard. Save becomes available after the required measurements.")
            }
        }
        existingCorrection
    }

    private var inputFiles: some View {
        VStack(alignment: .leading, spacing: 12) {
            inputFile("Reference measurements (-f)", path: model.correctionSettings.referenceFile, reference: true)
            if model.correctionSettings.kind == .ccmx { inputFile("Colorimeter measurements (-f)", path: model.correctionSettings.colorimeterFile, reference: false) }
            Text(model.correctionSettings.kind == .ccss
                 ? "Choose spectral .ti3 measurements of the display, such as dispread -s output. They are copied to reference.ti3 in the new session before conversion."
                 : "Choose reference and colorimeter .ti3 files measuring matching RGB patches in the same order. Both inputs are copied into the new session before conversion.")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            refreshMode
        }
    }

    private var refreshMode: some View {
        FormField(label: model.correctionSettings.source == .files ? "Missing refresh metadata (-Y)" : "Refresh mode (-Y)",
                  hint: model.correctionSettings.source == .files ? "Automatic uses the file metadata. Select a mode when it is missing; recorded metadata takes precedence." : "Automatic lets Argyll determine the display refresh mode.") {
            Picker("Refresh mode", selection: $model.correctionSettings.refresh) {
                Text("Automatic").tag(""); Text("Refresh · -Y r").tag("r"); Text("Non-refresh · -Y n").tag("n")
            }
        }
    }

    private func inputFile(_ label: String, path: String, reference: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(label).font(.system(size: 12, weight: .medium))
                Text(path.isEmpty ? "Choose a .ti3 file" : path).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.secondary).lineLimit(2).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button("Choose…") { model.chooseCorrectionInput(reference: reference) }.buttonStyle(SmallButton())
        }
    }

    private var measurementControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            DeviceSelectors(model: model, monitorHint: "Selects ccxxmake's test window (-d). The initial instrument port (-c) is shared with the other screens; ccxxmake's menu can switch instruments.")
            HStack {
                Stepper("Patch combination steps (-s): \(model.correctionSettings.steps)", value: $model.correctionSettings.steps, in: 1...16)
                Spacer()
                Toggle("High resolution spectrum (-H)", isOn: $model.correctionSettings.highResolution)
            }
            HStack {
                Text("Patch scale (-P)"); Slider(value: $model.correctionSettings.patchScale, in: 0.5...3, step: 0.1)
                Text("\(model.correctionSettings.patchScale, specifier: "%.1f")×").frame(width: 40)
            }
            Toggle("Black background (-F)", isOn: $model.correctionSettings.blackBackground)
            DisclosureGroup("Instrument modes and refresh options") {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(alignment: .top, spacing: 18) {
                        FormField(label: "Spectrometer mode (-z)", hint: "Instrument-specific code; blank uses default") {
                            TextField("Automatic", text: $model.correctionSettings.spectrometerMode).textFieldStyle(.roundedBorder)
                        }
                        if model.correctionSettings.kind == .ccmx {
                            FormField(label: "Colorimeter base mode (-y)", hint: "The same mode must be used when applying the CCMX") {
                                TextField("Automatic", text: $model.correctionSettings.colorimeterMode).textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    HStack(alignment: .top, spacing: 18) {
                        refreshMode
                        FormField(label: "Refresh rate override (-Y R:Hz)", hint: "Blank = measured; supported range 5–150 Hz") {
                            TextField("Automatic", text: $model.correctionSettings.refreshRate).textFieldStyle(.roundedBorder)
                        }
                    }
                    Toggle("Non-adaptive integration (-Y A)", isOn: $model.correctionSettings.nonAdaptive)
                }.padding(.top, 12)
            }
        }.font(.system(size: 12)).toggleStyle(.checkbox)
    }

    private var createButton: some View {
        Group {
            if model.correctionSession {
                Button("Show active creation") { model.showConsole = true }.buttonStyle(PrimaryButton())
            } else {
                Button { model.startCorrection() } label: {
                    Label(model.correctionSettings.source == .instrument ? "Start \(model.correctionSettings.kind.rawValue) creation" : "Create \(model.correctionSettings.kind.rawValue) from files", systemImage: "play.fill")
                }.buttonStyle(PrimaryButton()).disabled(!model.canStartCorrection)
            }
        }
    }

    private var existingCorrection: some View {
        Panel(title: "Read & use an existing correction", icon: "doc.text.magnifyingglass") {
            HStack {
                Button("Open .ccss or .ccmx…") { model.chooseCorrection(apply: false) }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
                Spacer()
                Text(model.settings.correction.isEmpty ? "Active correction (-X): none" : "Active (-X): " + URL(fileURLWithPath: model.settings.correction).lastPathComponent)
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).lineLimit(1).help(model.settings.correction)
                if !model.settings.correction.isEmpty {
                    Button("Clear active") { model.settings.correction = "" }.buttonStyle(SmallButton()).disabled(model.running)
                }
            }
            if let document = model.correctionDocument, let url = model.inspectedCorrectionURL {
                Text(document.title).font(.system(size: 15, weight: .medium)).textSelection(.enabled)
                Text(url.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.secondary).textSelection(.enabled)
                ForEach(["DISPLAY", "TECHNOLOGY", "INSTRUMENT", "REFERENCE", "DISPLAY_TYPE_BASE_ID", "DISPLAY_TYPE_REFRESH", "CREATED"], id: \.self) { key in
                    if let value = document.metadata[key] { LabeledContent(key.replacingOccurrences(of: "_", with: " "), value: value).font(.system(size: 11)) }
                }
                if let matrix = document.matrix {
                    Grid(alignment: .trailing, horizontalSpacing: 25, verticalSpacing: 8) {
                        ForEach(0..<3, id: \.self) { row in
                            GridRow { ForEach(0..<3, id: \.self) { column in Text(String(format: "%.6g", matrix[row][column])) } }
                        }
                    }.font(.system(size: 13, design: .monospaced)).textSelection(.enabled).padding(.vertical, 10)
                } else {
                    Text("\(document.sampleCount) spectral samples · \(document.spectralBands ?? 0) bands · \(document.wavelengthRange ?? "")")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }
                HStack {
                    Button("Use for measurements (-X)") { model.useInspectedCorrection() }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
                    Button("Reveal in Finder") { model.reveal(url) }.buttonStyle(SmallButton())
                }
                DisclosureGroup("Complete file contents") {
                    ScrollView([.vertical, .horizontal]) {
                        Text(document.text).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).padding(12)
                    }.frame(height: 230).background(Palette.inset, in: RoundedRectangle(cornerRadius: 6))
                }.font(.system(size: 12))
            }
            Hint(text: "CCSS and CCMX correct colorimeter readings for a display. Your i1Pro3 Plus normally needs no correction itself. CCMX is specific to its colorimeter and base mode; CCSS requires a colorimeter with spectral-sensitivity support. New files are checked and opened here after creation, and are applied only when you choose Use for measurements.")
        }
    }
}
