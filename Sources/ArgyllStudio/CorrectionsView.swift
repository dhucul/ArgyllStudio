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
        if model.visibleSavedCorrectionURL != nil {
            Panel(title: "Last saved correction", icon: "checkmark.circle.fill") {
                SavedCorrectionLocationView(model: model)
            }
        }
        if model.correctionSettings.source == .instrument { measurementGuide }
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
            if model.usesNativeCorrelation {
                FormField(label: "Reference observer", hint: "Use recorded CIE 1931 2° XYZ from both meters.") {
                    CIEObserverPicker(model: model)
                }
            } else if model.correctionSettings.kind == .ccmx {
                FormField(label: "Reference observer (-o)", hint: "Shared observer selection. CIE 1931 uses Argyll's default; other choices require reference spectra. 1964_10c is unavailable in this tool.") {
                    CIEObserverPicker(model: model)
                }
            } else {
                Text("CCSS stores display spectra, so no observer flag is applied. A CCSS is separate from an Apple CMF 2026 observer file.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
            if !model.usesNativeCorrelation {
                FormField(label: "Additional ccxxmake flags", hint: "CIE 1931 2° CCMX from files uses native correlation when this field is empty.") {
                    TextField("For example: -N or -D 1", text: $model.correctionSettings.extra)
                        .textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
                }
            }
        }.disabled(model.running || model.detecting)
        if model.usesNativeCorrelation {
            Panel(title: "Monitor correlation", icon: "chart.xyaxis.line") {
                if let error = model.correctionPreviewError { Hint(text: error) }
                if let result = model.correlationResult {
                    Text("Last fit · \(result.fitPatchCount) fit patches · \(result.validationCount) of \(result.validation.count) near-black patches scored")
                        .font(.system(size: 12))
                    if let minimumY = result.referenceMinimumY {
                        Text("Reference lower limit · \(minimumY, specifier: "%.1f") cd/m²").font(.system(size: 11))
                    } else {
                        Hint(text: "The reference meter’s low-light limit is unknown. Verify its range before drawing conclusions.")
                    }
                    if let error = result.nearBlackLuminanceError {
                        LabeledContent("Mean absolute luminance error",
                                       value: String(format: "%.4f → %.4f cd/m²", error.raw, error.corrected))
                            .font(.system(size: 12))
                    } else {
                        Hint(text: "Near-black accuracy is unverified. Include neutral patches at 0–10% drive above the reference meter’s low-light limit.")
                    }
                    if let error = result.nearBlackChromaticityError {
                        LabeledContent("Mean chromaticity error (Δu′v′)",
                                       value: String(format: "%.5f → %.5f", error.raw, error.corrected))
                            .font(.system(size: 12))
                    }
                    if let report = model.correlationReportURL {
                        Button("Reveal validation CSV") { model.reveal(report) }.buttonStyle(SmallButton())
                    }
                }
                createButton
            }
        } else {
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
        }
        existingCorrection
    }

    private var measurementGuide: some View {
        Panel(title: model.correctionSettings.kind == .ccmx ? "CCMX · two meters, in this order" : "CCSS · reference spectrometer only", icon: "list.number") {
            guideStep("1", title: "Read with the i1Pro3 Plus first", detail: "This is the reference spectrometer. Select it, measure the patches, and follow its white-reference and screen-placement prompts.", complete: model.correctionProgress.referenceMeasured)
            if model.correctionSettings.kind == .ccmx {
                guideStep("2", title: "Switch to the i1Display Pro and read again", detail: "This is the colorimeter being corrected. Select it and measure the same patches on the same display. Keep the display preset, brightness and other settings unchanged.", complete: model.correctionProgress.colorimeterMeasured)
            }
            guideStep(model.correctionSettings.kind == .ccmx ? "3" : "2", title: "Save the correction, then finish", detail: model.correctionSettings.kind == .ccmx
                      ? "Save unlocks after both meters finish. Choose Save correction, then Finish / Exit. The result is a .ccmx correction file."
                      : "Save unlocks after the reference spectrometer finishes. Choose Save correction, then Finish / Exit. The result is a .ccss correction file; no second meter is needed.", complete: model.correctionSaved)
            Text("An ICC monitor profile is a separate step. After saving, choose Use for measurements, then open Calibration and select the corrected colorimeter to create the profile. A CCMX must use the same colorimeter base mode it was created with.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            if model.correctionSession { CorrectionSessionControls(model: model) }
            else { Hint(text: "Keep both readings in one creation session. Start creation when ready; selecting a meter alone does not read patches.") }
        }
    }

    private func guideStep(_ number: String, title: String, detail: String, complete: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(complete && (model.correctionSession || model.correctionSaved) ? "✓" : number)
                .font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(Palette.accent)
                .frame(width: 25, height: 25).background(Palette.inset, in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var inputFiles: some View {
        VStack(alignment: .leading, spacing: 12) {
            inputFile("Reference measurements", path: model.correctionSettings.referenceFile, reference: true)
            if model.correctionSettings.kind == .ccmx { inputFile("Uncorrected colorimeter measurements", path: model.correctionSettings.colorimeterFile, reference: false) }
            Text(model.correctionSettings.kind == .ccss
                 ? "Choose spectral .ti3 measurements of the display, such as dispread -s output. They are copied to reference.ti3 in the new session before conversion."
                 : model.usesNativeCorrelation
                    ? "Use the same RGB patches and display settings for both meters. Neutral patches at 0–10% drive are held out for validation. Repeat shadow patches to measure variability."
                    : "Use matching RGB patches in the same order for both meters.")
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
                    Button("Go to Calibration…") { model.page = .calibration }.buttonStyle(SmallButton()).disabled(model.running)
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

/// Kept with the live console as well as the guide so the next action stays visible while reading.
struct CorrectionSessionControls: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.correctionNextInstruction).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.accent)
                .fixedSize(horizontal: false, vertical: true)
            if model.correctionSaved, let url = model.savedCorrectionURL {
                HStack(alignment: .top, spacing: 12) {
                    Text("Saved to: " + url.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Show in Finder") { model.reveal(url) }.buttonStyle(SmallButton())
                }
            }
            if !model.correctionInstrumentChoices.isEmpty {
                Text("Choose the meter below. This selects it; then choose Measure patches.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                ForEach(model.correctionInstrumentChoices) { instrument in
                    Button(instrument.name) { model.selectCorrectionInstrument(instrument) }.buttonStyle(SmallButton())
                }
            } else {
                if let instrument = model.correctionProgress.selectedInstrument {
                    Text("Selected meter: " + instrument.name).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
                HStack(spacing: 8) {
                    Button("Select meter") { model.sendCorrectionChoice(1) }.disabled(!model.correctionMenuReady)
                    Button("Measure patches") { model.sendCorrectionChoice(2) }.disabled(!model.correctionMenuReady)
                    Button("Save correction") { model.sendCorrectionChoice(3) }.disabled(!model.correctionMenuReady || !model.correctionCanSave)
                    Button("Finish / Exit") { model.sendCorrectionChoice(4) }.disabled(!model.correctionMenuReady)
                }.buttonStyle(SmallButton())
                if !model.correctionMenuReady {
                    Text(model.waitingForInput ? "Follow the current calibration or placement prompt below using Continue (Space)." : "Reading or preparing the meter. Wait for the next prompt.")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
            }
        }
    }
}

struct SavedCorrectionLocationView: View {
    @ObservedObject var model: StudioModel
    var compact = false

    var body: some View {
        if let url = model.visibleSavedCorrectionURL {
            VStack(alignment: .leading, spacing: 8) {
                if !compact {
                    Text(url.lastPathComponent).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                }
                Text("Saved to: " + url.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Show in Finder") { model.reveal(url) }
                    Button("Copy path") { model.copySavedCorrectionPath() }
                    Button("Save a copy…") { model.saveCorrectionCopy() }.disabled(model.running || model.detecting)
                    if !compact {
                        Button("Use this correction") { model.useSavedCorrection() }.disabled(model.running || model.detecting)
                    }
                }.buttonStyle(SmallButton())
                if !compact && model.correctionSession {
                    Text("The file is saved. Choose Finish / Exit before applying it or saving a copy.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
