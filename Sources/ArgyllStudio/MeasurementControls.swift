import SwiftUI
import ArgyllCore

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
                    HStack {
                        Text(model.settings.correction.isEmpty ? "Correction (-X): none" : URL(fileURLWithPath: model.settings.correction).lastPathComponent)
                            .font(.system(size: 11)).lineLimit(1).help(model.settings.correction)
                        Spacer()
                        Button("Choose…") { model.chooseCorrection() }.buttonStyle(SmallButton())
                        if !model.settings.correction.isEmpty { Button("Clear") { model.settings.correction = "" }.buttonStyle(SmallButton()) }
                    }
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
