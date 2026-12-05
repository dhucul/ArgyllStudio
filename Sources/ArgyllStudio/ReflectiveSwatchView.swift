import SwiftUI
import ArgyllCore

struct ReflectiveSwatchView: View {
    @ObservedObject var model: StudioModel

    private var stage: DirectMeasurementStage? { model.reflectiveSession ? model.directStage : nil }

    var body: some View {
        PageIntro(eyebrow: "Reflective measurement", title: "Printed swatches",
                  detail: "Measure individual printed colours with the X-Rite i1Pro 3 Plus over Direct USB.")
        Panel(title: "Swatch measurement", icon: "swatchpalette") {
            CIEObserverPicker(model: model, native: true).disabled(model.running)
            Picker("Measurement condition", selection: $model.reflectiveCondition) {
                ForEach(ReflectiveCondition.allCases) { condition in Text(condition.title).tag(condition) }
            }.disabled(stage != nil && stage != .tile && stage != .ready)
            SlitFunctionControls(model: model, mode: .init(condition: model.reflectiveCondition))
            if let aperture = model.meterAperture {
                Text(aperture.description).font(.system(size: 12)).foregroundStyle(Palette.secondary)
            }
            Text(instruction).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            HStack {
                action
                if stage == .ready {
                    Button("Recalibrate") { model.recalibrateReflection() }.buttonStyle(SmallButton())
                }
                if stage == .tile || stage == .ready {
                    Button("Finish session") { model.finishDirectMeasurement() }.buttonStyle(SmallButton())
                }
            }
        }
        Panel(title: "Latest swatch", subtitle: "\(model.reflectiveReadings.last?.condition.rawValue ?? model.reflectiveCondition.rawValue) · Lab · D50 · \(model.reflectiveReadings.last?.observer.name ?? model.settings.observerLabel)", icon: "scope") {
            if let identifier = model.reflectiveReadings.last?.slitFunctionID {
                Text("Slit correction applied").font(.system(size: 11)).foregroundStyle(Palette.secondary).help(identifier)
            }
            HStack(spacing: 20) {
                Metric(label: "L*", value: number(model.reflectiveReadings.last?.lab.x), unit: "")
                Metric(label: "a*", value: number(model.reflectiveReadings.last?.lab.y), unit: "")
                Metric(label: "b*", value: number(model.reflectiveReadings.last?.lab.z), unit: "")
            }
            Hint(text: "Optically brightened papers can give different values across measurement conditions.")
        }
        if !model.reflectiveReadings.isEmpty {
            Panel(title: "Session readings", subtitle: "\(model.reflectiveReadings.count) saved", icon: "list.number") {
                ForEach(model.reflectiveReadings.enumerated().suffix(8).reversed(), id: \.element.id) { index, reading in
                    HStack {
                        Text("Swatch \(index + 1)").frame(width: 95, alignment: .leading)
                        Text(reading.condition.rawValue).foregroundStyle(Palette.secondary)
                        Text(reading.date.formatted(date: .omitted, time: .standard)).foregroundStyle(Palette.secondary)
                        Spacer()
                        Text(number(reading.lab.x)).frame(width: 62, alignment: .trailing)
                        Text(number(reading.lab.y)).frame(width: 62, alignment: .trailing)
                        Text(number(reading.lab.z)).frame(width: 62, alignment: .trailing)
                    }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
                if let directory = model.reflectiveDirectory {
                    Button("Show saved spectra") { model.reveal(directory.appendingPathComponent("swatches.json")) }
                        .buttonStyle(SmallButton())
                }
            }
        }
    }

    private var instruction: String {
        let aperture = model.reflectiveCondition.apertureName
        switch stage {
        case nil: return "Connect the meter, fit the \(aperture), and have the matching white calibration tile ready."
        case .tile: return "Fit the \(aperture) and seat the meter on its matching white tile until calibration completes."
        case .ready, .reading: return "With the \(aperture) fitted, hold the meter flat on one colour of the printed swatch."
        case .opening: return "Connecting to the i1Pro 3 Plus…"
        case .calibrating: return "Calibrating on the white tile…"
        case .stopping: return "Closing the meter connection…"
        case .reviewing: return "Review the captured readings."
        }
    }

    @ViewBuilder private var action: some View {
        switch stage {
        case nil:
            Button("Start swatch session") { model.startReflectiveMeasurement() }
                .buttonStyle(PrimaryButton()).disabled(!model.canStartNativeCalibration)
        case .tile:
            Button("Calibrate on tile") { model.calibrateDirectMeter() }.buttonStyle(PrimaryButton())
                .disabled(model.meterAperture?.accepts(model.reflectiveCondition, onTile: true) != true)
        case .ready:
            Button("Measure swatch") { model.takeReflectiveReading() }.buttonStyle(PrimaryButton())
                .disabled(model.meterAperture?.accepts(model.reflectiveCondition, onTile: false) != true)
        case .opening, .calibrating, .reading, .stopping:
            ProgressView().controlSize(.small)
        case .reviewing:
            EmptyView()
        }
    }

    private func number(_ value: Double?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "—"
    }
}
