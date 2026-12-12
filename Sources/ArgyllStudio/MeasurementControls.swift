import SwiftUI
import ArgyllCore

struct SpectrumGridPicker: View {
    @Binding var selection: NativeSpectralGrid

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Spectrum grid", selection: $selection) {
                ForEach(NativeSpectralGrid.allCases, id: \.self) { grid in
                    Text(grid.menuLabel).tag(grid)
                }
            }
            .help("The wavelength spacing of the reconstructed spectrum, shared by White point, Calibration, and Corrections.")
            if selection == .fine {
                Text("The fine grid reports samples every 3.33 nm. X-Rite specifies 10 nm optical resolution.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
        }
    }
}

struct SlitFunctionControls: View {
    @ObservedObject var model: StudioModel
    let mode: SlitFunction.Mode

    var body: some View {
        let name = model.slitProfileName(mode: mode)
        if let name {
            LabeledContent("Slit-function profile", value: name)
                .help("Experimental slit correction · \(mode.grid.menuLabel)")
        }
        HStack {
            Button(name == nil ? "Load measured slit function…" : "Replace slit function…") {
                model.chooseSlitFunction(mode: mode)
            }.buttonStyle(SmallButton())
            if name != nil {
                Button("Clear slit function") { model.clearSlitFunction(mode: mode) }.buttonStyle(SmallButton())
            }
        }.disabled(model.running || model.detecting)
    }
}

extension NativeSpectralGrid {
    var menuLabel: String {
        switch self {
        case .standard: "Standard · 10 nm"
        case .fine: "Fine grid · 3.33 nm"
        }
    }
}

struct MeasurementCorrectionStatus: View {
    @ObservedObject var model: StudioModel
    var showPatchWarning = false

    var body: some View {
        Text(model.settings.correction.isEmpty ? "Measurement correction: none"
             : "Measurement correction: " + URL(fileURLWithPath: model.settings.correction).lastPathComponent)
            .font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(1)
            .help("Change the selection in Corrections → Measurement correction.")
        if showPatchWarning, let warning = model.correctionPatchWarning {
            Hint(icon: "exclamationmark.triangle", text: warning)
        }
    }
}

struct CommandPreviewView: View {
    var commands: [Command]
    var error: String?
    var body: some View {
        if let error {
            Hint(icon: "exclamationmark.circle", text: error)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
                    Text(command.preview).font(.system(size: 11, design: .monospaced)).foregroundStyle(Color.white.opacity(0.8)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct MeasurementControls: View {
    @ObservedObject var model: StudioModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            DeviceSelectors(model: model, displayEnabled: !model.isSpotMeasurement || model.showWhitePatch,
                            monitorHint: model.isSpotMeasurement ? "Selects the dispwin white patch. spotread itself uses the instrument, not a display number." : "Argyll's monitor number; matches dispcal -?.")
            HStack(alignment: .top, spacing: 15) {
                FormField(label: "Observer / CMF (-Q)", hint: model.settings.observer == "1931_2" ? "Standard ICC colour and cd/m² brightness" : "Brightness Y uses the selected observer") {
                    CIEObserverPicker(model: model)
                }
                FormField(label: "Display mode (-y)", hint: "Instrument-specific code; blank = automatic") {
                    TextField("Automatic", text: $model.settings.displayType).textFieldStyle(.roundedBorder)
                }
            }
            Toggle("High resolution spectrum (-H)", isOn: $model.settings.highResolution)
                .help("Request the instrument's high resolution spectral mode. Availability depends on the instrument.")
            if model.isSpotMeasurement {
                Toggle("Show a white patch (dispwin)", isOn: $model.showWhitePatch)
                    .help("Open a static white patch on the selected monitor for spotread. No extra patch process is used for dispcal reports.")
            } else {
                FormField(label: "Drift compensation (-I)", hint: "Extra black/white reference measurements") {
                    Picker("Drift compensation", selection: $model.settings.drift) {
                        Text("Off").tag(""); Text("White · -Iw").tag("w"); Text("Black · -Ib").tag("b"); Text("Both · -Ibw").tag("bw")
                    }
                }
                Text("dispcal opens and controls its own test window. Calibration target settings such as 120 cd/m² or gamma 2.2 do not apply to a measurement report.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Test window and correction options") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Patch scale (-P)").font(.system(size: 11))
                        Slider(value: $model.settings.patchScale, in: 0.5...3, step: 0.1)
                        Text("\(model.settings.patchScale, specifier: "%.1f")×").font(.system(size: 11, design: .monospaced)).frame(width: 35)
                    }
                    Toggle("Black background (-F)", isOn: $model.settings.blackBackground)
                        .help("Fill the area around Argyll's measurement patch with black.")
                    Toggle("Video signal range 16–235 (-E)", isOn: $model.settings.videoRange)
                        .help("Encode patch values for a limited-range video signal. Leave off for normal full-range RGB desktop output.")
                    MeasurementCorrectionStatus(model: model)
                    Text("A colorimeter correction is normally unnecessary for the i1Pro3 Plus spectrometer.")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }.padding(.top, 12)
            }
            FormField(label: model.isSpotMeasurement ? "Additional spotread flags" : "Additional dispcal flags",
                      hint: "Use the controls above for flags they manage. Command lab accepts unrestricted arguments.") {
                if model.isSpotMeasurement {
                    TextField("For example: -Y a (averaging)", text: $model.whiteExtra).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
                } else {
                    TextField("For example: -Y A (non-adaptive integration)", text: $model.reportExtra).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced))
                }
            }
        }.toggleStyle(.checkbox).font(.system(size: 12)).disabled(model.running)
    }
}
