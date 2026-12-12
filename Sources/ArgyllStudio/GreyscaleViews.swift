import ArgyllCore
import SwiftUI

struct GreyscaleInstructions: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DirectPatchPlan.levelList).font(.system(size: 12, weight: .medium)).monospacedDigit()
            Hint(text: "Align on white and keep the meter still. The patches change automatically. The final black patch blends into the surround. Press Esc to stop.")
        }
    }
}

struct GreyscaleExportButton: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        Group {
            if !model.greyscaleExportRows.isEmpty {
                Button(model.greyscaleReadings.isEmpty ? "Export last greyscale CSV…" : "Export greyscale CSV…") {
                    model.exportGreyscale()
                }
            } else if !model.lastGreyscaleRows.isEmpty {
                Button("Export partial greyscale CSV (\(model.lastGreyscaleRows.count)/\(DirectPatchPlan.levels.count))…") {
                    model.exportGreyscale(partial: true)
                }
            }
        }.buttonStyle(SmallButton()).disabled(model.running)
    }
}

struct GreyscaleResults: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        if let first = model.greyscaleReadings.first {
            let showRange = model.greyscaleReadings.contains {
                $0.reading.isBelowMeterLuminanceRange != nil || $0.reading.isAboveMeterLuminanceRange != nil
            }
            Panel(title: "Greyscale readings", subtitle: model.greyscaleSummary, icon: "circle.lefthalf.filled") {
                if first.percent == 100 {
                    let white = first.reading
                    LabeledContent("White · 100%") {
                        Text("\(white.luminance, specifier: "%.2f") \(white.luminanceUnit)")
                        if let cct = white.cct { Text("· \(cct, specifier: "%.0f") K") }
                    }.font(.system(size: 13, weight: .semibold)).monospacedDigit()
                }
                Text(first.reading.observerDescription).font(.caption).foregroundStyle(Palette.secondary)
                Grid(alignment: .trailing, horizontalSpacing: 22, verticalSpacing: 6) {
                    GridRow {
                        Text("Signal")
                        Text("Y (\(first.reading.luminanceUnit))")
                        Text("x")
                        Text("y")
                        Text("CCT (K)")
                        if showRange { Text("Range") }
                    }.fontWeight(.semibold)
                    ForEach(model.greyscaleReadings) { item in
                        let reading = item.reading
                        GridRow {
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(white: Double(item.percent) / 100))
                                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5)))
                                    .frame(width: 24, height: 12)
                                Text("\(item.percent)%").frame(width: 42, alignment: .trailing)
                            }
                            Text(String(format: "%.4f", reading.luminance))
                            Text(reading.chromaticityReliable == false ? "—" : String(format: "%.5f", reading.x))
                            Text(reading.chromaticityReliable == false ? "—" : String(format: "%.5f", reading.y))
                            Text(reading.cct.map { String(format: "%.0f", $0) } ?? "—")
                            if showRange {
                                if reading.isBelowMeterLuminanceRange == true {
                                    Text("Below range").foregroundStyle(Palette.accent)
                                } else if reading.isAboveMeterLuminanceRange == true {
                                    Text("Over range").foregroundStyle(Palette.accent)
                                } else {
                                    Text(reading.isBelowMeterLuminanceRange == false && reading.isAboveMeterLuminanceRange == false
                                         ? "In range" : "—").foregroundStyle(Palette.secondary)
                                }
                            }
                        }
                    }
                }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if model.greyscaleReadings.contains(where: { $0.reading.isBelowMeterLuminanceRange == true }) {
                    Hint(text: "Below 0.2 cd/m², Y is a raw estimate and may be negative due to sensor noise. Colour coordinates and CCT are withheld for those patches.")
                } else if model.greyscaleReadings.contains(where: { $0.reading.chromaticityReliable == false }) {
                    Hint(text: "A dash indicates unavailable colour data.")
                }
                GreyscaleExportButton(model: model)
            }
        }
    }
}
