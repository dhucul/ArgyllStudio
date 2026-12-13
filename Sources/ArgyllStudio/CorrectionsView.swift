import AppKit
import SwiftUI
import ArgyllCore

struct CorrectionsView: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        let usesNativeCorrelation = model.usesNativeCorrelation
        HStack(spacing: 18) {
            PageIntro(eyebrow: "03 / Colorimeter corrections", title: "Create a correction file.",
                      detail: "Use your i1Pro3 Plus as the reference spectrometer. CCSS needs that instrument alone; CCMX also needs the colorimeter you want to correct.")
            Spacer(minLength: 0)
            Button("Open Corrections folder") { model.openCorrectionsFolder() }.buttonStyle(SmallButton())
            if model.nativeCorrelationStage == nil { createButton }
        }
        if model.comparingMeters {
            Button("Return to paired comparison") { model.page = .measure }.buttonStyle(SmallButton())
        } else if model.nativeCorrelationStage != nil { nativeCaptureGuide }
        measurementCorrection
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
                .onChange(of: model.correctionSettings.kind) { _, kind in
                    if kind == .ccss && model.correctionSettings.source == .direct { model.correctionSettings.source = .instrument }
                    if kind == .ccmx && model.correctionSettings.source == .instrument { model.correctionSettings.source = .direct }
                }
            Text(model.correctionSettings.kind.detail).font(.system(size: 12)).foregroundStyle(Palette.secondary)
            Picker("Source", selection: $model.correctionSettings.source) {
                ForEach(CorrectionSource.allCases.filter { $0 != .direct || model.correctionSettings.kind == .ccmx }) { source in
                    Text(source.title).tag(source)
                }
            }.pickerStyle(.segmented)
            HStack(alignment: .top, spacing: 18) {
                FormField(label: "Description (-E)", hint: "Descriptive name stored inside the correction") {
                    TextField("Display correction", text: $model.correctionSettings.name).textFieldStyle(.roundedBorder)
                }
                FormField(label: "Output filename", hint: "Files appear in Corrections. The .\(model.correctionSettings.kind.fileExtension) extension is added automatically.") {
                    TextField("display-correction", text: $model.correctionSettings.fileName).textFieldStyle(.roundedBorder)
                }
            }
            HStack(alignment: .top, spacing: 18) {
                if model.correctionSettings.source != .direct {
                    FormField(label: "Display make & model (-I)", hint: "Blank uses the selected monitor's name") {
                        TextField(model.displayName, text: $model.correctionSettings.displayName).textFieldStyle(.roundedBorder)
                    }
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
                        if model.correctionSettings.source != .direct {
                            TextField("Code", text: $model.correctionSettings.technology).textFieldStyle(.roundedBorder).frame(width: 50)
                                .help("Enter another single-character technology code from ccxxmake -??.")
                        }
                    }
                }
            }
            switch model.correctionSettings.source {
            case .direct:
                nativeMeasurementControls
                DirectPatchControls(model: model)
            case .files: inputFiles
            case .instrument: measurementControls
            }
            if model.correctionSettings.source == .direct {
                if model.correctionSettings.referenceColorimetry == .i1ProfilerModel {
                    LabeledContent("Reference observer", value: CIEObserver.cie1931.title).font(.system(size: 12))
                } else {
                    CIEObserverPicker(model: model, native: true)
                }
            } else if usesNativeCorrelation {
                FormField(label: "Reference observer", hint: "Tagged Direct USB charts use their recorded reference observer.") {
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
            if model.correctionSettings.source != .direct && (!usesNativeCorrelation || model.hasAdditionalCorrectionFlags) {
                let hint = usesNativeCorrelation ? "Clear these flags to fit the i1Profiler reference."
                    : "CIE 1931 2° CCMX from files uses native correlation when this field is empty."
                FormField(label: "Additional ccxxmake flags", hint: hint) {
                    TextField("For example: -N or -D 1", text: $model.correctionSettings.extra)
                        .textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
                }
            }
        }.disabled(model.running || model.detecting)
        if usesNativeCorrelation {
            Panel(title: "Monitor correlation", icon: "chart.xyaxis.line") {
                if let error = model.correctionPreviewError { Hint(text: error) }
                if let white = model.correlationWhiteCheck {
                    chromaticityErrors("White Δu′v′ · \(white.sampleCount) readings", raw: white.rawError,
                                       corrected: white.correctedError, fit: model.correlationResult)
                }
                if let spot = model.correlationSpotWhite {
                    let temperatures = [spot.chartCCT.map { String(format: "%.0f K corrected", $0) },
                                        spot.spotCCT.map { String(format: "%.0f K reference", $0) }].compactMap { $0 }
                    LabeledContent("Independent white check",
                                   value: (temperatures + [spot.differenceDescription]).joined(separator: " · "))
                        .font(.system(size: 12))
                }
                if let result = model.correlationResult {
                    if let bypass = result.calibrationCurvesBypassed {
                        LabeledContent("Display curves during capture", value: bypass ? "Bypassed" : "Current calibration")
                    }
                    if result.referenceColorimetry == .i1ProfilerModel {
                        LabeledContent("Fitted reference", value: result.referenceColorimetry.rawValue).font(.system(size: 12))
                    }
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
                    let chromaticity = result.nearBlackChromaticityError
                    chromaticityErrors("Mean near-black Δu′v′", raw: chromaticity.raw, corrected: chromaticity.corrected, fit: result)
                    if let patch = result.validation.first(where: { $0.rgb == SIMD3(repeating: 6) }) {
                        chromaticityErrors("6% gray Δu′v′", raw: patch.rawChromaticityError,
                                           corrected: patch.correctedChromaticityError, fit: result)
                    }
                }
                HStack {
                    if let report = model.correlationReportURL {
                        Button("Reveal validation CSV") { model.reveal(report) }
                    }
                    if let charts = model.correlationChartsURL {
                        Button("Open captured charts") { model.openCorrectionDirectory(charts) }
                    }
                    if model.correctionSettings.source == .direct {
                        Button("Open Measurement Charts folder") { model.openCorrectionDirectory(model.measurementChartsDirectory) }
                    }
                }.buttonStyle(SmallButton())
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

    private var nativeMeasurementControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Display", selection: $model.directDisplayID) {
                Text("Main display").tag(UInt32(0))
                ForEach(NSScreen.screens, id: \.self) { screen in
                    Text(screen.localizedName).tag(NativeDisplayPatch.id(of: screen))
                }
            }
            Toggle("Bypass display calibration curves", isOn: $model.bypassCorrectionCalibration)
                .toggleStyle(.checkbox)
            Hint(text: model.bypassCorrectionCalibration
                 ? "The meter checks three gray patches before each chart and the white check. Each pass uses linear curves, then restores your calibration."
                 : "Both charts and the white check use the current display calibration.")
            LabeledContent("Reference meter (used first)", value: DirectInstrument.spectrometer.rawValue)
            Picker("Reference colorimetry", selection: $model.correctionSettings.referenceColorimetry) {
                ForEach(NativeCorrelationReferenceColorimetry.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            if model.correctionSettings.referenceColorimetry == .i1ProfilerModel {
                LabeledContent("Spectrum grid", value: NativeSpectralGrid.standard.menuLabel)
                Hint(text: "Fits the i1Profiler model’s XYZ, including modeled luminance, from spectra captured without slit correction.")
            } else {
                if model.slitFunctionProfileName == nil {
                    SpectrumGridPicker(selection: $model.directSpectralGrid)
                } else {
                    LabeledContent("Spectrum grid", value: NativeSpectralGrid.fine.menuLabel)
                }
                SlitFunctionControls(model: model, mode: .emissive)
                Text("The reference spectrum grid is used to fit the new CCMX.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
            Picker("Colorimeter", selection: $model.correlationColorimeter) {
                ForEach(DirectInstrument.allCases.filter(\.isColorimeter), id: \.self) { meter in
                    Text(meter.rawValue).tag(meter)
                }
            }
            Hint(text: "Both meters read the same patches. Keep the display preset and brightness fixed while swapping meters.")
        }
    }

    private var nativeCaptureGuide: some View {
        Panel(title: "Direct USB capture", icon: "scope") {
            Text(model.currentTitle).font(.system(size: 13, weight: .semibold))
            LabeledContent("Display curves during capture", value: model.bypassCorrectionCalibration ? "Bypassed" : "Current calibration")
            switch model.nativeCorrelationStage {
            case .tile:
                Button("Calibrate on tile") { model.calibrateNativeCorrelationMeter() }.buttonStyle(PrimaryButton())
            case .referenceReady:
                Button("Measure reference chart") { model.measureNativeCorrelationReference() }.buttonStyle(PrimaryButton())
            case .verificationTile:
                Button("Calibrate for white check") { model.calibrateNativeCorrelationMeter() }.buttonStyle(PrimaryButton())
            case .verificationReady:
                Button("Verify reference white") { model.verifyNativeCorrelationReferenceWhite() }.buttonStyle(PrimaryButton())
            case .betweenMeters:
                Button("Show colorimeter placement patch") { model.showNativeCorrelationColorimeterPatch() }.buttonStyle(PrimaryButton())
            case .colorimeterReady:
                Hint(text: "Move the diffuser away from the lens. The reference chart is saved.")
                Button("Measure colorimeter chart") { model.measureNativeCorrelationColorimeter() }.buttonStyle(PrimaryButton())
            default:
                if let progress = model.patchProgress { ProgressView(value: progress) }
                else { ProgressView().controlSize(.small) }
            }
        }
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
            Text("Select the finished CCMX under Measurement correction. To create an ICC with it, use that colorimeter in Calibration.")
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

    @ViewBuilder
    private func chromaticityErrors(_ label: String, raw: Double?, corrected: Double?, fit: MonitorCorrelation?) -> some View {
        if let raw, let corrected, fit?.referenceObserverID == nil {
            LabeledContent(label, value: String(format: "%.5f → %.5f", raw, corrected))
                .font(.system(size: 12))
        } else if let fit {
            if let raw {
                LabeledContent(label + " · raw CIE 1931", value: String(format: "%.5f", raw))
                    .font(.system(size: 12))
            }
            if let corrected {
                LabeledContent(label + " · corrected " + fit.referenceObserverName, value: String(format: "%.5f", corrected))
                    .font(.system(size: 12))
            }
        }
    }

    private var createButton: some View {
        Group {
            if model.correctionSession {
                Button("Show active creation") { model.showConsole = true }.buttonStyle(PrimaryButton())
            } else {
                Button { model.startCorrection() } label: {
                    let title: String = switch model.correctionSettings.source {
                    case .direct: "Start Direct USB capture"
                    case .instrument: "Start \(model.correctionSettings.kind.rawValue) creation"
                    case .files: "Create \(model.correctionSettings.kind.rawValue) from files"
                    }
                    Label(title, systemImage: "play.fill")
                }.buttonStyle(PrimaryButton()).disabled(!model.canStartCorrection)
            }
        }
    }

    private var measurementCorrection: some View {
        Panel(title: "Measurement correction", icon: "scope") {
            HStack {
                Button("Choose correction…") { model.chooseCorrection() }.buttonStyle(PrimaryButton())
                Spacer()
                Text(model.settings.correction.isEmpty ? "None selected" : "Selected: " + URL(fileURLWithPath: model.settings.correction).lastPathComponent)
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).lineLimit(1).help(model.settings.correction)
                if !model.settings.correction.isEmpty {
                    Button("Clear") { model.settings.correction = "" }.buttonStyle(SmallButton())
                }
            }.disabled(model.running || model.detecting)
            Hint(text: "This file corrects colorimeter readings in White point and Calibration. CCMXs captured with Direct USB require Direct USB. To install an ICC, open Profiles.")
        }
    }

    @ViewBuilder
    private var existingCorrection: some View {
        if let document = model.correctionDocument, let url = model.inspectedCorrectionURL {
            Panel(title: "Correction file details", icon: "doc.text.magnifyingglass") {
                Text(document.title).font(.system(size: 15, weight: .medium)).textSelection(.enabled)
                Text(url.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.secondary).textSelection(.enabled)
                ForEach(["DISPLAY", "TECHNOLOGY", "INSTRUMENT", "REFERENCE", "OBSERVER", "COLORIMETER_MEASUREMENT_ENGINE", "DISPLAY_TYPE_BASE_ID", "DISPLAY_TYPE_REFRESH", "CREATED"], id: \.self) { key in
                    if let value = document.metadata[key] { LabeledContent(key.replacingOccurrences(of: "_", with: " "), value: value).font(.system(size: 11)) }
                }
                if let mode = document.metadata[NativeCorrelationChart.bypassKeyword], ["YES", "NO"].contains(mode) {
                    LabeledContent("Display curves during capture", value: mode == "YES" ? "Bypassed" : "Current calibration")
                        .font(.system(size: 11))
                }
                if let grid = document.referenceSpectralGrid {
                    LabeledContent("Reference spectrum grid", value: grid.menuLabel).font(.system(size: 11))
                }
                if let colorimetry = document.referenceColorimetry {
                    LabeledContent("Reference colorimetry", value: colorimetry.rawValue).font(.system(size: 11))
                }
                if let identifier = document.referenceSlitFunctionID {
                    LabeledContent("Reference slit correction", value: "Applied").font(.system(size: 11)).help(identifier)
                }
                if let id = document.referencePatchProtocolID {
                    LabeledContent("Patch setup", value: DirectPatchProtocol(id: id)?.label ?? id).font(.system(size: 11))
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
                Button("Reveal in Finder") { model.reveal(url) }.buttonStyle(SmallButton())
                DisclosureGroup("Complete file contents") {
                    ScrollView([.vertical, .horizontal]) {
                        Text(document.text).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).padding(12)
                    }.frame(height: 230).background(Palette.inset, in: RoundedRectangle(cornerRadius: 6))
                }.font(.system(size: 12))
            }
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
                    Button("\(instrument.id). \(DirectInstrument.correctionMeterLabel(instrument.name))") {
                        model.selectCorrectionInstrument(instrument)
                    }.buttonStyle(SmallButton()).help(instrument.name)
                }
            } else {
                if let instrument = model.correctionProgress.selectedInstrument {
                    Text("Selected meter: " + DirectInstrument.correctionMeterLabel(instrument.name))
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary).help(instrument.name)
                }
                HStack(spacing: 8) {
                    Button("Select meter") { model.sendCorrectionChoice(1) }.disabled(!model.correctionMenuReady)
                    Button("Measure patches") { model.sendCorrectionChoice(2) }.disabled(!model.correctionMenuReady)
                    Button("Save correction") { model.sendCorrectionChoice(3) }.disabled(!model.correctionMenuReady || !model.correctionCanSave)
                    Button("Finish / Exit") { model.sendCorrectionChoice(4) }.disabled(!model.correctionMenuReady)
                }.buttonStyle(SmallButton())
                if model.correctionAlignmentVisible {
                    Text("Align the meter’s lens with the center crossbar, then click Continue (Space) below.")
                        .font(.system(size: 11)).foregroundStyle(Palette.accent)
                } else if !model.correctionMenuReady {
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
                }.buttonStyle(SmallButton())
                if !compact && model.correctionSession {
                    Text("Choose Finish / Exit to end the session and unlock Measurement correction.")
                        .font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
