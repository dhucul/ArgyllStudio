import AppKit
import ArgyllCore
import SwiftUI

struct NativeCalibrationView: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        HStack {
            PageIntro(eyebrow: "Monitor calibration", title: "Calibrate and profile your display.",
                      detail: "Measure SDR patches with a native meter. Save a verified gamma table and a measured ICC display profile.")
            Spacer()
            action
        }
        Panel(title: "Display and meter", icon: "display") {
            if let display = model.installedProfileCheckDisplayName, let grid = model.installedProfileCheckSpectralGrid {
                LabeledContent("Display", value: display)
                LabeledContent("Reference meter", value: DirectInstrument.spectrometer.rawValue)
                LabeledContent("Display curves", value: "Installed profile")
                LabeledContent("Spectrum grid", value: grid.menuLabel)
                if let patch = model.installedProfileCheckPatch {
                    LabeledContent("Recorded patch", value: patch.label)
                }
                if let observer = model.installedProfileCheckObserver {
                    LabeledContent("Observer / CMF", value: observer)
                }
                if let identifier = model.installedProfileCheckSlitFunctionID {
                    LabeledContent("Slit correction", value: "Recorded profile").help(identifier)
                }
            } else {
                Picker("Display", selection: $model.directDisplayID) {
                    Text("Main display").tag(UInt32(0))
                    ForEach(NSScreen.screens, id: \.self) { screen in
                        Text(screen.localizedName).tag(NativeDisplayPatch.id(of: screen))
                    }
                }
                Picker("Meter", selection: $model.directInstrument) {
                    ForEach(DirectInstrument.allCases, id: \.self) { meter in
                        Text(meter.rawValue).tag(meter)
                    }
                }
                if model.directInstrument == .spectrometer {
                    I1ProfilerExposurePicker(exposure: $model.nativeDisplayExposure)
                    if model.slitFunctionProfileName == nil {
                        SpectrumGridPicker(selection: $model.directSpectralGrid)
                    } else {
                        LabeledContent("Spectrum grid", value: NativeSpectralGrid.fine.menuLabel)
                    }
                    SlitFunctionControls(model: model, mode: .emissive)
                } else {
                    MeasurementCorrectionStatus(model: model, showPatchWarning: true)
                }
                CIEObserverPicker(model: model, native: true)
                DirectPatchControls(model: model)
                if let warning = model.profileTimingWarning {
                    Hint(icon: "exclamationmark.triangle", text: warning)
                }
            }
            Text("Keep the display preset, brightness, and ambient-light settings fixed throughout the run.")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary)
        }.disabled(model.running)
        Panel(title: "Workflow and targets", icon: "slider.horizontal.3") {
            Picker("Workflow", selection: $model.nativeWorkflowKind) {
                ForEach(NativeMonitorWorkflowKind.allCases) { option in Text(option.rawValue).tag(option) }
            }
            if model.nativeWorkflowKind == .greyscale {
                GreyscaleInstructions()
                Text("Measures the current display response. Keeps the existing calibration and ICC profile.")
                    .font(.caption).foregroundStyle(Palette.secondary)
            } else {
                TextField("Session or profile name", text: $model.settings.name)
                    .textFieldStyle(.roundedBorder)
            }
            if model.nativeWorkflowKind == .profile && !model.checkingInstalledProfile {
                Toggle("Bypass display calibration curves", isOn: $model.bypassProfileCalibration)
                    .toggleStyle(.checkbox)
                Hint(text: model.bypassProfileCalibration
                     ? "The meter checks three gray patches before profiling. The app saves the ICC with linear curves and restores your calibration. Installing the ICC loads linear curves."
                     : "Measures the current display response and includes the current curves when available.")
            }
            if model.nativeWorkflowKind.includesCalibration {
                I1ProfilerTargetSourcePicker(useI1Profiler: $model.useI1ProfilerWhiteTarget)
                HStack(alignment: .top, spacing: 18) {
                    FormField(label: "White point", hint: "Set the chromaticity of white.") {
                        if model.useI1ProfilerWhiteTarget {
                            I1ProfilerTargetPicker(target: $model.i1ProfilerWhiteTarget)
                        } else {
                            Picker("White point", selection: $model.nativeWhitePoint) {
                                ForEach(MonitorWhitePoint.allCases) { option in Text(option.rawValue).tag(option) }
                            }
                        }
                    }
                    FormField(label: "Target Y", hint: model.settings.observer == "1931_2" ? "cd/m² · blank uses the maximum" : "Selected CMF · blank uses the maximum") {
                        TextField("Maximum", text: $model.settings.luminance).textFieldStyle(.roundedBorder)
                    }
                    FormField(label: "Tone response", hint: "Shape of the grayscale response.") {
                        Picker("Tone response", selection: $model.nativeTone) {
                            ForEach(MonitorToneCurve.allCases) { option in Text(option.rawValue).tag(option) }
                        }.labelsHidden()
                    }
                }
                if model.useI1ProfilerWhiteTarget {
                    I1ProfilerTargetDetails(target: model.i1ProfilerWhiteTarget,
                                            needsStandardObserver: model.i1ProfilerWhiteTargetNeedsStandardObserver)
                }
            }
        }.disabled(model.running)
        if model.nativeWorkflowActive {
            Panel(title: "Measurement", icon: "scope") {
                Text(model.currentTitle)
                if model.directStage == .tile, model.error == nil {
                    Hint(text: model.checkingInstalledProfile
                         ? "Seat the i1Pro3 Plus on its matching white calibration tile to prepare for ICC verification."
                         : "Place the i1Pro3 Plus on its matching white calibration tile.")
                }
                if model.directStage == .ready {
                    Hint(text: "Align the meter’s aperture with the center crossbar. Keep it in place while the patches change. Press Esc to stop.")
                }
                if let progress = model.patchProgress { ProgressView(value: progress) }
                HStack {
                    action
                    Button("Stop session") { model.stop() }.buttonStyle(SmallButton())
                        .disabled(model.directStage == .stopping)
                }
            }
        }
        if model.nativeWorkflowKind == .greyscale && !model.checkingInstalledProfile {
            GreyscaleResults(model: model)
        } else if let report = model.nativeMonitorReport, let folder = model.nativeMonitorFolder {
            results(report, folder: folder)
        }
        if !model.checkingInstalledProfile {
            I1ProfilerDisplayReferenceView(model: model, forChart: model.nativeWorkflowKind != .greyscale)
        }
        if let report = model.nativeInstalledProfileReport {
            installedResults(report)
        }
    }

    private var action: some View {
        Group {
            if model.nativeWorkflowActive {
                switch model.directStage {
                case .tile:
                    Button("Calibrate meter on tile") { model.calibrateDirectMeter() }.buttonStyle(PrimaryButton())
                case .ready:
                    Button(model.checkingInstalledProfile ? "Start ICC verification" : (model.calibrationGreyscaleActive ? "Measure greyscale" : "Measure chart")) {
                        model.measureNativeChart()
                    }.buttonStyle(PrimaryButton())
                default:
                    ProgressView().controlSize(.small)
                }
            } else {
                Button(model.nativeWorkflowKind == .greyscale ? "Start greyscale session" : "Start native session") { model.startNativeCalibration() }
                    .buttonStyle(PrimaryButton()).disabled(!model.canStartNativeCalibration)
            }
        }
    }

    @ViewBuilder
    private func shadowResults(_ report: MonitorShadowCalibration.Report) -> some View {
        switch report.outcome {
        case .applied:
            if let before = report.baselineError, let after = report.candidateError {
                LabeledContent("6% gray error (Δu′v′)", value: String(format: "%.5f → %.5f", before, after))
            }
            if let white = report.whiteShift {
                LabeledContent("White shift after shadow correction (Δu′v′)", value: String(format: "%.5f", white))
            }
            Hint(text: "Verified the correction against 4%, 8%, 12%, and 18% gray.")
        case .alreadyNeutral:
            Hint(text: "6% gray was already within the neutrality tolerance.")
        case .belowMeterRange:
            Hint(text: "6% gray or its target luminance was outside the meter’s usable range. The base calibration was kept.")
        case .unreliableResponse:
            Hint(text: "The measured 6% channel response could not produce a stable correction. The base calibration was kept.")
        case .shadowCheckFailed:
            Hint(text: "The 6% correction missed the measured color or luminance check. The base calibration was kept.")
        case .neighborCheckFailed:
            if let level = report.failedNeighbor {
                Hint(text: String(format: "The correction shifted %.0f%% gray beyond tolerance. The base calibration was kept.", 100 * level))
            }
        case .whiteCheckFailed:
            Hint(text: "The white stability check failed. The base calibration was kept.")
        }
    }

    private func installedResults(_ report: NativeInstalledProfileReport) -> some View {
        Panel(title: "Installed ICC verification", subtitle: report.displayName, icon: "display") {
            if let result = report.verification {
                if result.passed {
                    if let before = report.trial.baselineError, let after = result.shadowError {
                        LabeledContent("Active 6% gray error (Δu′v′)", value: String(format: "%.5f → %.5f", before, after))
                    }
                    if let d65 = result.d65Error {
                        LabeledContent("Active white error from D65 (Δu′v′)", value: String(format: "%.5f", d65))
                    }
                    LabeledContent("Measured white", value: String(format: "%.2f %@", result.white.y,
                                    report.measuredSession?.measurementYUnit ?? "cd/m²"))
                    Hint(text: report.keptCorrection ? "The verified shadow correction is active and saved with the session."
                              : "The ICC passed the optical checks and is active.")
                } else {
                    Hint(text: "The final measurements missed the 6% or D65 check. The previous profile and curves were restored.")
                }
            } else {
                shadowResults(report.trial)
            }
            if let folder = model.nativeInstalledProfileFolder {
                Button("Reveal verification session") { model.reveal(folder) }.buttonStyle(SmallButton())
            }
        }
    }

    private func results(_ report: NativeMonitorReport, folder: URL) -> some View {
        Panel(title: "Measured results", subtitle: report.displayName, icon: "checkmark.circle") {
            if let patch = report.recordedPatchProtocol {
                LabeledContent("Measurement patch", value: patch.label)
            }
            if let bypass = report.calibrationCurvesBypassed {
                LabeledContent("Display curves during profiling", value: bypass ? "Bypassed · linear ICC curves" : "Current calibration")
            }
            if let observer = report.observer {
                LabeledContent("Observer / CMF", value: observer.name).help(observer.sha256)
            }
            if let grid = report.spectralGrid {
                LabeledContent("Spectrum grid", value: grid.menuLabel)
            }
            if let exposure = report.displayExposure {
                LabeledContent("Exposure", value: exposure.title)
            }
            if let identifier = report.verificationSlitFunctionID {
                LabeledContent("Slit correction", value: report.correction == nil ? "Applied" : "CCMX reference")
                    .help(identifier)
            }
            if let correction = report.correction {
                LabeledContent("CCMX applied", value: correction)
                if let grid = report.correctionReferenceSpectralGrid {
                    LabeledContent("CCMX reference spectrum grid", value: grid.menuLabel)
                }
            }
            if let unavailable = report.calibrationUnavailable {
                Hint(text: unavailable)
            }
            if let met = report.targetsMet {
                Text(met ? "Calibration passed the measured target checks." : "Calibration missed one or more measured targets.")
                    .font(.system(size: 12))
            }
            if let target = report.requested?.i1ProfilerWhitePoint {
                LabeledContent("White target source", value: "i1Profiler · \(target.title)")
            }
            LabeledContent("Measured white", value: String(format: "%.2f %@", report.white.y, report.measurementYUnit))
            if let profile = model.lastProfile, profile.deletingLastPathComponent() == folder {
                if report.black.y > 0 {
                    LabeledContent("Measured black", value: String(format: "%.4f %@", report.black.y, report.measurementYUnit))
                } else {
                    Hint(text: "The black patch was below the meter’s usable range. The ICC uses a zero black point.")
                }
            }
            if let feasible = report.targetY, let requested = report.requested?.luminance, feasible < requested - 0.05 {
                Hint(text: String(format: "At this white point the fitted display response is limited to %.2f %@.", feasible, report.measurementYUnit))
            }
            if let error = report.whiteError {
                LabeledContent("White chromaticity error (Δu′v′)", value: String(format: "%.5f", error))
            }
            if let shadow = report.shadow {
                shadowResults(shadow)
            }
            if let error = report.maximumToneError {
                LabeledContent("Maximum holdout tone error", value: String(format: "%.2f%% of white", 100 * error))
            }
            if let error = report.meanProfileChromaticityError {
                LabeledContent(report.evaluatedICC == true ? "Mean ICC holdout error (Δu′v′)" : "Mean response-model holdout error (Δu′v′)",
                               value: String(format: "%.5f", error))
            }
            LabeledContent(report.evaluatedICC == true ? "Maximum ICC holdout luminance error" : "Maximum response-model holdout luminance error",
                           value: String(format: "%.3f %@", report.maximumProfileYError,
                                         report.evaluatedICC == true ? "cd/m²" : report.measurementYUnit))
            HStack {
                Button("Reveal session") { model.reveal(folder) }.buttonStyle(SmallButton())
                if let profile = model.lastProfile, profile.deletingLastPathComponent() == folder {
                    Button("Open in Profiles") { model.showProfileInLibrary(profile) }
                        .buttonStyle(PrimaryButton())
                } else if report.calibrated {
                    Button("Apply saved curves") { model.applyNativeGamma(report: report, directory: folder, restore: false) }
                        .buttonStyle(PrimaryButton())
                    Button("Restore original curves") { model.applyNativeGamma(report: report, directory: folder, restore: true) }
                        .buttonStyle(SmallButton())
                }
            }.disabled(model.running || model.detecting)
        }
    }
}
