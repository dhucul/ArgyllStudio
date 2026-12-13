import SwiftUI
import ArgyllCore

struct StudioView: View {
    @ObservedObject var model: StudioModel
    let refreshDevices: () -> Void
    @State private var showReference = false
    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Palette.line).frame(width: 1)
            VStack(spacing: 0) {
                header
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 22) {
                            switch model.page {
                            case .calibration: CalibrationView(model: model)
                            case .measure:
                                if model.comparingMeters { PairedCaptureGuide(model: model) }
                                else { MeasurementView(model: model) }
                            case .swatches: ReflectiveSwatchView(model: model)
                            case .ambient: AmbientLightView(model: model)
                            case .corrections: CorrectionsView(model: model)
                            case .profiles: ProfilesView(model: model)
                            case .advanced: ExpertView(model: model)
                            case .settings: SettingsView(model: model)
                            }
                        }
                        .id("workspace-page-top").padding(30).frame(maxWidth: 1200)
                            .frame(maxWidth: .infinity)
                    }
                    .onChange(of: model.comparingMeters) { _, _ in
                        if model.page == .measure { scroll.scrollTo("workspace-page-top", anchor: .top) }
                    }
                    .onChange(of: model.directStage) { previous, current in
                        if model.page == .measure, previous == .reading, current == .reviewing {
                            scroll.scrollTo("workspace-page-top", anchor: .top)
                        }
                    }
                    .onChange(of: model.savedCorrectionURL) { _, url in
                        if url != nil && model.page == .corrections { scroll.scrollTo("workspace-page-top", anchor: .top) }
                    }
                    .onChange(of: model.correctionSession) { wasActive, isActive in
                        if wasActive && !isActive && ["Complete", "Complete with warnings"].contains(model.status) && model.page == .corrections {
                            scroll.scrollTo("workspace-page-top", anchor: .top)
                        }
                    }
                }
                if model.showConsole { ConsoleView(model: model).frame(height: model.correctionSession ? 400 : 245) }
                footer
            }
        }
        .background(Palette.background)
        .alert("Discard the unsaved i1Pro reference?", isPresented: $model.confirmingReferenceDiscard) {
            Button("Keep readings", role: .cancel) { model.page = .measure }
            Button("Discard and stop", role: .destructive) { model.stop(discardUnsavedReference: true) }
        } message: {
            Text("Stopping now will lose the first pass. Keep the readings to retry saving the reference.")
        }
        .sheet(isPresented: $showReference) { OptionsReferenceView() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "circle.lefthalf.filled").font(.system(size: 27)).foregroundStyle(Palette.accent).rotationEffect(.degrees(-35))
                VStack(alignment: .leading, spacing: 2) {
                    Text("ARGYLL").font(.system(size: 15, weight: .bold)).tracking(2.6)
                    Text("S T U D I O").font(.system(size: 9, weight: .medium)).foregroundStyle(Palette.secondary)
                }
            }.padding(.top, 54).padding(.bottom, 38).padding(.leading, 25)
            Eyebrow(text: "Workspace").padding(.leading, 25).padding(.bottom, 14)
            ForEach(Page.allCases.filter { $0 != .settings }) { page in
                navButton(page)
            }
            Spacer(minLength: 30)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 7) {
                    Circle().fill(model.usesNativeToolsOnCurrentPage || !model.available.isEmpty ? Palette.green : Palette.accent)
                        .frame(width: 6, height: 6)
                    Text(model.usesNativeToolsOnCurrentPage ? "Direct USB" : model.legacyToolStatus)
                        .font(.system(size: 11, weight: .medium))
                }
                if model.usesNativeToolsOnCurrentPage && (model.page == .measure || model.page == .calibration) {
                    Text(model.directInstrument.rawValue).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10)).padding(15)
            navButton(.settings).padding(.bottom, 22)
        }.frame(width: 205).background(Palette.sidebar)
    }

    private func navButton(_ page: Page) -> some View {
        Button { model.page = page } label: {
            HStack(spacing: 12) {
                Image(systemName: page.icon).font(.system(size: 15)).frame(width: 18)
                Text(page.rawValue).font(.system(size: 13, weight: model.page == page ? .semibold : .regular))
                Spacer()
                if model.page == page { Circle().fill(Palette.accent).frame(width: 4, height: 4) }
            }.foregroundStyle(model.page == page ? Palette.accent : Palette.secondary)
                .padding(.horizontal, 13).padding(.vertical, 12)
                .background(model.page == page ? Palette.accent.opacity(0.085) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 5)
    }

    private var header: some View {
        HStack {
            HStack(spacing: 8) {
                Text("WORKSPACE").foregroundStyle(Palette.secondary)
                Text("/").foregroundStyle(Palette.secondary.opacity(0.4))
                Text(model.page.rawValue).foregroundStyle(Color.white.opacity(0.8))
            }.font(.system(size: 10, weight: .medium, design: .monospaced)).tracking(1.4)
            Spacer()
            Button { showReference = true } label: { Label("Options guide", systemImage: "questionmark.circle") }.buttonStyle(SmallButton())
            if model.detecting { ProgressView().controlSize(.small) }
            Button(action: refreshDevices) { Label("Refresh devices", systemImage: "arrow.clockwise") }.buttonStyle(SmallButton()).disabled(model.running || model.detecting)
        }.padding(.horizontal, 30).padding(.top, 20).padding(.bottom, 16)
            .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Circle().fill(model.running ? Palette.accent : model.status == "Failed" ? .red : model.status == "Complete with warnings" ? .orange : Palette.green).frame(width: 6, height: 6)
            Text(model.running ? model.currentTitle : model.status == "Idle" ? "Ready when you are" : model.currentTitle).font(.system(size: 11)).foregroundStyle(Palette.secondary)
            if model.running, model.stageCount > 1 { Text("\(model.stageIndex) / \(model.stageCount)").font(.system(size: 10, design: .monospaced)).foregroundStyle(Palette.accent) }
            Spacer()
            if model.directSpotPatchVisible {
                Button("Close patch") { model.closeDirectSpotPatch() }
                    .buttonStyle(SmallButton())
                    .keyboardShortcut(.escape, modifiers: [])
            } else if model.directStage == .reviewing {
                Button("Finish session") { model.finishDirectMeasurement() }.buttonStyle(SmallButton())
            } else if let stage = model.nativeCorrelationStage {
                Button("Stop capture") { model.stop() }.buttonStyle(SmallButton()).disabled(stage == .stopping)
            } else if model.reflectiveSession {
                Button("Stop swatch session") { model.stop() }.buttonStyle(SmallButton()).disabled(model.directStage == .stopping)
            } else if model.ambientSession {
                Button("Stop ambient session") { model.stop() }.buttonStyle(SmallButton()).disabled(model.directStage == .stopping)
            } else if model.whiteSession {
                Button("Stop measurement") { model.stop() }.buttonStyle(SmallButton())
            }
            Button { model.showConsole.toggle() } label: { Label(model.showConsole ? "Hide console" : "Session console", systemImage: "terminal") }.buttonStyle(.plain).font(.system(size: 11))
        }.padding(.horizontal, 25).padding(.vertical, 13)
            .background(Palette.sidebar).overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
    }
}

struct PageIntro: View {
    var eyebrow: String
    var title: String
    var detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Eyebrow(text: eyebrow)
            Text(title).font(.system(size: 30, weight: .semibold)).tracking(-0.7)
            Text(detail).font(.system(size: 13)).foregroundStyle(Palette.secondary).lineSpacing(3)
        }.padding(.bottom, 3)
    }
}

struct DeviceSelectors: View {
    @ObservedObject var model: StudioModel
    var displayEnabled = true
    var monitorHint = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            FormField(label: "Monitor (-d)", hint: monitorHint) {
                Picker("Monitor", selection: $model.settings.display) {
                    if !model.discovery.displays.contains(where: { $0.id == model.settings.display }) {
                        Text("Display \(model.settings.display) · manual").tag(model.settings.display)
                    }
                    ForEach(model.discovery.displays) { display in Text("\(display.id). \(display.name)").tag(display.id) }
                }
            }.disabled(!displayEnabled)
            FormField(label: "Instrument port (-c)") {
                Picker("Instrument", selection: $model.settings.instrument) {
                    if !model.discovery.instruments.contains(where: { $0.id == model.settings.instrument }) {
                        Text("Port \(model.settings.instrument) · manual").tag(model.settings.instrument)
                    }
                    ForEach(model.discovery.instruments) { instrument in
                        Text("\(instrument.id). \(DirectInstrument.correctionMeterLabel(instrument.name))").tag(instrument.id)
                    }
                }
            }
            HStack(spacing: 7) {
                Image(systemName: model.hasInstrument ? "checkmark.circle.fill" : "cable.connector").foregroundStyle(model.hasInstrument ? Palette.green : Palette.accent)
                Text(model.hasInstrument ? "Instrument detected" : "Connect the i1Pro3 Plus, then refresh").font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
        }.disabled(model.running)
    }
}

struct CalibrationView: View {
    @ObservedObject var model: StudioModel
    @State private var advanced = false

    var body: some View {
        if !model.checkingInstalledProfile {
            Picker("Measurement engine", selection: $model.useNativeCalibration) {
                Text("Direct USB").tag(true)
                Text("ArgyllCMS").tag(false)
            }.pickerStyle(.segmented).disabled(model.running)
        }
        if model.useNativeCalibration || model.checkingInstalledProfile { NativeCalibrationView(model: model) }
        else { legacyCalibration }
    }

    @ViewBuilder private var legacyCalibration: some View {
        HStack(alignment: .center, spacing: 18) {
            PageIntro(eyebrow: "01 / Monitor calibration", title: "Colour you can work with.", detail: "Set your targets. Let ArgyllCMS measure, calibrate, and profile your display.")
            Spacer(minLength: 0)
            Button { model.startCalibration() } label: { Label("Start calibration", systemImage: "play.fill") }.buttonStyle(PrimaryButton()).disabled(!model.canStart)
        }
        HStack(alignment: .top, spacing: 20) {
            Panel(title: "Your setup", icon: "display") {
                MonitorArt()
                DeviceSelectors(model: model)
                Divider().overlay(Palette.line)
                Hint(icon: "sun.max", text: "Let the monitor warm up. Turn off Night Shift, True Tone, HDR, and automatic brightness for an SDR calibration.")
            }.frame(width: 290)
            VStack(spacing: 20) {
                Panel(title: "Calibration targets", subtitle: "SDR") {
                    I1ProfilerTargetSourcePicker(useI1Profiler: $model.useI1ProfilerWhiteTarget)
                    if !model.useI1ProfilerWhiteTarget {
                        HStack(spacing: 8) {
                            preset("General", white: "6500", brightness: "120", gamma: "2.2")
                            preset("sRGB", white: "6500", brightness: "120", gamma: "s")
                            preset("Video", white: "6500", brightness: "100", gamma: "bt1886")
                            preset("Native", white: "", brightness: "", gamma: "2.2")
                        }.padding(.bottom, 2)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        if model.useI1ProfilerWhiteTarget {
                            FormField(label: "Target white point (-w)", hint: "Display white omits -w") {
                                I1ProfilerTargetPicker(target: $model.i1ProfilerWhiteTarget)
                            }
                        } else {
                            FormField(label: "Target white point (-t)", hint: "Daylight locus; Native omits -t") {
                                Picker("White point", selection: $model.settings.whitePoint) {
                                    Text("D65 · 6500 K").tag("6500"); Text("D50 · 5000 K").tag("5000"); Text("D55 · 5500 K").tag("5500"); Text("Native").tag("")
                                    if !["6500", "5000", "5500", ""].contains(model.settings.whitePoint) { Text("\(model.settings.whitePoint) K").tag(model.settings.whitePoint) }
                                }
                            }
                        }
                        FormField(label: "Target brightness (-b)", hint: "cd/m² · blank keeps native brightness") {
                            TextField("Native", text: $model.settings.luminance).textFieldStyle(.roundedBorder)
                        }
                        FormField(label: "Tone response (-g / -G)", hint: "BT.1886 uses -G2.4 -f0") {
                            Picker("Tone response", selection: $model.settings.toneCurve) {
                                Text("Gamma 2.2").tag("2.2"); Text("Gamma 2.4").tag("2.4"); Text("sRGB").tag("s"); Text("BT.1886").tag("bt1886"); Text("L*").tag("l"); Text("Rec.709").tag("709")
                            }
                        }
                    }
                    if model.useI1ProfilerWhiteTarget {
                        I1ProfilerTargetDetails(target: model.i1ProfilerWhiteTarget,
                                                needsStandardObserver: model.i1ProfilerWhiteTargetNeedsStandardObserver)
                    }
                    Divider().overlay(Palette.line)
                    HStack(spacing: 16) {
                        FormField(label: "Quality (-q)", hint: "Calibration and detailed ICC creation") {
                            Picker("Quality", selection: $model.settings.quality) { Text("Low").tag("l"); Text("Medium").tag("m"); Text("High").tag("h") }
                        }
                        FormField(label: "Profile name") { TextField("My Monitor", text: $model.settings.name).textFieldStyle(.roundedBorder) }
                    }
                }.disabled(model.running)
                Panel(title: "Choose your workflow", icon: "point.3.connected.trianglepath.dotted") {
                    ForEach(Workflow.allCases) { flow in
                        Button { model.settings.workflow = flow } label: {
                            HStack(alignment: .center, spacing: 12) {
                                Image(systemName: model.settings.workflow == flow ? "largecircle.fill.circle" : "circle").foregroundStyle(model.settings.workflow == flow ? Palette.accent : Palette.secondary)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(flow.rawValue).font(.system(size: 12, weight: .semibold))
                                    Text(flow.detail).font(.system(size: 11)).foregroundStyle(Palette.secondary).multilineTextAlignment(.leading)
                                }
                                Spacer()
                                if flow == .quick { Text("START HERE").font(.system(size: 8, weight: .bold, design: .monospaced)).tracking(1).foregroundStyle(Palette.accent) }
                            }.padding(12).background(model.settings.workflow == flow ? Palette.accent.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(model.settings.workflow == flow ? Palette.accent.opacity(0.3) : Palette.line))
                        }.buttonStyle(.plain).disabled(model.running)
                    }
                    if model.settings.workflow == .detailed {
                        HStack {
                            Text("Total patches (-f)").font(.system(size: 12)).help("targen adds full-spread points until this total, including the fixed greyscale and white/black patches.")
                            Spacer()
                            Stepper("\(model.settings.patches)", value: $model.settings.patches, in: 32...10000, step: 25).fixedSize()
                        }
                        Picker("ICC profile type (-a)", selection: $model.settings.profileAlgorithm) {
                            Text("Shaper + matrix").tag("s"); Text("Single shaper + matrix").tag("S"); Text("XYZ LUT + matrix").tag("X"); Text("Lab LUT").tag("l"); Text("Gamma + matrix").tag("g")
                        }
                    }
                }.disabled(model.running)
            }
        }
        Panel(title: "Commands to run", subtitle: "Exact flags from these controls", icon: "terminal") {
            CommandPreviewView(commands: model.plannedCommands, error: model.calibrationPreviewError)
            let missing = model.missingCalibrationTools
            if !missing.isEmpty {
                Text("Missing tools: " + missing.map(\.rawValue).joined(separator: ", ")).foregroundStyle(.red)
            }
        }
        Panel(title: "Advanced calibration", subtitle: "Instrument, patch, and extra flags") {
            DisclosureGroup("Show advanced controls", isExpanded: $advanced) {
                AdvancedCalibrationView(model: model).padding(.top, 18)
            }.font(.system(size: 12))
        }
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Your i1Pro3 Plus may request a white-tile calibration first.").font(.system(size: 12))
                Text("Follow the prompts in the session console. Profiles are installed separately.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
            Spacer(minLength: 14)
            Button { model.startCalibration() } label: { Label("Start calibration", systemImage: "play.fill") }.buttonStyle(PrimaryButton()).disabled(!model.canStart)
        }.padding(.vertical, 3)
        if let profile = model.lastProfile {
            Panel(title: "Profile ready", icon: "checkmark.circle") {
                HStack {
                    Text(profile.lastPathComponent).font(.system(size: 12))
                    Spacer()
                    Button("Reveal") { model.reveal(profile) }.buttonStyle(SmallButton())
                    Button("Open in Profiles") { model.showProfileInLibrary(profile) }.buttonStyle(PrimaryButton()).disabled(model.running)
                }
            }
        }
    }

    private func preset(_ title: String, white: String, brightness: String, gamma: String) -> some View {
        let selected = model.settings.whitePoint == white && model.settings.luminance == brightness && model.settings.toneCurve == gamma
        return Button { model.settings.whitePoint = white; model.settings.luminance = brightness; model.settings.toneCurve = gamma } label: {
            Text(title).font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 9)
                .foregroundStyle(selected ? Palette.accent : Palette.secondary)
                .background(selected ? Palette.accent.opacity(0.08) : Palette.inset, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Palette.accent.opacity(0.25) : .clear))
        }.buttonStyle(.plain)
    }
}

struct AdvancedCalibrationView: View {
    @ObservedObject var model: StudioModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 20) {
                FormField(label: "Observer / CMF (-Q)", hint: model.settings.observer == "1931_2" ? "Standard ICC colour and cd/m² brightness" : "Custom/alternate observers create nonstandard ICC colour values") {
                    CIEObserverPicker(model: model)
                }
                FormField(label: "Display mode (-y)", hint: "Blank = automatic; instrument-specific code") { TextField("Automatic", text: $model.settings.displayType).textFieldStyle(.roundedBorder) }
                if !model.useI1ProfilerWhiteTarget {
                    FormField(label: "Custom white temperature (-t)", hint: "Kelvin; blank = native") { TextField("Native", text: $model.settings.whitePoint).textFieldStyle(.roundedBorder) }
                }
            }
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Adjust monitor controls first (omit -m)", isOn: $model.settings.adjustControls)
                        .help("When checked, Argyll guides adjustment of the monitor's own controls. Uncheck to send -m and skip directly to calibration.")
                    Toggle("High resolution spectral mode (-H)", isOn: $model.settings.highResolution)
                    Toggle("Save spectra in detailed measurements (-s)", isOn: $model.settings.spectral)
                        .disabled(model.settings.workflow != .detailed)
                        .help("dispread -s saves spectral data in the .ti3 file. Used only by Detailed profile, not Quick profile or Calibration only.")
                }
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Black background around patch (-F)", isOn: $model.settings.blackBackground)
                    Toggle("Video levels 16–235 (-E)", isOn: $model.settings.videoRange)
                        .help("Limited video signal range. Leave off for normal full-range RGB desktop output; selecting a video tone curve does not automatically change signal range.")
                    Picker("Drift compensation (-I)", selection: $model.settings.drift) { Text("Off").tag(""); Text("White · -Iw").tag("w"); Text("Black · -Ib").tag("b"); Text("Both · -Ibw").tag("bw") }
                }
            }.toggleStyle(.checkbox).font(.system(size: 12))
            HStack {
                Text("Patch scale (-P)").font(.system(size: 12)); Slider(value: $model.settings.patchScale, in: 0.5...3, step: 0.1)
                Text("\(model.settings.patchScale, specifier: "%.1f")×").font(.system(size: 11, design: .monospaced)).frame(width: 40)
            }
            MeasurementCorrectionStatus(model: model)
            Divider()
            extra("Additional dispcal arguments", text: $model.settings.calibrationExtra)
            if model.settings.workflow == .detailed {
                extra("Additional targen arguments", text: $model.settings.targetExtra)
                extra("Additional dispread arguments", text: $model.settings.readingExtra)
                extra("Additional colprof arguments", text: $model.settings.profileExtra)
            }
            Text("Extra flags add options that have no control here. Flags managed by these controls cannot be silently overridden. Use Command lab for unrestricted arguments, filenames, and ordering.").font(.system(size: 11)).foregroundStyle(Palette.secondary)
        }.disabled(model.running)
    }
    private func extra(_ label: String, text: Binding<String>) -> some View {
        FormField(label: label) { TextField("Optional flags, with quotes around paths containing spaces", text: text).textFieldStyle(.roundedBorder).font(.system(size: 11, design: .monospaced)) }
    }
}
