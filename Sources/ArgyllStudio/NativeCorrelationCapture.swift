import AppKit
import ArgyllCore
import CoreGraphics

enum NativeCorrelationStage {
    case tile, calibrating, referenceReady, readingReference, referenceSaveFailed, verificationTile, verificationReady
    case readingVerification, betweenMeters, colorimeterReady, readingColorimeter, fitting, stopping
}

@MainActor
final class ReferenceConnection {
    private(set) var serial: UInt32?

    func connect(open: () async throws -> UInt32, validate: (UInt32) throws -> Void,
                 close: () async -> Void) async throws {
        do {
            try Task.checkCancellation()
            let candidate = try await open()
            try Task.checkCancellation()
            guard candidate != 0, serial == nil || serial == candidate else {
                throw TileCalibrationError.connection("Reconnect the spectrometer used for the reference chart.")
            }
            do { try validate(candidate) }
            catch { throw TileCalibrationError.configuration(error.localizedDescription) }
            serial = candidate
        } catch {
            await close()
            try Task.checkCancellation()
            if error is CancellationError || error is TileCalibrationError { throw error }
            throw TileCalibrationError.connection(error.localizedDescription)
        }
    }
}

@MainActor
final class NativeCorrelationCapture {
    let directory: URL
    let colorimeterName: String
    let comparisonChart: SpectroKitComparison.Chart?
    private let display: UInt32
    private let displayName: String
    private let measurementProtocol: DirectPatchProtocol
    private let setup: NativeCorrectionSetup
    private let startingProfile: String
    private let startingGamma: MonitorGammaTable?
    private let reference: NativeI1Pro3Plus
    private let referenceGrid: NativeSpectralGrid
    private let observer: NativeObserver
    private let slitFunction: SlitFunction?
    private let colorimeter: NativeI1DisplayPro
    private let settings: CorrectionSettings
    private let bypassCurves: Bool
    private let filename: String?
    private let onCancel: () -> Void
    private let presentation: NativePatchPresentation
    private var patch: NativeDisplayPatch?
    private let connection = ReferenceConnection()
    private var referenceReadings: [NativeMeterReading] = []
    private var colorimeterReadings: [NativeMeterReading] = []
    private var whiteVerification: [NativeMeterReading] = []

    private struct WhiteReport: Encodable {
        let readings: [NativeMeterReading]
        let patchProtocolID: String
        let calibrationCurvesBypassed: Bool
        let referenceCheck: NativeCorrelationChart.WhiteComparison
        let correctedCheck: NativeCorrelationChart.WhiteComparison?
        let referenceColorimetry: NativeCorrelationReferenceColorimetry?
    }

    init(screen: NSScreen, measurementProtocol: DirectPatchProtocol, presentation: NativePatchPresentation,
         directory: URL, colorimeterName: String, settings: CorrectionSettings, bypassCurves: Bool,
         reference: NativeI1Pro3Plus, referenceGrid: NativeSpectralGrid, slitFunction: SlitFunction?, observer: NativeObserver,
         colorimeter: NativeI1DisplayPro, comparisonChart: SpectroKitComparison.Chart? = nil, onCancel: @escaping () -> Void) throws {
        let display = NativeDisplayPatch.id(of: screen)
        guard let startingProfile = NativeProfileAssignment.fingerprint(display: display) else {
            throw ArgumentError.invalid("ColorSync could not identify the display’s active profile.")
        }
        self.comparisonChart = comparisonChart
        if comparisonChart != nil {
            guard SpectroKitSpot.Correction(display: display) == .studioDisplayXDR, !bypassCurves,
                  referenceGrid == .standard, slitFunction == nil, observer.identity.isStandard,
                  settings.referenceColorimetry == .directUSB else {
                throw ArgumentError.invalid("Use Studio Display XDR with CIE 1931 and standard Direct USB reference readings.")
            }
        }
        self.presentation = presentation
        self.measurementProtocol = measurementProtocol
        self.directory = directory
        self.colorimeterName = colorimeterName
        self.display = display
        displayName = screen.localizedName
        setup = try NativeCorrectionSetup.current(display: display)
        self.startingProfile = startingProfile
        startingGamma = try? NativeDisplayGamma.read(display)
        self.reference = reference
        self.referenceGrid = referenceGrid
        self.observer = observer
        self.slitFunction = slitFunction
        self.colorimeter = colorimeter
        self.settings = settings
        self.bypassCurves = bypassCurves
        self.onCancel = onCancel
        filename = comparisonChart == nil ? try settings.outputName() : nil
    }

    func connectReference() async throws {
        try await connection.connect(open: { try await reference.connect().serial },
                                     validate: { try slitFunction?.validate(meterSerial: $0) },
                                     close: { await reference.close() })
    }

    func calibrateReference() async throws -> NativeI1Pro3Plus.CalibrationReport {
        do { return try await reference.calibrate(diagnosticsDirectory: directory) }
        catch {
            await reference.close()
            throw error
        }
    }

    func showAlignment() throws {
        try checkDisplay()
        if let patch {
            patch.update(level: 1)
            patch.showForAlignment()
        } else {
            guard let screen = NSScreen.screens.first(where: { NativeDisplayPatch.id(of: $0) == display }) else {
                throw ArgumentError.invalid("The selected display disconnected.")
            }
            patch = NativeDisplayPatch(screen: screen, level: 1, measurementProtocol: measurementProtocol,
                                       presentation: presentation, showsAlignmentTarget: true, onCancel: onCancel)
        }
    }

    func measureReference(progress: (Int, Int) -> Void) async throws -> SpectroKitComparison.Reference? {
        let points = comparisonChart?.patches ?? NativeCorrelationChart.patches
        referenceReadings = try await measurePass(points: points, progress: progress, read: readReference)
        await reference.close()
        try checkDisplay()
        if let comparisonChart {
            guard let serial = connection.serial else { throw ArgumentError.invalid("Missing i1Pro 3 Plus serial.") }
            let pass = try SpectroKitComparison.Reference(chart: comparisonChart, readings: referenceReadings,
                                                          displayUUID: setup.display, preset: setup.preset,
                                                          profileSHA256: startingProfile, presentation: measurementProtocol,
                                                          serial: serial)
            closePatch()
            return pass
        }
        try writeChart(referenceReadings, meter: DirectInstrument.spectrometer.rawValue, serial: connection.serial.map { String($0) }, spectral: true, name: "reference.ti3")
        closePatch()
        return nil
    }

    func verifyReferenceWhite() async throws -> NativeCorrelationChart.WhiteComparison {
        let readings = try await measurePass(points: Array(repeating: SIMD3(repeating: 1), count: 3),
                                             progress: { _, _ in }, read: readReference)
        closePatch()
        await reference.close()
        try checkDisplay()
        // Preserve evidence even if the spread check rejects this group.
        try JSONEncoder().encode(readings).write(to: directory.appendingPathComponent("reference-white-samples.json"), options: .atomic)
        whiteVerification = readings
        let report = try writeWhiteReport()
        guard report.referenceCheck.agrees else {
            throw ArgumentError.invalid("The spectrometer’s chart and independent white readings disagree (\(report.referenceCheck.differenceDescription)). Leave the display settings as they are, reseat the meter and start a fresh capture.")
        }
        return report.referenceCheck
    }

    private func readReference() async throws -> NativeMeterReading {
        let reading = try await reference.measure(grid: referenceGrid, slitFunction: slitFunction, observer: observer)
        guard comparisonChart != nil || reading.photometricY <= NativeI1Pro3Plus.displayLuminanceRange.upperBound else {
            throw ArgumentError.invalid("Reference patch exceeds the spectrometer’s luminance range.")
        }
        return try settings.referenceColorimetry.referenceReading(reading)
    }

    func measureSpectroKit(reference pairedReference: SpectroKitComparison.Reference,
                           selectedReference: SpectroKitComparison.ReferenceMode,
                           progress: (Int, Int) -> Void) async throws -> SpectroKitComparison {
        guard pairedReference.chart == comparisonChart else {
            throw ArgumentError.invalid("The reference chart does not match this comparison.")
        }
        try checkDisplay()
        let meter = try await SpectroKitSpot.connect(correction: .studioDisplayXDR)
        let samples = try await measurePass(points: pairedReference.patches, progress: progress) {
            try await Self.readPairedPatch(verify: self.checkDisplay) {
                try await SpectroKitSpot.measure(meter, correction: .studioDisplayXDR)
            }
        }
        closePatch()
        return try SpectroKitComparison(reference: pairedReference, meter: meter, readings: samples,
                                       selectedReference: selectedReference)
    }

    // Stay inside the settled patch's read callback. Leaving it closes the patch on error.
    static func readPairedPatch(verify: () throws -> Void,
                                read: () async throws -> NativeMeterReading) async throws -> NativeMeterReading {
        for _ in 0..<2 {
            do { return try await read() }
            catch is SpectroKitSpot.InvalidSample {
                try Task.checkCancellation()
                try verify()
            }
        }
        return try await read()
    }

    func measureColorimeter(progress: (Int, Int) -> Void) async throws {
        _ = try await colorimeter.connect()
        guard let serial = await colorimeter.serialNumber else {
            throw ArgumentError.invalid("The connected colorimeter did not report a serial number.")
        }
        colorimeterReadings = try await measurePass(points: NativeCorrelationChart.patches, progress: progress) { try await self.colorimeter.measure() }
        await colorimeter.close()
        try checkDisplay()
        try writeChart(colorimeterReadings, meter: colorimeterName, serial: serial, spectral: false, name: "colorimeter.ti3")
        closePatch()
    }

    func fit() throws
        -> (fit: MonitorCorrelation, white: NativeCorrelationChart.WhiteCheck?, spot: NativeCorrelationChart.WhiteComparison,
            matrix: URL, validation: URL) {
        try Task.checkCancellation()
        guard let filename else { throw ArgumentError.invalid("A SpectroKit comparison cannot be used for a CCMX fit.") }
        let target = try MonitorMeasurements(url: directory.appendingPathComponent("colorimeter.ti3"))
        let baseline = try MonitorMeasurements(url: directory.appendingPathComponent("reference.ti3"))
        let fit = try MonitorCorrelation(reference: baseline, colorimeter: target)
        let spot = try NativeCorrelationChart.compareWhite(chart: colorimeterReadings, spot: whiteVerification, using: fit, observer: observer)
        _ = try writeWhiteReport(correctedCheck: spot)
        guard spot.agrees else {
            throw ArgumentError.invalid("The fitted colorimeter white differs from the independent spectrometer reading (\(spot.differenceDescription)). Check meter placement and repeat the capture.")
        }
        let validation = try NativeCorrelationChart.validate(reference: referenceReadings, colorimeter: colorimeterReadings, using: fit)
        let technology = ["l": "LCD", "o": "OLED", "c": "CRT", "m": "Plasma"][settings.technology] ?? ""
        let matrix = try fit.ccmx(name: settings.name, display: displayName, technology: technology, refresh: "n",
                                  reference: baseline, colorimeter: target)
        _ = try CorrectionDocument(text: matrix)
        let matrixURL = directory.appendingPathComponent(filename)
        let validationURL = directory.appendingPathComponent("holdout-validation.csv")
        try validation.csv.write(to: validationURL, atomically: true, encoding: .utf8)
        try matrix.write(to: matrixURL, atomically: true, encoding: .utf8)
        return (fit, validation.white, spot, matrixURL, validationURL)
    }

    private func writeWhiteReport(correctedCheck: NativeCorrelationChart.WhiteComparison? = nil) throws -> WhiteReport {
        let mode = settings.referenceColorimetry
        let referenceCheck = try NativeCorrelationChart.compareWhite(chart: referenceReadings, spot: whiteVerification,
                                                                     observer: observer, referenceColorimetry: mode)
        let report = WhiteReport(readings: whiteVerification, patchProtocolID: measurementProtocol.id,
                                 calibrationCurvesBypassed: bypassCurves,
                                 referenceCheck: referenceCheck, correctedCheck: correctedCheck,
                                 referenceColorimetry: mode == .directUSB ? nil : mode)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: directory.appendingPathComponent("reference-white-check.json"), options: .atomic)
        return report
    }

    func closeColorimeter() async { await colorimeter.close() }

    func closePatch() { patch?.close(); patch = nil }

    func close() async {
        closePatch()
        await reference.close()
        await colorimeter.close()
    }

    private func checkDisplay() throws {
        try Task.checkCancellation()
        guard CGDisplayIsOnline(display) != 0 else {
            throw ArgumentError.invalid("The selected display disconnected.")
        }
        let currentSetup = try NativeCorrectionSetup.current(display: display)
        if comparisonChart != nil {
            guard SpectroKitSpot.Correction(display: display) == .studioDisplayXDR,
                  currentSetup.display == setup.display, currentSetup.preset == setup.preset else {
                throw ArgumentError.invalid("The XDR display or preset changed. Start a fresh comparison.")
            }
        } else {
            try setup.validate(current: currentSetup)
        }
        if let startingGamma {
            let current = try NativeDisplayGamma.read(display)
            guard current.matches(startingGamma, tolerance: DirectCurveBypass.tolerance) else {
                throw ArgumentError.invalid("Display curves changed between chart readings. Repeat the capture.")
            }
        }
        guard NativeProfileAssignment.fingerprint(display: display) == startingProfile else {
            throw ArgumentError.invalid("The active display profile changed. Start a fresh pair of charts in the same display setup.")
        }
    }

    // Restore after each chart and after the independent white check, before any meter swap.
    private func measurePass(points: [SIMD3<Double>], progress: (Int, Int) -> Void,
                             read: () async throws -> NativeMeterReading) async throws -> [NativeMeterReading] {
        guard let patch else { throw ArgumentError.invalid("The native test patch closed.") }
        try checkDisplay()
        func capture(verify: () throws -> Void) async throws -> [NativeMeterReading] {
            var readings: [NativeMeterReading] = []
            for (index, point) in points.enumerated() {
                try Task.checkCancellation()
                progress(index, points.count)
                let reading = try await patch.measure(rgb: point) {
                    try verify()
                    return try await read()
                }
                try verify()
                readings.append(reading)
            }
            return readings
        }
        let readings: [NativeMeterReading]
        if bypassCurves {
            let curves = try DirectCurveBypass.prepare(display: display, directory: directory)
            readings = try await curves.measure(patch: patch, readGray: read) {
                return try await capture(verify: curves.verify)
            }
        } else {
            readings = try await capture(verify: checkDisplay)
        }
        try checkDisplay()
        progress(points.count, points.count)
        return readings
    }

    private func writeChart(_ readings: [NativeMeterReading], meter: String, serial: String?, spectral: Bool, name: String) throws {
        let text = try NativeCorrelationChart.ti3(readings: readings, meter: meter, serial: serial, display: displayName,
                                                  displayUUID: setup.display, presetID: setup.preset, spectral: spectral,
                                                  referenceColorimetry: spectral ? settings.referenceColorimetry : .directUSB,
                                                  calibrationCurvesBypassed: bypassCurves, patchProtocolID: measurementProtocol.id)
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}
