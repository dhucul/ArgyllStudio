import ArgyllCore
import SwiftUI

struct I1ProfilerExposurePicker: View {
    @Binding var exposure: NativeDisplayExposure

    var body: some View {
        Picker("i1Pro 3 Plus exposure", selection: $exposure) {
            Text("Standard").tag(NativeDisplayExposure.standard)
            Text("i1Profiler-inspired · Extended dark patches").tag(NativeDisplayExposure.extendedDark)
        }
        if exposure == .extendedDark {
            Hint(text: "Dim patches get about six seconds of detector sampling. Select Automatic greyscale sequence to display all ten levels.")
        }
    }
}

struct I1ProfilerDisplayReferenceView: View {
    @ObservedObject var model: StudioModel
    var forChart = false

    var body: some View {
        Panel(title: "Measured i1Profiler reference", subtitle: "CIE 1931 2°", icon: "doc.badge.plus") {
            HStack {
                Button("Import i1Profiler measurements…") { model.chooseI1ProfilerReference() }.buttonStyle(SmallButton())
                if model.i1ProfilerReference != nil {
                    Button("Clear reference") { model.clearI1ProfilerReference() }.buttonStyle(SmallButton())
                }
            }.disabled(model.running)
            if let reference = model.i1ProfilerReference {
                LabeledContent("Reference", value: "\(model.i1ProfilerReferenceName ?? "Display measurements") · \(reference.patches.count) patches")
                let matches = model.i1ProfilerReferenceMatches(forChart: forChart)
                if matches.isEmpty {
                    Hint(text: forChart
                         ? "Run a Direct USB chart with matching RGB patches to compare profile and verification readings."
                         : "Take a Direct USB reading at an RGB level included in the reference.")
                } else {
                    LabeledContent("Matched measurements", value: String(matches.count))
                    if let maximum = matches.map({ abs($0.luminanceDifference) }).max(), forChart {
                        LabeledContent("Largest luminance difference", value: String(format: "%.3f cd/m²", maximum))
                    }
                    ScrollView([.horizontal, .vertical]) {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                            GridRow {
                                Text("RGB (8-bit)")
                                Text("Direct USB XYZ")
                                Text("i1Profiler XYZ")
                                Text("ΔY (cd/m²)")
                                Text("Δu′v′")
                            }.font(.system(size: 11, weight: .semibold))
                            ForEach(matches) { match in
                                GridRow {
                                    Text(String(format: "%.0f, %.0f, %.0f", match.reference.rgb.x * 255,
                                                match.reference.rgb.y * 255, match.reference.rgb.z * 255))
                                    Text(xyzLabel(match.measured.xyz))
                                    Text(xyzLabel(match.reference.xyz))
                                    Text(String(format: "%+.3f", match.luminanceDifference))
                                    Text(match.chromaticityDifference.map { String(format: "%.6f", $0) } ?? "—")
                                }
                            }
                        }.font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    }.frame(height: min(CGFloat(matches.count + 1) * 21, 260))
                }
            }
            Hint(text: "Export Display Measurements (.dmxf) from i1Profiler using the same meter, display preset, and patch setup.")
        }
    }

    private func xyzLabel(_ xyz: SIMD3<Double>) -> String {
        String(format: "%.3f, %.3f, %.3f", xyz.x, xyz.y, xyz.z)
    }
}

struct I1ProfilerMeasurementView: View {
    let reading: WhiteReading?

    var body: some View {
        Panel(title: "i1Profiler comparison", subtitle: "CIE 1931 2°", icon: "waveform.path") {
            if let comparison = reading?.i1ProfilerComparison {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    GridRow {
                        Text("")
                        Text("Direct USB")
                        Text("i1Profiler model")
                    }.font(.system(size: 11, weight: .semibold))
                    GridRow {
                        Text("Patch luminance")
                        Text("\(comparison.directXYZ.y, specifier: "%.2f") cd/m²")
                        Text("\(comparison.modeledXYZ.y, specifier: "%.2f") cd/m²")
                    }
                    GridRow {
                        Text("XYZ")
                        Text(xyzLabel(comparison.directXYZ))
                        Text(xyzLabel(comparison.modeledXYZ))
                    }
                    GridRow {
                        Text("x, y")
                        Text(i1ProfilerXYLabel(comparison.directXY))
                        Text(i1ProfilerXYLabel(comparison.modeledXY))
                    }
                    GridRow {
                        Text("CCT")
                        Text(kelvinLabel(comparison.directCCT))
                        Text(kelvinLabel(comparison.modeledCCT))
                    }
                }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if let difference = comparison.chromaticityDifference {
                    LabeledContent("Difference on the same spectrum (Δu′v′)", value: String(format: "%.6f", difference))
                }
                Hint(text: "Both columns use the same Direct USB spectrum and CIE 1931 observer. The modeled Y is a comparison value. Absolute luminance agreement still needs a paired meter test.")
            } else {
                Hint(text: "For XYZ comparison, take an in-range Direct USB reading with the i1Pro 3 Plus using Standard · 10 nm and no slit correction.")
                if let reading, reading.observer == "1931_2", reading.chromaticityReliable != false,
                   reading.isAboveMeterLuminanceRange != true,
                   let cct = I1ProfilerColorimetry.correlatedColorTemperature(xy: SIMD2(reading.x, reading.y)) {
                    LabeledContent("Robertson CCT from the reported x, y", value: kelvinLabel(cct))
                }
            }
            DisclosureGroup("How the two paths calculate XYZ") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The X-Rite SDK fits dark from two exposures, linearizes the detector counts and applies a 36 × 128 wavelength matrix, factory stray-light correction and exposure-normalized gains. i1Profiler converts the resulting spectrum to display XYZ in Prism. The SDK’s tristimulus call supplies a separate D50 Lab result.")
                    Text("Direct USB uses shielded pixels to scale its dark offsets, reconstructs bands with cubic interpolation and triangular weighting, and applies factory stray-light correction and gains. Its XYZ integral treats the reconstructed spectrum as piecewise linear.")
                    Text("The i1Profiler model starts with the captured 10 nm spectrum. It uses Sprague weights, equal-energy normalization and Robertson CCT. Direct USB CCT uses a numerical search of the Planckian locus. Both obtain x and y by dividing X and Y by X + Y + Z.")
                    Text("On identical synthetic samples, the chromaticity difference was about 0.00003 Δu′v′ for smooth daylight and 0.00054 for narrow RGB peaks. Modeled Y was about 6% lower for both test spectra. Absolute luminance agreement still needs paired meter readings.")
                }.font(.system(size: 12)).foregroundStyle(Palette.secondary).padding(.top, 8)
            }
        }
    }

    private func kelvinLabel(_ value: Double?) -> String {
        value.map { String(format: "%.1f K", $0) } ?? "—"
    }

    private func xyzLabel(_ xyz: SIMD3<Double>) -> String {
        String(format: "%.3f, %.3f, %.3f", xyz.x, xyz.y, xyz.z)
    }
}

struct I1ProfilerTargetSourcePicker: View {
    @Binding var useI1Profiler: Bool

    var body: some View {
        Picker("White target source", selection: $useI1Profiler) {
            Text("ArgyllStudio").tag(false)
            Text("i1Profiler").tag(true)
        }.pickerStyle(.segmented)
    }
}

struct I1ProfilerTargetPicker: View {
    @Binding var target: I1ProfilerWhitePoint

    var body: some View {
        Picker("i1Profiler white target", selection: $target) {
            ForEach(I1ProfilerWhitePoint.allCases) { option in Text(option.title).tag(option) }
        }
    }
}

struct I1ProfilerTargetDetails: View {
    let target: I1ProfilerWhitePoint
    let needsStandardObserver: Bool

    var body: some View {
        if let xy = target.calibrationChromaticity {
            LabeledContent("Calibration target (x, y)", value: i1ProfilerXYLabel(xy, digits: 7))
            if let readout = target.namedTargetReadout {
                LabeledContent("i1Profiler target readout (x, y)", value: i1ProfilerXYLabel(readout, digits: 7))
            }
            if needsStandardObserver {
                Hint(text: "Select CIE 1931 2° to use this i1Profiler chromaticity target.")
            } else {
                Hint(text: "The selected calibration engine uses these coordinates as its target. Named CIE presets and numeric daylight temperatures use separate coordinates in i1Profiler 3.8.8.")
            }
        } else {
            Hint(text: "Display white uses the monitor’s measured white chromaticity.")
        }
    }
}

private func i1ProfilerXYLabel(_ xy: SIMD2<Double>?, digits: Int = 6) -> String {
    xy.map { String(format: "%.*f, %.*f", digits, $0.x, digits, $0.y) } ?? "—"
}
