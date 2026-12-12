import AppKit
import SwiftUI
import ArgyllCore

struct ReflectiveSwatchView: View {
    @ObservedObject var model: StudioModel
    @State private var showPrintTools = false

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
        Panel(title: "Latest swatch", subtitle: "\(model.currentSwatch?.condition.rawValue ?? model.reflectiveCondition.rawValue) · Lab · D50 · \(model.currentSwatch?.observer.name ?? model.settings.observerLabel)", icon: "scope") {
            if let identifier = model.currentSwatch?.slitFunctionID {
                Text("Slit correction applied").font(.system(size: 11)).foregroundStyle(Palette.secondary).help(identifier)
            }
            HStack(spacing: 20) {
                Metric(label: "L*", value: number(model.currentSwatch?.lab.x), unit: "")
                Metric(label: "a*", value: number(model.currentSwatch?.lab.y), unit: "")
                Metric(label: "b*", value: number(model.currentSwatch?.lab.z), unit: "")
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
        DisclosureGroup("i1Profiler print tools", isExpanded: $showPrintTools) {
            VStack(alignment: .leading, spacing: 14) {
                densityPanel
                stripPanel
            }.padding(.top, 10)
        }
    }

    private var densityPanel: some View {
        Panel(title: "Reflective density", subtitle: "Status T estimates · 10 nm spectra", icon: "chart.bar.xaxis") {
            if let reading = model.currentSwatch {
                if let absolute = ReflectiveDensity(swatch: reading) {
                    densityValues(absolute, label: "Absolute")
                }
                if let paper = model.densityPaper,
                   let index = model.reflectiveReadings.firstIndex(where: { $0.id == paper.id }) {
                    LabeledContent("Unprinted paper reference", value: "Swatch \(index + 1) · \(paper.condition.rawValue)")
                    if let relative = ReflectiveDensity(swatch: reading, paper: paper) {
                        densityValues(relative, label: "Minus paper")
                    } else {
                        Hint(text: "Measure the swatch and the paper with the same M condition and slit correction.")
                    }
                }
                if stage == .ready {
                    HStack {
                        Button("Use latest as paper reference") { model.setDensityPaper(reading) }.buttonStyle(SmallButton())
                        if model.densityPaper != nil {
                            Button("Clear paper reference") { model.setDensityPaper(nil) }.buttonStyle(SmallButton())
                        }
                    }
                }
            }
            Hint(text: "Measure an unprinted area of the same sheet and set it as the paper reference to subtract its density.")
        }
    }

    private func densityValues(_ density: ReflectiveDensity, label: String) -> some View {
        LabeledContent(label) {
            Text(String(format: "C %.3f   M %.3f   Y %.3f   Visual %.3f",
                        density.cyan, density.magenta, density.yellow, density.visual))
                .monospacedDigit().textSelection(.enabled)
        }
    }

    private var stripPanel: some View {
        Panel(title: "Printed chart strip scan", subtitle: "i1Pro 3 Plus · ArgyllCMS chartread", icon: "barcode.viewfinder") {
            if !model.available.contains(.chartread) {
                Hint(text: "Install ArgyllCMS and refresh tool discovery to enable chart scanning.")
            }
            Group {
                HStack {
                    Button("Choose chart layout…") { model.choosePrintedStripLayout() }.buttonStyle(SmallButton())
                    Menu("Create test chart") {
                        Button("US Letter") { model.createPrintedStripChart(letter: true) }
                        Button("A4") { model.createPrintedStripChart(letter: false) }
                    }.disabled(!model.available.contains(.targen) || !model.available.contains(.printtarg))
                }
                if let layout = model.printedStripLayout {
                    LabeledContent("Layout", value: layout.lastPathComponent).help(layout.path)
                }
                if let chart = model.printedStripImage {
                    Button("Open printable chart") { NSWorkspace.shared.open(chart) }.buttonStyle(SmallButton())
                    Hint(text: "Print at 100% or Actual Size and keep the matching .ti2 layout.")
                }
                Picker("Scan measurement condition", selection: $model.printedStripCondition) {
                    ForEach(ReflectiveCondition.allCases) { condition in Text(condition.title).tag(condition) }
                }
            }.disabled(!model.canPreparePrintedStrip)
            if model.printedStripActive {
                Text(model.currentTitle)
                Button("Show scan console") { model.showConsole = true }.buttonStyle(SmallButton())
                Button("Stop") { model.stop() }.buttonStyle(SmallButton())
            } else {
                Button("Start strip scan") { model.scanPrintedStripChart() }.buttonStyle(PrimaryButton())
                    .disabled(!model.canPreparePrintedStrip || model.printedStripLayout == nil || !model.available.contains(.chartread))
            }
            Hint(text: "Use the matching printed chart, calibration tile, and scan ruler. Follow the console prompts for placement and scan direction.")
            if let result = model.printedStripResult {
                LabeledContent("Last scan", value: "\(result.measured) of \(result.total) patches · \(result.condition.rawValue)")
                HStack {
                    Button("Show saved measurements (.ti3)") { model.reveal(result.url) }.buttonStyle(SmallButton())
                        .help(result.url.path)
                    if result.measured < result.total {
                        Button("Resume last scan") { model.scanPrintedStripChart(resume: true) }.buttonStyle(SmallButton())
                            .disabled(!model.canPreparePrintedStrip || !model.available.contains(.chartread))
                    }
                }
            }
        }
    }

    private var instruction: String {
        let aperture = model.reflectiveCondition.apertureName
        switch stage {
        case nil: return "Connect the meter, fit the \(aperture), and have the matching white calibration tile ready."
        case .tile where model.error != nil: return model.currentTitle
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
                .buttonStyle(PrimaryButton()).disabled(!model.canStartNativeMeasurement)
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
