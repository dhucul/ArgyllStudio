import SwiftUI
import ArgyllCore

struct AmbientLightView: View {
    @ObservedObject var model: StudioModel

    private var stage: DirectMeasurementStage? { model.ambientSession ? model.directStage : nil }
    private var latest: NativeAmbientReading? { model.currentAmbientReading }

    var body: some View {
        PageIntro(eyebrow: "Direct USB", title: "Ambient light", detail: "Measure illuminance and the colour of the light at your workspace.")
        Panel(title: "i1Pro 3 Plus", icon: "sun.max") {
            CIEObserverPicker(model: model, native: true).disabled(model.running)
            SlitFunctionControls(model: model, mode: .ambient)
            Text(instruction).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            HStack {
                action
                if stage == .ready && model.ambientDiffuserConfirmed {
                    Button("Recalibrate") { model.recalibrateAmbient() }.buttonStyle(SmallButton())
                }
                if stage == .tile || stage == .ready {
                    Button("Finish session") { model.finishDirectMeasurement() }.buttonStyle(SmallButton())
                }
            }
        }
        Panel(title: "Latest reading", subtitle: latest?.observer.name ?? model.settings.observerLabel, icon: "scope") {
            if let identifier = latest?.slitFunctionID {
                Text(latest?.slitCorrectionApplied == true ? "Slit correction applied" : "Slit correction skipped")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).help(identifier)
            }
            HStack(spacing: 20) {
                Metric(label: "Illuminance", value: illuminanceText, unit: "lx")
                if latest?.isBelowColourReportingFloor != true {
                    Metric(label: "Colour temperature", value: number(latest?.colourTemperatureKelvin, digits: 0), unit: "K")
                }
            }
            if latest?.isBelowColourReportingFloor == true {
                Hint(text: "Light level is too low to report colour.")
            }
            if let x = latest?.chromaticityX, let y = latest?.chromaticityY {
                Text("Chromaticity  x \(number(x, digits: 5))  y \(number(y, digits: 5))")
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if let uv = Chromaticity.uvPrime(x: x, y: y) {
                    Text("u′ \(number(uv.x, digits: 6)) · v′ \(number(uv.y, digits: 6))")
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
            if !model.ambientReadings.isEmpty, let directory = model.ambientDirectory {
                Button("Show saved readings") { model.reveal(directory.appendingPathComponent("ambient.json")) }
                    .buttonStyle(SmallButton())
            }
        }
    }

    private var instruction: String {
        switch stage {
        case nil: return "Connect the i1Pro 3 Plus. Have its matching white tile and round ambient-light diffuser ready."
        case .opening: return "Connecting to the i1Pro 3 Plus…"
        case .tile where model.error != nil: return model.currentTitle
        case .tile: return "Remove the diffuser and polarizer. Seat the meter with its standard aperture on the matching white tile."
        case .calibrating: return "Keep the meter on the white tile until calibration completes."
        case .ready:
            if !model.ambientLiftedFromTile { return "Lift the meter off the tile and pause before attaching the diffuser." }
            if !model.ambientDiffuserConfirmed { return "Fit and lock the matching ambient-light diffuser, then confirm it is attached." }
            fallthrough
        case .reading: return "Hold the diffuser where you want to check the light. Face it up for a tabletop check or toward the light source to check that direction. Keep your hands and shadow clear."
        case .stopping: return "Closing the meter connection…"
        case .reviewing: return "Review the captured reading."
        }
    }

    @ViewBuilder private var action: some View {
        switch stage {
        case nil:
            Button("Start ambient session") { model.startAmbientMeasurement() }
                .buttonStyle(PrimaryButton()).disabled(!model.canStartNativeMeasurement)
        case .tile:
            Button("Calibrate on tile") { model.calibrateDirectMeter() }.buttonStyle(PrimaryButton())
                .disabled(model.meterAperture != .standardReference)
        case .ready:
            if model.ambientDiffuserConfirmed {
                Button("Measure ambient light") { model.takeAmbientReading() }.buttonStyle(PrimaryButton())
                    .disabled(!model.canConfirmAmbientDiffuser)
            } else {
                Button("Confirm diffuser attached") { model.confirmAmbientDiffuser() }.buttonStyle(PrimaryButton())
                    .disabled(!model.canConfirmAmbientDiffuser)
            }
        case .opening, .calibrating, .reading, .stopping:
            ProgressView().controlSize(.small)
        case .reviewing:
            EmptyView()
        }
    }

    private func number(_ value: Double?, digits: Int) -> String {
        value.map { String(format: "%.*f", digits, $0) } ?? "—"
    }

    private var illuminanceText: String {
        guard let lux = latest?.illuminanceLux else { return "—" }
        let rounded = number(lux, digits: 1)
        return lux > 0 && rounded == number(0, digits: 1) ? "<0.1" : rounded
    }
}
