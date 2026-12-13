import XCTest
import simd
@testable import ArgyllCore

final class MonitorCorrelationTests: XCTestCase {
    func testCancelledImportStopsParsingAndFitting() async throws {
        let rows = [(100.0, 0.0, 0.0, SIMD3<Double>(10, 2, 1)),
                    (0.0, 100.0, 0.0, SIMD3<Double>(1, 15, 2)),
                    (0.0, 0.0, 100.0, SIMD3<Double>(1, 2, 20))]
        let text = table(rows, reference: true, whiteY: nil)
        let reference = try MonitorMeasurements(text: text)
        let target = try MonitorMeasurements(text: table(rows, reference: false, whiteY: nil))
        _ = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try MonitorMeasurements(text: text)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: target)) { XCTAssertTrue($0 is CancellationError) }
        }.result
    }

    func testIndependentWhiteCheckCatchesTheRecordedXDRReferenceShift() throws {
        func white(_ x: Double, _ y: Double, _ z: Double) -> NativeMeterReading {
            NativeMeterReading(x: x, y: y, z: z, spectrum: [], minimumChromaticityLuminance: 0.2)
        }
        // Means and repeats from the affected chart and the independent Direct USB spot session.
        let captured = white(114.16141214992959, 122.03509859040824, 129.32185086595486)
        let spot = [white(115.08727243149086, 121.56720599104338, 132.4541891217127),
                    white(115.08566348795861, 121.56922645051955, 132.46844158197618),
                    white(115.06544485804551, 121.54982199619981, 132.4495468931047)]
        let count = NativeCorrelationChart.patches.count
        let shifted = try NativeCorrelationChart.compareWhite(chart: Array(repeating: captured, count: count), spot: spot)
        XCTAssertFalse(shifted.agrees)
        XCTAssertGreaterThan(shifted.chromaticityDifference, 0.0025)
        XCTAssertEqual(try XCTUnwrap(shifted.chartCCT), 6488, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(shifted.spotCCT), 6551, accuracy: 2)

        let repeatable = try NativeCorrelationChart.compareWhite(chart: Array(repeating: spot[0], count: count), spot: spot)
        XCTAssertTrue(repeatable.agrees)
        XCTAssertThrowsError(try NativeCorrelationChart.compareWhite(chart: Array(repeating: spot[0], count: count),
                                                                   spot: Array(spot.prefix(2))))
    }

    func testRecoversMatrixFromAbsoluteXYZAndWithholdsNearBlack() throws {
        let samples: [(Double, Double, Double, SIMD3<Double>)] = [
            (100, 0, 0, SIMD3(10, 2, 1)), (0, 100, 0, SIMD3(1, 15, 2)),
            (0, 0, 100, SIMD3(1, 2, 20)), (100, 100, 100, SIMD3(12, 19, 23)),
            (6, 6, 6, SIMD3(0.37, 0.38, 0.39)), (0, 0, 0, SIMD3(0.001, 0.001, 0.001)),
            (0, 0, 0, SIMD3(0.003, 0.003, 0.003))
        ]
        func corrected(_ v: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(1.05 * v.x + 0.02 * v.y, 0.01 * v.x + 0.94 * v.y + 0.03 * v.z, 1.08 * v.z - 0.01 * v.x)
        }
        let rawRows = samples.map { ($0.0, $0.1, $0.2, $0.3) }
        let referenceRows = samples.reversed().map { r, g, b, xyz in
            (r, g, b, r == 0 && g == 0 && b == 0 ? xyz * 25 : corrected(xyz))
        }
        let reference = try MonitorMeasurements(text: table(referenceRows, reference: true, whiteY: 37))
        let colorimeter = try MonitorMeasurements(text: table(rawRows, reference: false, whiteY: nil))
        let result = try MonitorCorrelation(reference: reference, colorimeter: colorimeter)
        XCTAssertEqual(result.fitPatchCount, 4)
        XCTAssertEqual(result.validation.count, 2)
        XCTAssertEqual(result.validationCount, 1)
        let black = try XCTUnwrap(result.validation.first)
        XCTAssertEqual(black.referenceCount, 2)
        XCTAssertTrue(black.isBelowReferenceRange)
        XCTAssertNil(black.correctedChromaticityError)
        XCTAssertGreaterThan(try XCTUnwrap(black.referenceYDeviation), 0.03)
        let errors = try XCTUnwrap(result.nearBlackLuminanceError)
        XCTAssertGreaterThan(errors.raw, 0.001)
        XCTAssertEqual(errors.corrected, 0, accuracy: 1e-12)
        let xyz = SIMD3(3.0, 4.0, 5.0)
        XCTAssertLessThan(distance(result.corrected(xyz), corrected(xyz)), 1e-11)
        let ccmx = try result.ccmx(name: "Test", display: "LCD", technology: "LCD", refresh: "n",
                                   reference: reference, colorimeter: colorimeter)
        let document = try CorrectionDocument(text: ccmx)
        XCTAssertEqual(document.metadata["DISPLAY_TYPE_BASE_ID"], "1")
        XCTAssertEqual(document.metadata["DISPLAY_TYPE_REFRESH"], "NO")
        XCTAssertEqual(try XCTUnwrap(document.matrix)[1][2], 0.03, accuracy: 1e-12)
        XCTAssertTrue(result.validationCSV.contains("Below reference range"))
    }

    func testRejectsMismatchedAndRankDeficientCharts() throws {
        let rows = (1...4).map { index -> (Double, Double, Double, SIMD3<Double>) in
            let code = Double(index * 25)
            return (code, code, code, SIMD3(repeating: Double(index)))
        }
        let reference = try MonitorMeasurements(text: table(rows, reference: true, whiteY: nil))
        let colorimeter = try MonitorMeasurements(text: table(rows, reference: false, whiteY: nil))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: colorimeter)) {
            XCTAssertTrue($0.localizedDescription.contains("independent color channels"))
        }
        let incomplete = try MonitorMeasurements(text: table(Array(rows.dropLast()), reference: false, whiteY: nil))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: incomplete)) {
            XCTAssertTrue($0.localizedDescription.contains("same RGB patches"))
        }
    }

    func testCCMXPreservesCurveModeAndRejectsMixedCharts() throws {
        let samples = NativeCorrelationChart.patches.map { rgb in
            NativeMeterReading(x: 50 * rgb.x + 35 * rgb.y + 25 * rgb.z,
                               y: 24 * rgb.x + 90 * rgb.y + 7 * rgb.z,
                               z: 2 * rgb.x + 12 * rgb.y + 120 * rgb.z,
                               spectrum: [], minimumChromaticityLuminance: 0)
        }
        func chart(reference: Bool, bypass: Bool?) throws -> MonitorMeasurements {
            let readings = reference ? samples.map {
                NativeMeterReading(x: $0.x, y: $0.y, z: $0.z, spectrum: Array(repeating: 0.01, count: 36),
                                   spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
            } : samples
            var text = try NativeCorrelationChart.ti3(readings: readings, meter: reference ? "X-Rite i1Pro3 Plus" : "i1Display Pro",
                serial: nil, display: "Studio Display XDR", displayUUID: "uuid", presetID: "preset", spectral: reference,
                calibrationCurvesBypassed: bypass ?? false)
            if bypass == nil {
                text = text.components(separatedBy: .newlines).filter { !$0.contains(NativeCorrelationChart.bypassKeyword) }.joined(separator: "\n")
            }
            return try MonitorMeasurements(text: text)
        }
        for bypass in [true, false, nil] as [Bool?] {
            let reference = try chart(reference: true, bypass: bypass)
            let target = try chart(reference: false, bypass: bypass)
            let fit = try MonitorCorrelation(reference: reference, colorimeter: target)
            XCTAssertEqual(fit.calibrationCurvesBypassed, bypass)
            let ccmx = try fit.ccmx(name: "Capture", display: "Studio Display XDR", technology: "LCD", refresh: "n",
                                    reference: reference, colorimeter: target)
            let metadata = try CorrectionDocument(text: ccmx).metadata
            XCTAssertEqual(metadata[NativeCorrelationChart.bypassKeyword], bypass.map { $0 ? "YES" : "NO" })
            let mixed = try chart(reference: false, bypass: bypass != true)
            XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: mixed))
        }
    }

    func testDirectUSBChartsRoundTripThroughTheNativeFitterWithIndependentWhiteChecks() throws {
        let points = NativeCorrelationChart.patches
        XCTAssertEqual(points.count, 43)
        let referenceReadings = points.map { rgb in
            let r = pow(rgb.x, 2.2), g = pow(rgb.y, 2.2), b = pow(rgb.z, 2.2)
            return NativeMeterReading(x: 50 * r + 35 * g + 25 * b, y: 24 * r + 90 * g + 7 * b, z: 2 * r + 12 * g + 120 * b,
                                      spectrum: Array(repeating: 0.01, count: 36), spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
        }
        let colorimeterReadings = referenceReadings.map {
            NativeMeterReading(x: $0.x / 1.04, y: $0.y / 1.02, z: $0.z / 0.99, spectrum: [], minimumChromaticityLuminance: 0)
        }
        let referenceText = try NativeCorrelationChart.ti3(readings: referenceReadings, meter: "X-Rite i1Pro3 Plus", serial: nil, display: "Studio Display XDR",
                                                         displayUUID: "measured-display", presetID: "factory-slot:test", spectral: true)
        let colorimeterText = try NativeCorrelationChart.ti3(readings: colorimeterReadings, meter: "Calibrite Display Plus HL", serial: "Fixture.42",
                                                           display: "Studio Display XDR", displayUUID: "measured-display",
                                                           presetID: "factory-slot:test", spectral: false)
        XCTAssertTrue(referenceText.contains("NUMBER_OF_SETS 43"))
        XCTAssertTrue(referenceText.contains("SPEC_730"))
        let reference = try MonitorMeasurements(text: referenceText)
        let colorimeter = try MonitorMeasurements(text: colorimeterText)
        XCTAssertEqual(Set(reference.readings.keys), Set(colorimeter.readings.keys))
        let whitePatch = SIMD3<Double>(repeating: 100)
        XCTAssertEqual(reference.readings[whitePatch]?.count, 6)
        XCTAssertEqual(colorimeter.readings[whitePatch]?.count, 6)
        XCTAssertEqual(reference.roles?[whitePatch], .check)
        let table = try CGATSTable(text: referenceText, signatures: ["CTI3"], context: "Reference chart")
        let spectrumIndex = try XCTUnwrap(table.fields.firstIndex(of: "SPEC_730"))
        XCTAssertEqual(Double(table.samples[spectrumIndex]), 0.01)
        let fit = try MonitorCorrelation(reference: reference, colorimeter: colorimeter)
        XCTAssertEqual(fit.fitPatchCount, 21)
        XCTAssertEqual(fit.validation.first(where: { $0.rgb == SIMD3(repeating: 6) })?.referenceCount, 3)
        let validation = try NativeCorrelationChart.validate(reference: referenceReadings, colorimeter: colorimeterReadings, using: fit)
        let white = try XCTUnwrap(validation.white)
        XCTAssertEqual(white.sampleCount, 6)
        XCTAssertGreaterThan(white.rawError, 0.001)
        XCTAssertEqual(white.correctedError, 0, accuracy: 1e-12)
        XCTAssertTrue(validation.csv.contains("100.0,100.0,100.0"))
        let document = try CorrectionDocument(text: fit.ccmx(name: "Native test", display: "Studio Display XDR", technology: "LCD",
                                                             refresh: "n", reference: reference, colorimeter: colorimeter))
        XCTAssertEqual(document.metadata["INSTRUMENT_SERIAL"], "Fixture.42")
        XCTAssertEqual(document.metadata["DISPLAY_UUID"], "measured-display")
        XCTAssertEqual(document.metadata["DISPLAY_PRESET_ID"], "factory-slot:test")
        XCTAssertEqual(document.metadata["COLORIMETER_MEASUREMENT_ENGINE"], "Direct USB")
        XCTAssertTrue(document.requiresDirectUSB)

        let changedReferenceReadings = zip(points, referenceReadings).map { rgb, reading in
            guard rgb == SIMD3(repeating: 1) else { return reading }
            return NativeMeterReading(x: reading.x + 20, y: reading.y, z: reading.z, spectrum: reading.spectrum,
                                      spectralGrid: .standard, minimumChromaticityLuminance: 0.2)
        }
        let changedReference = try MonitorMeasurements(text: NativeCorrelationChart.ti3(
            readings: changedReferenceReadings, meter: "X-Rite i1Pro3 Plus", serial: nil, display: "Studio Display XDR",
            displayUUID: "measured-display", presetID: "factory-slot:test", spectral: true))
        XCTAssertEqual(try MonitorCorrelation(reference: changedReference, colorimeter: colorimeter).matrix, fit.matrix)
        let differentRoles = try MonitorMeasurements(text: colorimeterText.replacingOccurrences(of: "VALIDATION", with: "FIT"))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: differentRoles))
        let differentPreset = try MonitorMeasurements(text: colorimeterText.replacingOccurrences(of: "factory-slot:test", with: "factory-slot:other"))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: differentPreset))
        XCTAssertThrowsError(try NativeCorrelationChart.validate(reference: [], colorimeter: colorimeterReadings, using: fit))
    }

    func testI1ProfilerReferenceFitsComparisonXYZAndUsesMeasuredLuminanceForRange() throws {
        let mode = NativeCorrelationReferenceColorimetry.i1ProfilerModel
        let points = NativeCorrelationChart.patches
        let red = (615.0, 10.0, 0.0357417396848954)
        let green = (535.0, 14.0, 0.03412338834015947)
        let blue = (450.0, 7.0, 0.05093060772379587)
        func spectrum(_ rgb: SIMD3<Double>) -> [Double] {
            (0..<36).map { band in
                let wavelength = Double(380 + band * 10)
                func peak(_ channel: (center: Double, width: Double, power: Double)) -> Double {
                    let offset = (wavelength - channel.center) / channel.width
                    return channel.power * exp(-0.5 * offset * offset)
                }
                return rgb.x * peak(red) + rgb.y * peak(green) + rgb.z * peak(blue)
            }
        }
        let measured = try points.map { rgb in
            let levels: SIMD3<Double>
            switch rgb {
            case SIMD3(repeating: 0.04): levels = SIMD3(repeating: -0.001)
            case SIMD3(repeating: 0.06): levels = SIMD3(repeating: 0.205)
            default: levels = rgb * 100
            }
            return try CIE1931.reading(spectrum: spectrum(levels))
        }
        let modeled = try measured.map(mode.referenceReading)
        let expected = try XCTUnwrap(WhiteReading(native: measured[0], instrument: "i1Pro 3 Plus").i1ProfilerComparison)
        XCTAssertEqual(modeled[0].xyz, expected.modeledXYZ)
        XCTAssertEqual(modeled[0].photometricY, measured[0].y)
        let signed = try XCTUnwrap(points.firstIndex(of: SIMD3(repeating: 0.04)))
        let dim = try XCTUnwrap(points.firstIndex(of: SIMD3(repeating: 0.06)))
        XCTAssertLessThan(modeled[signed].y, 0)
        XCTAssertLessThan(modeled[dim].y, 0.2)
        XCTAssertGreaterThan(measured[dim].y, 0.2)
        let fine = try CIE1931.reading(spectrum: Array(repeating: 1, count: 106), grid: .fine)
        XCTAssertThrowsError(try mode.referenceReading(fine))

        let raw = measured.map {
            NativeMeterReading(x: $0.x / 1.03, y: $0.y / 0.97, z: $0.z / 1.02, spectrum: [],
                               minimumChromaticityLuminance: 0)
        }
        func chart(_ readings: [NativeMeterReading], spectral: Bool,
                   mode: NativeCorrelationReferenceColorimetry = .directUSB) throws -> String {
            try NativeCorrelationChart.ti3(readings: readings, meter: spectral ? "X-Rite i1Pro3 Plus" : "i1Display Pro",
                                           serial: nil, display: "Fixture", displayUUID: "display", presetID: "preset",
                                           spectral: spectral, referenceColorimetry: mode)
        }
        let referenceText = try chart(modeled, spectral: true, mode: mode)
        let reference = try MonitorMeasurements(text: referenceText)
        let target = try MonitorMeasurements(text: chart(raw, spectral: false))
        let fit = try MonitorCorrelation(reference: reference, colorimeter: target)
        let ordinary = try MonitorMeasurements(text: chart(measured, spectral: true))
        let directFit = try MonitorCorrelation(reference: ordinary, colorimeter: target)
        XCTAssertNotEqual(directFit.matrix, fit.matrix)
        XCTAssertEqual(fit.fitPatchCount, directFit.fitPatchCount)
        XCTAssertEqual(fit.validationCount, directFit.validationCount)
        let dimPatch = try XCTUnwrap(fit.validation.first { $0.rgb.x == 6 })
        XCTAssertFalse(dimPatch.isBelowReferenceRange)
        XCTAssertEqual(dimPatch.referencePhotometricY, modeled[dim].y, accuracy: 1e-9)
        XCTAssertTrue(fit.validationCSV.contains("i1Profiler model Y"))
        let badGrid = referenceText.replacingOccurrences(of: "REFERENCE_SPECTRAL_GRID \"standard\"", with: "REFERENCE_SPECTRAL_GRID \"fine\"")
        XCTAssertThrowsError(try MonitorMeasurements(text: badGrid))
        let missingY = referenceText.replacingOccurrences(of: "PHOTOMETRIC_Y", with: "OTHER_Y")
        XCTAssertThrowsError(try MonitorMeasurements(text: missingY))

        let brightSpectrum = measured[0].spectrum.map { $0 * 5_100 / measured[0].y }
        let bright = try CIE1931.reading(spectrum: brightSpectrum)
        XCTAssertThrowsError(try mode.referenceReading(bright)) {
            XCTAssertTrue($0.localizedDescription.contains("5,000 cd/m²"))
        }
        XCTAssertEqual(try NativeCorrelationReferenceColorimetry.directUSB.referenceReading(bright).xyz, bright.xyz)
        let modeledBright = try XCTUnwrap(I1ProfilerColorimetry.emissiveXYZ(spectrum: brightSpectrum))
        var imported = modeled
        imported[0] = NativeMeterReading(x: modeledBright.x, y: modeledBright.y, z: modeledBright.z, spectrum: brightSpectrum,
                                        spectralGrid: .standard, minimumChromaticityLuminance: 0.2, referencePhotometricY: bright.y)
        let brightReference = try MonitorMeasurements(text: chart(imported, spectral: true, mode: mode))
        XCTAssertThrowsError(try MonitorCorrelation(reference: brightReference, colorimeter: target)) {
            XCTAssertTrue($0.localizedDescription.contains("5,000 cd/m²"))
        }

        let document = try CorrectionDocument(text: fit.ccmx(name: "Modeled white", display: "Fixture", technology: "LCD",
                                                             refresh: "n", reference: reference, colorimeter: target))
        XCTAssertEqual(document.referenceColorimetry, mode)
        XCTAssertEqual(document.referenceSpectralGrid, .standard)
        XCTAssertNil(document.referenceSlitFunctionID)
        let corrected = try document.correctedReading(raw[0])
        XCTAssertEqual(corrected.x, expected.modeledXYZ.x, accuracy: 1e-9)
        XCTAssertEqual(corrected.y, expected.modeledXYZ.y, accuracy: 1e-9)
        XCTAssertEqual(corrected.z, expected.modeledXYZ.z, accuracy: 1e-9)
        let spot = Array(repeating: modeled[0], count: 3)
        let white = try NativeCorrelationChart.compareWhite(chart: raw, spot: spot, using: fit)
        XCTAssertTrue(white.agrees)
        XCTAssertEqual(try XCTUnwrap(white.spotCCT), try XCTUnwrap(expected.modeledCCT), accuracy: 1e-8)
        XCTAssertTrue(try NativeCorrelationChart.validate(reference: modeled, colorimeter: raw, using: fit)
            .csv.contains("i1Profiler model Y"))
    }

    func testI1ProfilerReferencePreferenceIsOptionalForExistingSettings() throws {
        var settings = CorrectionSettings()
        let original = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(CorrectionSettings.self, from: original).referenceColorimetry, .directUSB)
        settings.referenceColorimetry = .i1ProfilerModel
        let optIn = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(CorrectionSettings.self, from: optIn).referenceColorimetry, .i1ProfilerModel)
        settings.referenceColorimetry = .directUSB
        XCTAssertEqual(try JSONDecoder().decode(CorrectionSettings.self, from: JSONEncoder().encode(settings)).referenceColorimetry, .directUSB)
    }

    func testFineReferenceChartFitsAndExportsItsMeasuredXYZ() throws {
        let points = NativeCorrelationChart.patches
        let grid = NativeSpectralGrid.fine
        let slit = "v1:" + String(repeating: "b", count: 64)
        let fine = try points.map { rgb in
            var spectrum = Array(repeating: 0.0, count: grid.sampleCount)
            spectrum[69] = 15 * rgb.x  // 610 nm
            spectrum[45] = 9 * rgb.y   // 530 nm
            spectrum[46] = 15 * rgb.y  // 533⅓ nm
            spectrum[18] = 9 * rgb.z   // 440 nm
            spectrum[19] = 15 * rgb.z  // 443⅓ nm
            return try CIE1931.reading(spectrum: spectrum, grid: grid, slitFunctionID: slit)
        }
        let standard = try fine.map { reading in
            try CIE1931.reading(spectrum: stride(from: 0, to: grid.sampleCount, by: 3).map { reading.spectrum[$0] })
        }
        // Use a full-rank detector response based on the reference with a fixed XYZ scale error.
        let raw = fine.map {
            NativeMeterReading(x: $0.x / 1.04, y: $0.y / 1.02, z: $0.z / 0.99,
                               spectrum: [], minimumChromaticityLuminance: 0)
        }
        func chart(_ readings: [NativeMeterReading], spectral: Bool, id: String = NativePatchProtocol.identifier) throws -> String {
            try NativeCorrelationChart.ti3(readings: readings,
                    meter: spectral ? "X-Rite i1Pro3 Plus" : "i1Display Pro", serial: nil, display: "Fixture",
                    displayUUID: "display", presetID: "preset", spectral: spectral, patchProtocolID: id)
        }

        let referenceText = try chart(fine, spectral: true)
        let table = try CGATSTable(text: referenceText, signatures: ["CTI3"], context: "Reference chart")
        XCTAssertEqual(table.metadata["SPECTRAL_BANDS"], "106")
        XCTAssertEqual(table.metadata["SPECTRAL_START_NM"], "380")
        XCTAssertEqual(table.metadata["SPECTRAL_END_NM"], "730")
        XCTAssertEqual(table.fields.count, 115)
        let correctionColumn = try XCTUnwrap(table.fields.firstIndex(of: "SLIT_CORRECTION_APPLIED"))
        XCTAssertEqual(table.samples[correctionColumn], "YES")
        let greenColumn = try XCTUnwrap(table.fields.firstIndex(of: "SPEC_533"))
        XCTAssertEqual(Double(table.samples[greenColumn]), 15)
        let reference = try MonitorMeasurements(text: referenceText)
        let colorimeter = try MonitorMeasurements(text: chart(raw, spectral: false))
        let fit = try MonitorCorrelation(reference: reference, colorimeter: colorimeter)
        XCTAssertEqual(fit.fitPatchCount, 21)
        let document = try CorrectionDocument(text: fit.ccmx(name: "Fine", display: "Fixture", technology: "LCD",
                                                             refresh: "n", reference: reference, colorimeter: colorimeter))
        XCTAssertEqual(document.referenceSpectralGrid, .fine)
        XCTAssertEqual(document.referenceSlitFunctionID, slit)
        XCTAssertEqual(document.referencePatchProtocolID, NativePatchProtocol.identifier)
        let xdr = DirectPatchProtocol.automatic(displayName: "Studio Display XDR")
        let spectrum = try MonitorMeasurements(text: chart(fine, spectral: true, id: xdr.id))
        let detector = try MonitorMeasurements(text: chart(raw, spectral: false, id: xdr.id))
        let paired = try MonitorCorrelation(reference: spectrum, colorimeter: detector)
        let matrix = try paired.ccmx(name: "XDR", display: "Fixture", technology: "LCD",
                                     refresh: "n", reference: spectrum, colorimeter: detector)
        XCTAssertEqual(try CorrectionDocument(text: matrix).referencePatchProtocolID, "L25_BLACK_5000MS")
        XCTAssertThrowsError(try MonitorCorrelation(reference: spectrum, colorimeter: colorimeter))
        let fast = try MonitorMeasurements(text: chart(raw, spectral: false, id: "L25_BLACK_300MS"))
        XCTAssertThrowsError(try MonitorCorrelation(reference: spectrum, colorimeter: fast))
        XCTAssertThrowsError(try chart(raw, spectral: false, id: "UNKNOWN"))
        let corrected = try document.correctedReading(raw[0])
        XCTAssertEqual(corrected.x, fine[0].x, accuracy: 1e-10)
        XCTAssertEqual(corrected.y, fine[0].y, accuracy: 1e-10)
        XCTAssertEqual(corrected.z, fine[0].z, accuracy: 1e-10)

        let coarseReference = try MonitorMeasurements(text: chart(standard, spectral: true))
        XCTAssertNotEqual(try MonitorCorrelation(reference: coarseReference, colorimeter: colorimeter).matrix, fit.matrix)

        let rawChart = try chart(raw, spectral: false)
        let patchTag = "\(NativePatchProtocol.chartKeyword) \"\(NativePatchProtocol.identifier)\""
        let mismatched = try MonitorMeasurements(text: rawChart.replacingOccurrences(of: patchTag,
                                                    with: "\(NativePatchProtocol.chartKeyword) \"LEGACY_DESKTOP\""))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: mismatched))
        let untagged = try MonitorMeasurements(text: rawChart.replacingOccurrences(of: patchTag + "\n", with: ""))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: untagged))
        let untaggedReference = try MonitorMeasurements(text: referenceText.replacingOccurrences(of: patchTag + "\n", with: ""))
        XCTAssertNoThrow(try MonitorCorrelation(reference: untaggedReference, colorimeter: untagged))

        var mixed = fine
        let example = fine[0]
        mixed[0] = NativeMeterReading(x: 0, y: 0, z: 0, spectrum: Array(repeating: 0, count: grid.sampleCount),
                                      spectralGrid: grid, minimumChromaticityLuminance: example.minimumChromaticityLuminance,
                                      slitFunctionID: slit, slitCorrectionApplied: false)
        let partiallyCorrected = try CGATSTable(text: chart(mixed, spectral: true), signatures: ["CTI3"], context: "Reference chart")
        XCTAssertEqual(partiallyCorrected.samples[correctionColumn], "NO")

        mixed[0] = standard[0]
        XCTAssertThrowsError(try chart(mixed, spectral: true))
        mixed[0] = try CIE1931.reading(spectrum: fine[0].spectrum, grid: .fine)
        XCTAssertThrowsError(try chart(mixed, spectral: true))
    }

    private func table(_ rows: [(Double, Double, Double, SIMD3<Double>)], reference: Bool, whiteY: Double?) -> String {
        let scale = whiteY.map { 100 / $0 } ?? 1
        let body = rows.map { r, g, b, xyz in
            "\(r) \(g) \(b) \(xyz.x * scale) \(xyz.y * scale) \(xyz.z * scale)"
        }.joined(separator: "\n")
        return """
        CTI3
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB_XYZ"
        TARGET_INSTRUMENT "\(reference ? "X-Rite i1 Pro 3" : "i1Display Pro")"
        NORMALIZED_TO_Y_100 "\(whiteY == nil ? "NO" : "YES")"
        \(whiteY.map { "LUMINANCE_XYZ_CDM2 \"0 \($0) 0\"" } ?? "")
        DISPLAY_TYPE_BASE_ID "1"
        NUMBER_OF_FIELDS 6
        BEGIN_DATA_FORMAT
        RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS \(rows.count)
        BEGIN_DATA
        \(body)
        END_DATA
        """
    }
}

extension MonitorCorrelationTests {
    func testAbsoluteWhiteValidationHonorsTheSelectedObserver() {
        for invalid in ["-1 .3 .3", "1 -.1 .2", "1 .8 .7", "1 .3 0"] {
            XCTAssertNil(WhiteReading(output: "Result is Yxy: " + invalid), invalid)
        }
        XCTAssertNotNil(WhiteReading(output: "Result is Yxy: 0 0 0"))
        XCTAssertNotNil(WhiteReading(output: "Result is Yxy: 1 -.1 .2", observer: "custom.cmf"))
    }

    func testMonitorImportAcceptsOneTrailingCalibrationTable() throws {
        let rows = [(100.0, 0.0, 0.0, SIMD3<Double>(10, 2, 1)),
                    (0.0, 100.0, 0.0, SIMD3<Double>(1, 15, 2)),
                    (0.0, 0.0, 100.0, SIMD3<Double>(1, 2, 20))]
        let primary = table(rows, reference: true, whiteY: nil)
        XCTAssertNoThrow(try MonitorMeasurements(text: primary))
        let tail = """
        CAL
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB"
        NUMBER_OF_FIELDS 4
        BEGIN_DATA_FORMAT
        RGB_I RGB_R RGB_G RGB_B
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        0 0 0 0
        1 1 1 1
        END_DATA
        """
        XCTAssertNoThrow(try MonitorMeasurements(text: primary + "\n" + tail))
        XCTAssertThrowsError(try MonitorMeasurements(text: primary + "\n" + tail + "\n" + tail))
        for invalid in ["0.5 1 1 1", "0 1 1 1", "1 1 inf 1"] {
            XCTAssertThrowsError(try MonitorMeasurements(text: primary + "\n" + tail.replacingOccurrences(of: "1 1 1 1", with: invalid)))
        }
    }

    func testStripMeasurementsRequireUniqueIDsAndFiniteXYZ() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ti3")
        defer { try? FileManager.default.removeItem(at: file) }
        let content = """
        CTI3
        NUMBER_OF_FIELDS 4
        BEGIN_DATA_FORMAT
        SAMPLE_ID XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        1 0 1 2
        2 0 2 3
        END_DATA
        """
        for invalid in ["1 0 2 3", "0 0 2 3", "2 missing 2 3", "2 0 NaN 3", "2 0 2 inf"] {
            try content.replacingOccurrences(of: "2 0 2 3", with: invalid).write(to: file, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try PrintedStripChart.measuredPatchCount(at: file), invalid)
        }
    }

    func testIndependentWhiteCheckRejectsBrightnessChangeAtTheSameChromaticity() throws {
        let first = NativeMeterReading(x: 95, y: 100, z: 109, spectrum: [], minimumChromaticityLuminance: 0.2)
        let later = NativeMeterReading(x: 47.5, y: 50, z: 54.5, spectrum: [], minimumChromaticityLuminance: 0.2)
        let chart = Array(repeating: first, count: NativeCorrelationChart.patches.count)
        let check = try NativeCorrelationChart.compareWhite(chart: chart, spot: Array(repeating: later, count: 3))
        for (scale, agrees) in [(1.029, true), (1.031, false)] {
            let spot = NativeMeterReading(x: 95 / scale, y: 100 / scale, z: 109 / scale, spectrum: [], minimumChromaticityLuminance: 0.2)
            XCTAssertEqual(try NativeCorrelationChart.compareWhite(chart: chart, spot: Array(repeating: spot, count: 3)).agrees, agrees)
        }
        let legacy = try JSONDecoder().decode(NativeCorrelationChart.WhiteComparison.self,
                                               from: Data(#"{"chromaticityDifference":0}"#.utf8))
        XCTAssertNil(legacy.relativeLuminanceDifference)
        XCTAssertFalse(legacy.agrees)
        XCTAssertFalse(check.agrees)
        XCTAssertEqual(check.relativeLuminanceDifference, 1)
        XCTAssertEqual(check.chromaticityDifference, 0, accuracy: 1e-12)
    }
}

extension MonitorCorrelationTests {
    func testImportedWhiteRepeatabilityAndUpperRange() throws {
        func chart(_ whites: [SIMD3<Double>], reference: Bool) throws -> MonitorMeasurements {
            let primaries = [(100.0, 0.0, 0.0, SIMD3<Double>(40, 20, 2)),
                             (0.0, 100.0, 0.0, SIMD3<Double>(35, 72, 12)),
                             (0.0, 0.0, 100.0, SIMD3<Double>(20, 8, 95))]
            let samples = primaries + whites.map { (100.0, 100.0, 100.0, $0) }
            return try MonitorMeasurements(text: table(samples, reference: reference, whiteY: nil))
        }
        let white = SIMD3<Double>(95, 100, 109)
        let opposing = [white + SIMD3(3, 0, -3), white - SIMD3(3, 0, -3)]
        let reference = try chart([white, white], reference: true)
        let meter = try chart([white, white], reference: false)
        XCTAssertNoThrow(try MonitorCorrelation(reference: reference, colorimeter: meter))
        XCTAssertThrowsError(try MonitorCorrelation(reference: chart(opposing, reference: true), colorimeter: meter))
        XCTAssertThrowsError(try MonitorCorrelation(reference: reference, colorimeter: chart(opposing, reference: false)))
        XCTAssertThrowsError(try MonitorCorrelation(reference: chart([51 * white], reference: true), colorimeter: meter))
    }
}
