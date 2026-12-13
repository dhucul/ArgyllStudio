import SwiftUI
import ArgyllCore

private struct PairedReferencePicker: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        Picker("i1Pro reference", selection: $model.comparisonReference) {
            ForEach(SpectroKitComparison.ReferenceMode.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }.pickerStyle(.segmented).disabled(model.running)
    }
}

struct PairedComparisonControls: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        Panel(title: "Paired comparison", subtitle: "Studio Display XDR · typeA.edr", icon: "rectangle.split.2x1") {
            Text("Read the chart first with the i1Pro 3 Plus, then with the Display Plus HL at the same center mark.")
            Picker("Chart", selection: $model.comparisonChart) {
                ForEach(SpectroKitComparison.Chart.allCases, id: \.self) { chart in
                    Text(chart.title).tag(chart)
                }
            }.pickerStyle(.segmented)
            Text(model.comparisonChart == .quick
                 ? "White, four greys, RGB, CMY and a final white."
                 : "Repeated whites, primaries, secondaries, mixed colours and near-black patches.")
                .font(.caption).foregroundStyle(Palette.secondary)
            PairedReferencePicker(model: model)
            Text("Both calculations use the same i1Pro spectrum. You can switch after capture without measuring again.")
                .font(.caption).foregroundStyle(Palette.secondary)
            Hint(text: "Both passes use the patch area and settling time above, CIE 1931 2° and current display curves. The reference uses standard 10 nm readings. No CCMX is applied or created.")
            Button("Start paired comparison") { model.startSpectroKitComparison() }.buttonStyle(PrimaryButton())
                .disabled(!model.canStartMeasurement || model.hasPendingComparison)
        }.disabled(model.running)
    }
}

struct PairedCaptureGuide: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        PageIntro(eyebrow: "White point / Studio Display XDR", title: "Paired comparison",
                  detail: "i1Pro 3 Plus · \(model.comparisonReference.rawValue)   →   Display Plus HL · SpectroKit typeA.edr")
        Panel(title: model.comparisonChart.title, subtitle: "CIE 1931 2° · Current calibration", icon: "scope") {
            Text(model.currentTitle).font(.headline)
            switch model.nativeCorrelationStage {
            case .tile:
                Hint(text: "Fit the standard aperture, remove the diffuser and open the slider on the matching white tile.")
                Button("Calibrate on tile") { model.calibrateNativeCorrelationMeter() }.buttonStyle(PrimaryButton())
            case .referenceReady:
                Button("Measure i1Pro 3 Plus chart") { model.measureNativeCorrelationReference() }.buttonStyle(PrimaryButton())
            case .referenceSaveFailed:
                Label("The reference is still in memory. You can save it without remeasuring.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                if let failure = model.referenceSaveError {
                    Text(failure).font(.caption).textSelection(.enabled)
                }
                HStack {
                    Button("Retry saving reference") { model.retryPairedReferenceSave() }.buttonStyle(PrimaryButton())
                    Button("Save in another folder…") { model.choosePairedExportFolder() }.buttonStyle(SmallButton())
                }
            case .betweenMeters:
                Button("Show Display Plus HL placement patch") { model.showNativeCorrelationColorimeterPatch() }
                    .buttonStyle(PrimaryButton())
            case .colorimeterReady:
                Hint(text: "Swing the diffuser away and place the HL flush with the display. The reference pass is saved.")
                Button("Measure Display Plus HL chart") { model.measureNativeCorrelationColorimeter() }.buttonStyle(PrimaryButton())
            default:
                if let progress = model.patchProgress { ProgressView(value: progress) }
                else { ProgressView().controlSize(.small) }
            }
            Hint(text: "Keep brightness, preset and room lighting fixed. Each patch changes automatically. Press Esc during a pass to stop.")
        }
    }
}

struct PairedResults: View {
    let result: StudioModel.PairedResult
    @ObservedObject var model: StudioModel
    @State private var expanded = false
    @State private var confirmingDiscard = false

    private func formatted(_ value: Double?, _ format: String) -> String {
        value.map { String(format: format, $0) } ?? "—"
    }

    var body: some View {
        let report = result.report
        let evaluation = report.evaluation(model.comparisonReference)
        let rows = evaluation.rows
        Panel(title: "Paired comparison", subtitle: "Studio Display XDR · typeA.edr · CIE 1931 2°", icon: "rectangle.split.2x1") {
            HStack {
                Text("\(rows.count) patches · \(report.captured.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(Palette.secondary)
                Spacer()
                Button("Clear chart") {
                    if model.hasPendingComparison { confirmingDiscard = true }
                    else { model.clearPairedComparison() }
                }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
                    .help("Remove this chart from view and keep all saved files.")
                    .alert("Discard the unsaved comparison?", isPresented: $confirmingDiscard) {
                        Button("Cancel", role: .cancel) {}
                        Button("Discard", role: .destructive) { model.clearPairedComparison(discardUnsaved: true) }
                    } message: {
                        Text("This removes the readings from memory. Any files already saved will remain on disk.")
                    }
            }
            if let failure = result.exportError {
                Label("Export incomplete. Your readings are still in memory.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(failure).font(.caption).textSelection(.enabled)
                HStack {
                    Button("Retry export") { model.retryPairedExport() }
                    Button("Save in another folder…") { model.choosePairedExportFolder() }
                }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
            }
            PairedReferencePicker(model: model)
            Text("The i1Profiler model recalculates XYZ from the same 10 nm spectra. The HL readings stay fixed.")
                .font(.caption).foregroundStyle(Palette.secondary)
            if let white = evaluation.white {
                LabeledContent("Mean white") {
                    Text("Reference \(formatted(white.referenceXYZ?.y, "%.2f")) · HL \(white.hl.y, specifier: "%.2f") cd/m²")
                    Text("· \(formatted(white.percent, "%+.2f%%")) · Δu′v′ \(formatted(white.deltaUV, "%.6f"))")
                }.font(.system(size: 13, weight: .semibold)).monospacedDigit()
                if let ref = white.referenceXY, let x = white.hl.chromaticityX, let y = white.hl.chromaticityY {
                    Text("White x, y    \(model.comparisonReference.rawValue)  \(ref.x, specifier: "%.5f"), \(ref.y, specifier: "%.5f")     HL  \(x, specifier: "%.5f"), \(y, specifier: "%.5f")")
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
            } else if let warning = evaluation.whiteWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Hint(text: "Mean white is hidden. Check the individual white patches, meter placement and display brightness. Each white must be within 3% Y and 0.0008 Δu′v′ of its meter’s mean.")
            }
            PairedAnalysisView(report: report, mode: model.comparisonReference)
            DisclosureGroup("Patch details · \(rows.count) pairs", isExpanded: $expanded) {
                ScrollView(.horizontal) {
                    Grid(alignment: .trailing, horizontalSpacing: 15, verticalSpacing: 7) {
                        GridRow {
                            Text("#")
                            Text("RGB %")
                            Text(model.comparisonReference == .directUSB ? "i1Pro Y" : "Model Y")
                            Text("HL Y")
                            Text("ΔY")
                            Text("ΔY %")
                            Text("Δu′v′")
                            Text("Status")
                        }.fontWeight(.semibold)
                        ForEach(rows) { row in
                            GridRow {
                                Text("\(row.id)")
                                HStack {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color(red: row.rgb.x, green: row.rgb.y, blue: row.rgb.z))
                                        .frame(width: 18, height: 12)
                                    Text(String(format: "%3.0f %3.0f %3.0f", row.rgb.x * 100, row.rgb.y * 100, row.rgb.z * 100))
                                }
                                Text(formatted(row.referenceXYZ?.y, "%.4f"))
                                Text(formatted(row.hl.y, "%.4f"))
                                Text(formatted(row.deltaY, "%+.4f"))
                                Text(formatted(row.percent, "%+.2f"))
                                Text(formatted(row.deltaUV, "%.6f"))
                                Text(row.status).foregroundStyle(Palette.accent)
                            }
                        }
                    }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding(.vertical, 10)
                }
            }
            if rows.contains(where: { !$0.inRange }) {
                Hint(text: "Direct USB readings outside 0.2–5,000 cd/m² are excluded from both calculations. Switch to Direct USB to see raw Y.")
            }
            HStack {
                if let csv = result.csv {
                    Button("Reveal comparison CSV") { model.reveal(csv) }
                }
                Button("Open session folder") { model.openCorrectionDirectory(result.directory) }
                if !model.hasPendingComparison {
                    Button("Export both references…") { model.choosePairedExportFolder() }
                        .disabled(model.running || model.detecting)
                }
            }.buttonStyle(SmallButton())
        }
    }
}

private struct PairedAnalysisView: View {
    let report: SpectroKitComparison
    let mode: SpectroKitComparison.ReferenceMode

    private func number(_ value: Double?, _ format: String) -> String {
        value.map { String(format: format, $0) } ?? "—"
    }

    private func patch(_ row: SpectroKitComparison.Row) -> String {
        let rgb = [row.rgb.x, row.rgb.y, row.rgb.z].map { String(Int(($0 * 100).rounded())) }
        return "#\(row.id) (RGB \(rgb.joined(separator: "/"))%)"
    }

    var body: some View {
        let analysis = report.evaluation(mode)
        let overall = analysis.summary
        VStack(alignment: .leading, spacing: 10) {
            Text("Meter agreement").font(.headline)
            Text("Each pair has equal weight. Positive bias means the HL reads brighter. Smaller absolute differences indicate closer agreement.")
                .foregroundStyle(Palette.secondary)
            Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text("Reference / patches").gridColumnAlignment(.leading)
                    Text("Pairs Y / u′v′")
                    Text("Y bias")
                    Text("Mean |ΔY| %")
                    Text("Mean |ΔY| cd/m²")
                    Text("Mean Δu′v′")
                }.foregroundStyle(Palette.secondary)
                ForEach(SpectroKitComparison.ReferenceMode.allCases, id: \.self) { reference in
                    summaryRow(reference.rawValue, report.evaluation(reference).summary)
                        .foregroundStyle(reference == mode ? Palette.accent : Color.primary)
                        .fontWeight(reference == mode ? .semibold : .regular)
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(analysis.groups, id: \.group) { item in
                    summaryRow(item.group?.rawValue ?? "", item)
                }
            }.monospacedDigit()
            Text("Both references use the same patches for each metric. Excluded from \(overall.count) pairs · \(overall.excludedLuminanceCount) for Y · \(overall.excludedColourCount) for colour.")
                .font(.caption).foregroundStyle(Palette.secondary)
            Text("Patch groups and details use \(mode.rawValue). Agreement alone cannot establish which meter is more accurate.")
                .font(.caption).foregroundStyle(Palette.secondary)
            if let comparison = referenceComparison {
                Text(comparison).fontWeight(.medium)
            }
            if let bias = overall.biasPercent, let magnitude = overall.meanAbsolutePercent {
                Text("Across \(overall.luminanceCount) patches the HL reads \(direction(bias)) on average. The average gap ignoring direction is \(number(magnitude, "%.2f%%")).")
            } else {
                Text("No usable luminance pairs for this reference. Check the range and sample status below.")
            }
            if let id = overall.largestPercentPatch, let row = analysis.rows.first(where: { $0.id == id }),
               let percent = row.percent, percent != 0 {
                Text("Largest relative luminance gap at \(patch(row)) · \(number(percent, "%+.2f%%")) (\(number(row.deltaY, "%+.4f")) cd/m²)."
                     + (row.group == .shadow ? " Small luminance differences can produce large percentages near black." : ""))
            }
            if let id = overall.largestUVPatch, let row = analysis.rows.first(where: { $0.id == id }),
               let delta = row.deltaUV, delta > 0 {
                Text("Largest chromaticity gap at \(patch(row)) · Δu′v′ \(number(delta, "%.6f")).")
            }
        }.font(.system(size: 12)).textSelection(.enabled)
    }

    private var referenceComparison: String? {
        let common = report.agreement
        func closer(_ a: Double?, _ b: Double?, _ format: String) -> String {
            guard let a, let b else { return "no shared pairs" }
            if number(a, format) == number(b, format) { return "tied at this precision" }
            return a < b ? "Direct USB" : "i1Profiler model"
        }
        guard common.direct.luminanceCount > 0 || common.direct.colourCount > 0 else { return nil }
        let y = closer(common.direct.meanAbsolutePercent, common.modeled.meanAbsolutePercent, "%.2f")
        let uv = closer(common.direct.meanDeltaUV, common.modeled.meanDeltaUV, "%.6f")
        return "Closest to the HL · Luminance (\(common.direct.luminanceCount) pairs) — \(y) · Chromaticity (\(common.direct.colourCount) pairs) — \(uv)"
    }

    private func direction(_ bias: Double) -> String {
        if abs(bias) < 0.005 { return "within 0.005% of the reference" }
        return number(abs(bias), "%.2f%%") + (bias > 0 ? " brighter" : " dimmer")
    }

    private func summaryRow(_ label: String, _ item: SpectroKitComparison.Summary) -> some View {
        GridRow {
            Text(label)
            Text("\(item.luminanceCount) / \(item.colourCount)")
            Text(number(item.biasPercent, "%+.2f%%"))
            Text(number(item.meanAbsolutePercent, "%.2f%%"))
            Text(number(item.meanAbsoluteY, "%.4f"))
            Text(number(item.meanDeltaUV, "%.6f"))
        }
    }
}
