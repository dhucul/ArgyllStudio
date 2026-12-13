import AppKit
import SwiftUI
import ArgyllCore

struct MeasurementView: View {
    @ObservedObject var model: StudioModel
    @State private var showAllReadings = false
    @State private var pendingDeletion: ReadingDeletion?
    private static let overRangeNotice = "Above the i1Pro 3 Plus’s specified maximum of 5,000 cd/m² for a typical LCD."

    private struct ReadingDeletion: Identifiable {
        let id = UUID()
        let readingIDs: Set<UUID>
        let title: String
        let message: String
        let buttonTitle: String
    }

    var body: some View {
        HStack(spacing: 18) {
            PageIntro(eyebrow: "02 / Monitor measurement", title: "Measure your monitor.", detail: "Read screen luminance and chromaticity.")
            Spacer(minLength: 0)
            actionButton
        }
        if model.directStage == nil, let result = model.pairedResult {
            PairedResults(result: result, model: model)
        }
        Panel(title: "Measurement method", icon: "display") {
            Picker("Measurement method", selection: $model.measurementMode) {
                ForEach(DisplayMeasurementMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented).disabled(model.running)
            Text(model.measurementMode.detail).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineSpacing(3)
            HStack {
                Toggle("Show i1Profiler comparison", isOn: $model.showI1ProfilerComparison)
                    .toggleStyle(.checkbox)
                Spacer()
                if model.loadingComparison { ProgressView().controlSize(.small) }
                Button("Open paired comparison…") { model.choosePairedComparison() }
                    .buttonStyle(SmallButton()).disabled(model.running || model.detecting || model.hasPendingComparison)
            }
        }
        Panel(title: resultTitle, subtitle: model.whitePointReading?.date.formatted(date: .omitted, time: .standard) ?? "Awaiting a measurement", icon: "scope") {
            HStack(alignment: .top, spacing: 30) {
                Metric(label: luminanceLabel, value: model.whitePointReading.map { displayLuminance($0, digits: model.measurementMode == .direct ? 2 : 1) } ?? "—", unit: model.whitePointReading?.luminanceUnit ?? ((model.measurementMode == .direct && model.spectroKitSpot || model.settings.observer == "1931_2") ? "cd/m²" : "Y · selected CMF"))
                Rectangle().fill(Palette.line).frame(width: 1, height: 72)
                Metric(label: "Colour temperature", value: model.whitePointReading?.cct.map { String(format: "%.0f", $0) } ?? "—", unit: "K · CCT")
                Rectangle().fill(Palette.line).frame(width: 1, height: 72)
                VStack(alignment: .leading, spacing: 12) {
                    Eyebrow(text: "Chromaticity")
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 3) { Text("x").foregroundStyle(Palette.secondary); Text(chromaticity(model.whitePointReading, \.x)) }
                        VStack(alignment: .leading, spacing: 3) { Text("y").foregroundStyle(Palette.secondary); Text(chromaticity(model.whitePointReading, \.y)) }
                    }.font(.system(size: 17, weight: .light, design: .monospaced))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 12)
            if model.measurementMode == .direct, model.whitePointReading == nil {
                Text(model.directPatchSettings.label)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.secondary)
            }
            if model.whitePointReading?.isAboveMeterLuminanceRange == true {
                Hint(text: Self.overRangeNotice)
            } else if let notice = model.whiteReadoutNotice {
                Hint(text: notice)
            }
            if let patch = model.whitePointReading?.recordedPatch {
                Text("Measured patch · " + patch.label + " settling")
                    .font(.caption).foregroundStyle(Palette.secondary)
            }
            if let comparison = model.whiteRepeatNotice { Hint(text: comparison) }
            if model.whitePointReading != nil || (model.measurementMode != .direct && model.whiteReadoutNotice == nil) {
                Text(model.whitePointReading?.method ?? model.measurementMode.rawValue).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.secondary)
            }
            Text(model.whitePointReading?.observerDescription ?? (model.measurementMode == .direct && model.spectroKitSpot ? NativeObserver.standard.identity.name : model.settings.observerLabel))
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                .help(model.whitePointReading?.observerSHA256.map { "Observer data SHA-256: " + $0 } ?? "Compare measurements made with the same observer and display preset.")
            if let reading = model.whitePointReading {
                if let uv = reading.uvPrime {
                    Text("u′ \(uv.x, specifier: "%.6f") · v′ \(uv.y, specifier: "%.6f")")
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                if let uv = reading.uv1960 {
                    Text("1960 u \(uv.x, specifier: "%.6f") · v \(uv.y, specifier: "%.6f")")
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                if let temperature = reading.mcCamyCCT, reading.cct != nil {
                    Text("McCamy estimate \(temperature, specifier: "%.2f") K").font(.system(size: 11))
                }
                if let delta = reading.d65DeltaUVPrime {
                    Text("D65 Δu′v′ \(delta, specifier: "%.6f")").font(.system(size: 11))
                }
                Text([reading.instrumentName, reading.correctionDescription].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).textSelection(.enabled)
            }
            if model.measurementMode == .direct, let pair = model.latestSlitComparison {
                LabeledContent("Uncorrected slit baseline") {
                    let reading = pair.baseline
                    if pair.corrected.slitCorrectionApplied == false {
                        Text("Outside meter range · baseline retained")
                    } else if pair.corrected.chromaticityX != nil,
                       let x = reading.chromaticityX, let y = reading.chromaticityY {
                        let unit = reading.observer?.isStandard == false ? "Y · selected CMF" : "cd/m²"
                        Text("Y \(reading.y, specifier: "%.4f") \(unit) · x \(x, specifier: "%.5f") · y \(y, specifier: "%.5f")")
                    } else {
                        let unit = reading.observer?.isStandard == false ? "Y · selected CMF" : "cd/m²"
                        Text("Y \(reading.y, specifier: "%.4f") \(unit) · chromaticity unavailable")
                    }
                }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if let url = model.slitComparisonResults {
                    Button("Show comparison data") { model.reveal(url) }.buttonStyle(SmallButton())
                }
            }
        }
        if model.showI1ProfilerComparison {
            I1ProfilerMeasurementView(reading: model.whitePointReading)
            I1ProfilerDisplayReferenceView(model: model)
        }
        if model.measurementMode == .direct {
            directControls
            if model.spectroKitSpot, model.spectroKitUsesXDR {
                PairedComparisonControls(model: model)
            }
            GreyscaleResults(model: model)
        } else {
            HStack(alignment: .top, spacing: 20) {
                Panel(title: "Monitor & instrument", icon: "cable.connector") {
                    MeasurementControls(model: model)
                }
                VStack(spacing: 20) {
                    Panel(title: "Follow the Argyll prompts", icon: "list.number") {
                        instruction("01", "Calibrate on the matching white reference", "If requested, place the i1Pro3 Plus on the reflective white reference whose serial number matches Argyll's prompt. Press any key in the console, or click Continue (Space).")
                        instruction("02", "Move the instrument to the monitor", model.isSpotMeasurement ? "Use the display holder and position the aperture over the white patch." : "When prompted, use the display holder and position the aperture over Argyll's test window. dispcal changes the patches automatically.")
                        instruction("03", model.isSpotMeasurement ? "Take a spot reading" : "Read the completed monitor report", model.isSpotMeasurement ? "Press a key in the console, click Take reading, or use the instrument button. Stop the session when finished." : "Wait for the report to finish. White brightness, chromaticity, and CCT appear above. Black level, gamma, and the rest of Argyll's report remain in the console. Click Measure display again to repeat.")
                    }
                    Panel(title: "Command to run", subtitle: model.measurementMode.tool.rawValue, icon: "terminal") {
                        CommandPreviewView(commands: model.measurementCommand.map { [$0] } ?? [], error: model.measurementPreviewError)
                        Text("Shared instrument and test-window controls are applied exactly as shown. Native -R bypasses calibration; current -r uses it.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
                    }
                }
            }
            HStack {
                actionButton
                if model.whiteSession { Button("Stop measurement") { model.stop() }.buttonStyle(SmallButton()) }
                Spacer()
                Button { model.showConsole = true } label: { Label("Show output", systemImage: "terminal") }.buttonStyle(SmallButton())
            }
        }
        if !model.readings.isEmpty {
            Panel(title: "Reading history", subtitle: "Last 100 readings across settings") {
                HStack {
                    Text("TIME").frame(maxWidth: .infinity, alignment: .leading)
                    Text("METHOD").frame(width: 170, alignment: .leading)
                    Text("Y").frame(width: 80, alignment: .trailing)
                    Text("x").frame(width: 80, alignment: .trailing)
                    Text("y").frame(width: 80, alignment: .trailing)
                    Text("CCT · K").frame(width: 80, alignment: .trailing)
                    Color.clear.frame(width: 40, height: 1)
                }.font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(Palette.secondary)
                ForEach(model.readings.suffix(showAllReadings ? model.readings.count : 8).reversed()) { reading in
                    HStack {
                        Text(reading.date.formatted(date: .omitted, time: .standard)).frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(historyLabel(reading))
                            if let patch = reading.recordedPatch {
                                Text(patch.label).foregroundStyle(Palette.secondary)
                            }
                            Text(reading.observerDescription).foregroundStyle(Palette.secondary)
                        }.frame(width: 170, alignment: .leading).lineLimit(1)
                            .help([
                                reading.method ?? "Spot measurement", reading.recordedPatch?.label, reading.instrumentName, reading.correctionDescription,
                                reading.observerDescription, reading.observerSHA256.map { "Observer SHA-256 " + $0 }
                            ].compactMap { $0 }.joined(separator: "\n"))
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(displayLuminance(reading, digits: 2)).help(reading.luminanceUnit)
                            if reading.isBelowMeterLuminanceRange == true {
                                Text("Below range").foregroundStyle(Palette.accent)
                                    .help("Luminance is a raw estimate. Colour is unavailable.")
                            } else if reading.isAboveMeterLuminanceRange == true {
                                Text("Over range").foregroundStyle(Palette.accent).help(Self.overRangeNotice)
                            }
                        }.frame(width: 80, alignment: .trailing)
                        Text(chromaticity(reading, \.x)).frame(width: 80, alignment: .trailing)
                        Text(chromaticity(reading, \.y)).frame(width: 80, alignment: .trailing)
                        Text(reading.cct.map { String(format: "%.0f", $0) } ?? "—").frame(width: 80, alignment: .trailing)
                        Button(role: .destructive) {
                            let timestamp = reading.date.formatted(date: .abbreviated, time: .standard)
                            let luminance = displayLuminance(reading, digits: 2) + " " + reading.luminanceUnit
                            let method = reading.method ?? "Spot measurement"
                            pendingDeletion = ReadingDeletion(
                                readingIDs: [reading.id], title: "Delete this white point reading?",
                                message: "\(timestamp)\n\(luminance)\n\(method)\n\nRemove this reading from history and future CSV exports.",
                                buttonTitle: "Delete reading")
                        } label: {
                            Label("Delete reading", systemImage: "trash").labelStyle(.iconOnly)
                        }.buttonStyle(SmallButton()).frame(width: 40).help("Delete from reading history")
                    }.font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                HStack {
                    if model.readings.count > 8 {
                        Button(showAllReadings ? "Show fewer" : "Show all \(model.readings.count) readings") {
                            showAllReadings.toggle()
                        }.buttonStyle(SmallButton())
                    }
                    Spacer()
                    Button("Delete all…", role: .destructive) {
                        let ids = Set(model.readings.map(\.id))
                        let count = ids.count
                        let countLabel = count == 1 ? "1 reading" : "\(count) readings"
                        pendingDeletion = ReadingDeletion(
                            readingIDs: ids, title: "Delete all white point readings?",
                            message: "Remove \(countLabel) from history and future CSV exports.",
                            buttonTitle: "Delete all")
                    }.buttonStyle(SmallButton())
                    if model.greyscaleReadings.isEmpty || model.measurementMode != .direct {
                        GreyscaleExportButton(model: model)
                    }
                    Button("Export readings as CSV…") { model.exportReadings() }.buttonStyle(SmallButton())
                }
            }
            .alert(item: $pendingDeletion) { deletion in
                Alert(title: Text(deletion.title), message: Text(deletion.message),
                      primaryButton: .destructive(Text(deletion.buttonTitle)) {
                          model.deleteWhiteReadings(deletion.readingIDs)
                      },
                      secondaryButton: .cancel())
            }
        }
    }

    private var actionButton: some View {
        Group {
            if model.ambientSession {
                Button("Go to ambient light") { model.page = .ambient }.buttonStyle(SmallButton())
            } else if model.reflectiveSession {
                Button("Go to swatches") { model.page = .swatches }.buttonStyle(SmallButton())
            } else if model.nativeWorkflowActive {
                Button("Go to calibration") { model.page = .calibration }.buttonStyle(SmallButton())
            } else if model.measurementMode == .direct {
                switch model.directStage {
                case nil:
                    Button(model.spectroKitSpot ? "Start spot session" : "Start direct session") { model.startWhiteMeasurement() }
                        .buttonStyle(PrimaryButton()).disabled(!model.canStartMeasurement)
                case .tile:
                    Button("Calibrate on tile") { model.calibrateDirectMeter() }.buttonStyle(PrimaryButton())
                case .ready:
                    Button(model.directPatchPlan == .greyscale ? "Measure greyscale" : "Take reading") { model.takeDirectReading() }.buttonStyle(PrimaryButton())
                case .reviewing:
                    Button("Show patch") { model.showDirectSpotPatch() }.buttonStyle(PrimaryButton())
                case .opening, .calibrating, .reading, .stopping:
                    ProgressView().controlSize(.small)
                }
            } else if model.whiteSession {
                Button(model.takingSpotReadings ? "Take reading / Continue" : "Continue (Space)") { model.send(" ") }.buttonStyle(PrimaryButton()).disabled(!model.acceptsTerminalInput)
            } else {
                Button { model.startWhiteMeasurement() } label: { Label(model.isSpotMeasurement ? "Start spot session" : "Measure display", systemImage: "play.fill") }.buttonStyle(PrimaryButton()).disabled(!model.canStartMeasurement)
            }
        }
    }

    private var directControls: some View {
        Panel(title: "Direct USB measurement", icon: "cable.connector") {
            Picker("Meter", selection: $model.directInstrument) {
                ForEach(DirectInstrument.allCases, id: \.self) { meter in Text(meter.rawValue).tag(meter) }
            }.disabled(model.directStage != nil)
            if model.directInstrument == .displayPlusHL {
                Toggle("Use SpectroKit for spots and comparisons (experimental)", isOn: $model.useSpectroKit)
                    .toggleStyle(.checkbox).disabled(model.running)
            }
            if model.spectroKitSpot {
                Hint(text: "CIE 1931 2° · Single patches with the current display curves. The selected CCMX stays off.")
                if let meter = model.spectroKitMeter {
                    LabeledContent("SpectroKit EDR", value: meter.edr).textSelection(.enabled)
                } else if model.spectroKitUsesXDR {
                    LabeledContent("SpectroKit EDR", value: "Studio Display XDR · typeA.edr")
                } else {
                    Hint(text: "SpectroKit’s default correction may not match this display.")
                }
            } else {
                CIEObserverPicker(model: model, native: true).disabled(model.running)
            }
            Picker("Display", selection: $model.directDisplayID) {
                Text("Main display").tag(UInt32(0))
                ForEach(NSScreen.screens, id: \.self) { screen in
                    Text(screen.localizedName).tag(NativeDisplayPatch.id(of: screen))
                }
            }.disabled(model.directStage != nil)
            DirectPatchControls(model: model)
                .disabled(!model.canAdjustDirectSpotPatch)
            if !model.spectroKitSpot {
                Toggle("Automatic greyscale sequence", isOn: $model.automaticGreyscale)
                    .toggleStyle(.checkbox)
                    .disabled(!model.canAdjustDirectSpotPatch)
                if model.automaticGreyscale {
                    GreyscaleInstructions()
                    if model.directSpotPatchVisible, let progress = model.patchProgress {
                        Text(model.currentTitle)
                        ProgressView(value: progress)
                    }
                }
                Toggle("Bypass display calibration curves", isOn: $model.bypassDirectCalibration)
                    .toggleStyle(.checkbox)
                    .disabled(!model.canAdjustDirectSpotPatch)
                if model.bypassDirectCalibration {
                    Hint(text: "The meter checks three gray patches before each reading or sequence. Your display preset stays active. Studio Display XDR uses temporary ColorSync profiles, then restores your calibration.")
                }
            }
            if model.directInstrument == .spectrometer {
                I1ProfilerExposurePicker(exposure: $model.nativeDisplayExposure)
                    .disabled(!model.canAdjustDirectSpotPatch)
                Text("X-Rite specifies a range of 0.2–5,000 cd/m² on a typical LCD.")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                if model.slitFunctionProfileName != nil {
                    Text("White point and Calibration both use the experimental correction at 3.33 nm spacing. The uncorrected baseline is saved for comparison.")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary)
                    if !model.automaticGreyscale {
                        Picker("Patch colour", selection: $model.slitComparisonPatch) {
                            ForEach(SlitComparisonPatch.allCases, id: \.self) { patch in
                                Text(patch.rawValue).tag(patch)
                            }
                        }.disabled(!model.canAdjustDirectSpotPatch)
                    }
                } else {
                    SpectrumGridPicker(selection: $model.directSpectralGrid)
                        .disabled(!model.canAdjustDirectSpotPatch)
                }
                SlitFunctionControls(model: model, mode: .emissive)
            }
            if model.directInstrument.isColorimeter && !model.spectroKitSpot { MeasurementCorrectionStatus(model: model, showPatchWarning: true) }
            if model.directPatchPlan != .greyscale {
                HStack {
                    Slider(value: $model.directPatchLevel, in: 0...100, step: 1) {
                        Text(model.directInstrument == .spectrometer && model.slitFunctionProfileName != nil ? "Patch level" : "Neutral patch")
                    }
                    Text("\(model.directPatchLevel, specifier: "%.0f")%").monospacedDigit().frame(width: 42, alignment: .trailing)
                }.disabled(!model.canAdjustDirectSpotPatch)
            }
            if !model.nativeWorkflowActive, !model.reflectiveSession, !model.ambientSession, model.directStage == .tile {
                Text(model.error == nil
                     ? "Seat the spectrometer on its matching white calibration tile and click Calibrate on tile."
                     : model.currentTitle)
            } else if model.directStage == .reviewing, model.whitePointReading == nil {
                Hint(text: "Choose Show patch to measure with these settings. Previous readings stay in Reading history.")
            } else if !model.nativeWorkflowActive, !model.reflectiveSession, !model.ambientSession, model.directStage == .ready {
                Text("Align the meter’s measuring aperture with the center crossbar. The crossbar clears before each reading.")
            }
            HStack {
                actionButton
                if model.directStage != nil && !model.nativeWorkflowActive && !model.reflectiveSession && !model.ambientSession {
                    Button(model.directStage == .ready || model.directStage == .tile || model.directStage == .reviewing ? "Finish session" : "Stop session") {
                        model.finishDirectMeasurement()
                    }.buttonStyle(SmallButton())
                        .disabled(model.directStage == .stopping)
                }
            }
        }
    }

    private var resultTitle: String {
        guard model.presentingPatchResult else { return "White point & brightness" }
        if let reading = model.whitePointReading {
            return reading.greyscalePercent == nil ? "Single patch result" : "Greyscale result"
        }
        return model.directPatchPlan == .greyscale ? "Automatic greyscale" : "Single patch"
    }

    private func historyLabel(_ reading: WhiteReading) -> String {
        if let level = reading.greyscalePercent { return "Greyscale \(level)%" }
        let method = reading.method ?? "Spot measurement"
        let prefix = DisplayMeasurementMode.direct.rawValue + " · "
        return method.hasPrefix(prefix) ? String(method.dropFirst(prefix.count)) : method
    }

    private var luminanceLabel: String {
        guard model.presentingPatchResult else { return "White brightness (Y)" }
        if let level = model.whitePointReading?.greyscalePercent {
            if level == 100 { return "White 100% (Y)" }
            return "Greyscale \(level)% (Y)"
        }
        return "Patch luminance (Y)"
    }

    private func displayLuminance(_ reading: WhiteReading, digits: Int) -> String {
        let precision = reading.method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true && abs(reading.luminance) < 10 ? 4 : digits
        return String(format: "%.*f", precision, reading.luminance)
    }

    private func chromaticity(_ reading: WhiteReading?, _ key: KeyPath<WhiteReading, Double>) -> String {
        guard let reading, reading.chromaticityReliable != false else { return "—" }
        return String(format: "%.5f", reading[keyPath: key])
    }

    private func instruction(_ number: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Palette.accent).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(text).font(.system(size: 11)).foregroundStyle(Palette.secondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ProfilesView: View {
    @ObservedObject var model: StudioModel
    var body: some View {
        PageIntro(eyebrow: "04 / Profile library", title: "The result of a good session.", detail: "Install an ICC profile for your monitor, reload its curves, or verify the curves currently loaded.")
        Panel(title: "Target display", icon: "display") {
            HStack {
                if model.useNativeCalibration {
                    Picker("Target display", selection: $model.directDisplayID) {
                        Text("Main display").tag(UInt32(0))
                        ForEach(NSScreen.screens, id: \.self) { screen in
                            Text(screen.localizedName).tag(NativeDisplayPatch.id(of: screen))
                        }
                    }.disabled(model.running)
                } else {
                    Text(model.displayName).font(.system(size: 13))
                }
                Spacer()
                Button("Reload installed calibration") { model.restoreInstalled() }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
            }
            Hint(text: model.useNativeCalibration
                 ? "Native profiles retain the measured display identity. ColorSync assigns the profile for the current macOS user."
                 : "Install assigns the profile to display \(model.settings.display) for the current macOS user. Verify checks loaded video calibration curves.")
            if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(Palette.green)
            }
        }
        Panel(title: "ICC profiles", subtitle: "\(model.profiles.count) available", icon: "square.stack.3d.up") {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.selectedProfileURL.map { "Selected: " + $0.lastPathComponent } ?? "Select an ICC profile below.")
                        .font(.system(size: 12))
                    if let display = model.selectedProfileMeasuredDisplay {
                        Text("Installs on measured display: " + display).font(.system(size: 12)).foregroundStyle(Palette.secondary)
                    }
                }
                Spacer()
                Button("Install ICC") {
                    if let url = model.selectedProfileURL { model.runProfile(url, action: "install") }
                }.buttonStyle(PrimaryButton())
                    .disabled(model.running || model.detecting || !model.profiles.contains { $0.url == model.selectedProfileURL })
            }
            if model.refreshingProfiles {
                ProgressView("Scanning for ICC profiles…").controlSize(.small)
            } else if model.profiles.isEmpty {
                VStack(spacing: 13) {
                    Image(systemName: "rectangle.stack.badge.plus").font(.system(size: 36, weight: .ultraLight)).foregroundStyle(Palette.accent)
                    Text("Your first profile starts here.").font(.system(size: 17, weight: .medium))
                    Text("Run a calibration or open an existing ICC monitor profile.").font(.system(size: 12)).foregroundStyle(Palette.secondary)
                }.padding(45).frame(maxWidth: .infinity)
            }
            ForEach(model.profiles) { profile in
                HStack(spacing: 14) {
                    Button { model.selectedProfileURL = profile.url } label: {
                        HStack(spacing: 14) {
                            Image(systemName: profile.url == model.selectedProfileURL ? "checkmark.circle.fill" : "doc.richtext")
                                .font(.system(size: 22)).foregroundStyle(Palette.accent).frame(width: 30)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(profile.url.lastPathComponent).font(.system(size: 13, weight: .medium))
                                Text("\(profile.date.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: Int64(profile.size), countStyle: .file))")
                                    .font(.system(size: 10)).foregroundStyle(Palette.secondary)
                                Text(profile.url.deletingLastPathComponent().lastPathComponent)
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(model.running || model.detecting)
                    Menu("Actions") {
                        Button("Load calibration curves") { model.runProfile(profile.url, action: "load") }
                        Button(model.useNativeCalibration ? "Verify active profile" : "Verify loaded curves") { model.runProfile(profile.url, action: "verify") }
                        Button("Reveal in Finder") { model.reveal(profile.url) }
                    }.fixedSize().disabled(model.running || model.detecting)
                }.padding(.vertical, 9)
                Divider()
            }
            HStack {
                Button("Open existing ICC profile…") { model.importProfile() }.buttonStyle(SmallButton())
                Spacer()
                Button("Refresh library") { model.refreshProfiles() }.buttonStyle(SmallButton())
            }
        }
    }
}

struct DirectPatchControls: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        let automatic = model.automaticPatchProtocol
        Picker("Patch area", selection: $model.directPatchArea) {
            Text("Automatic · " + automatic.area.label).tag(DirectPatchProtocol.Area?.none)
            ForEach(DirectPatchProtocol.Area.allCases, id: \.self) { area in
                Text(area.label).tag(Optional(area))
            }
        }
        Picker("Settling time", selection: $model.directPatchDelay) {
            Text("Automatic · " + automatic.delay.label).tag(DirectPatchProtocol.Delay?.none)
            ForEach(DirectPatchProtocol.Delay.allCases, id: \.self) { delay in
                Text(delay.label).tag(Optional(delay))
            }
        }
        Hint(text: "These settings apply to new Direct USB readings, calibration charts and CCMX captures. The crosshair disappears before each measurement. Settling time applies to every patch.")
    }
}
