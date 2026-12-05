import Foundation
import XCTest
@testable import ArgyllCore

final class NativeObserverTests: XCTestCase {
    func testChromaticityConversionsMatchTheAppleWhitePointExample() throws {
        let white = SIMD2(0.3144, 0.3302)
        let uv = try XCTUnwrap(Chromaticity.uv1960(x: white.x, y: white.y))
        let prime = try XCTUnwrap(Chromaticity.uvPrime(x: white.x, y: white.y))
        XCTAssertEqual(uv.x, 0.198560060629, accuracy: 1e-12)
        XCTAssertEqual(uv.y, 0.312807881773, accuracy: 1e-12)
        XCTAssertEqual(prime.y, 0.469211822660, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(Chromaticity.mcCamyCCT(x: white.x, y: white.y)), 6405.15781957, accuracy: 1e-7)
        XCTAssertEqual(Chromaticity.deltaUVPrime(white, white), 0)
        XCTAssertEqual(try XCTUnwrap(Chromaticity.deltaUVPrime(white, SIMD2(0.3127, 0.3290))),
                       hypot(prime.x - 0.1978300066428, prime.y - 0.4683199949388), accuracy: 1e-9)
        XCTAssertNil(Chromaticity.mcCamyCCT(x: 0.33, y: 0.1858))
    }

    func testPhysiologicalObserversKeepPhysicalYAndStandardProfileXYZ() throws {
        let two = try NativeObserver.resolve("2015_2")
        let ten = try NativeObserver.resolve("2015_10")
        XCTAssertEqual(try two.samples().count, 441)
        XCTAssertEqual(try two.samples()[165][1], 0.5280233)
        XCTAssertEqual(try ten.samples()[165][1], 0.6230892)
        let white = try XCTUnwrap(two.whiteChromaticity(.d65))
        XCTAssertEqual(white.x, 0.31345194, accuracy: 1e-7)
        XCTAssertEqual(white.y, 0.33080191, accuracy: 1e-7)

        var spectrum = Array(repeating: 0.02, count: 36)
        spectrum[7] = 5
        let baseline = try CIE1931.reading(spectrum: spectrum)
        let sample = try two.reweight(baseline)
        XCTAssertEqual(sample.observer, two.identity)
        XCTAssertNotEqual(sample.xyz, baseline.xyz)
        XCTAssertEqual(sample.photometricY, baseline.y)
        XCTAssertEqual(sample.standardXYZ, baseline.xyz)
        let ambient = try NativeAmbientReading(spectrum: spectrum, observer: two)
        XCTAssertEqual(ambient.illuminanceLux, baseline.y)
        XCTAssertEqual(ambient.chromaticityX, sample.chromaticityX)
        let swatch = try ReflectiveSwatchReading(spectrum: spectrum, condition: .m2, observer: ten)
        let conventional = try ReflectiveSwatchReading(spectrum: spectrum, condition: .m2)
        XCTAssertNotEqual(swatch.lab, conventional.lab)
        XCTAssertEqual(swatch.observer, ten.identity)
    }

    func testAppleSlotRequiresImportedSpectralCurvesAndUsesPublishedWhite() throws {
        XCTAssertThrowsError(try NativeObserver.resolve(ObserverFile.appleSelection))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Numerical fixture only. These are fictional sensitivities.
        let source = folder.appendingPathComponent("fixture.csv")
        try "380,-1,2,0.5\n467.5,0,2,0.5\n555,1,2,0.5\n642.5,2,2,0.5\n730,3,2,0.5\n".write(to: source, atomically: true, encoding: .utf8)
        let imported = try ObserverFile.importFile(source, directory: folder)
        let apple = try NativeObserver.resolve(ObserverFile.appleSelection, file: imported)
        XCTAssertEqual(apple.identity.sha256, imported.sha256)
        XCTAssertEqual(try apple.whiteChromaticity(.d65), SIMD2(0.3144, 0.3302))
        let expected = SIMD3(1.0, 2, 0.5) * (0.683 * 350)
        for grid in NativeSpectralGrid.allCases {
            let measured = try apple.tristimulus(spectrum: Array(repeating: 1, count: grid.sampleCount), grid: grid)
            for axis in 0..<3 { XCTAssertEqual(measured[axis], expected[axis], accuracy: 1e-10) }
        }
    }

    func testDirectUSBRejectsTruncatedObserverImports() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("truncated.csv")
        for wavelengths in [[650, 651, 652, 653], [390, 470, 550, 630, 710], [380, 460, 540, 620, 700]] {
            let rows = wavelengths.map { "\($0),3,2,1" }
            try rows.joined(separator: "\n").write(to: source, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try ObserverFile.importFile(source, directory: folder, directUSB: true)) {
                XCTAssertTrue($0.localizedDescription.contains("380–730 nm"))
            }
            let imported = try ObserverFile.importFile(source, directory: folder)
            XCTAssertThrowsError(try NativeObserver.resolve(ObserverFile.appleSelection, file: imported))
            XCTAssertThrowsError(try NativeObserver.resolve(ObserverFile.customSelection, file: imported))
        }
    }

    func testPlanckianTemperatureIsIndependentOfObserverTableSpacing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func observer(spacing: Int) throws -> NativeObserver {
            let file = folder.appendingPathComponent("fixture-\(spacing).csv")
            let rows = stride(from: 380, through: 730, by: spacing).map { wavelength in
                let fraction = Double(wavelength - 380) / 350
                return "\(wavelength),\(0.5 + 2 * fraction),1,\(2.5 - 2 * fraction)"
            }
            try rows.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            return try NativeObserver.resolve(ObserverFile.customSelection,
                file: ObserverFile.importFile(file, directory: folder, directUSB: true))
        }
        let fine = try observer(spacing: 1)
        let coarse = try observer(spacing: 70)
        let grid = NativeSpectralGrid.fine
        let kelvin = 6500.0
        let spectrum = (0..<grid.sampleCount).map { index in
            let wavelength = grid.startNanometers + Double(index) * grid.spacingNanometers
            return pow(560 / wavelength, 5) / expm1(1.4388e7 / (wavelength * kelvin))
        }
        let fineXYZ = try fine.tristimulus(spectrum: spectrum, grid: grid)
        let coarseXYZ = try coarse.tristimulus(spectrum: spectrum, grid: grid)
        for axis in 0..<3 {
            XCTAssertEqual(fineXYZ[axis], coarseXYZ[axis], accuracy: 1e-10)
        }
        let xy = try XCTUnwrap(Chromaticity.xy(fineXYZ))
        let fineCCT = try XCTUnwrap(fine.temperature(for: xy))
        let coarseCCT = try XCTUnwrap(coarse.temperature(for: xy))
        XCTAssertEqual(fineCCT, kelvin, accuracy: 1)
        XCTAssertEqual(coarseCCT, fineCCT, accuracy: 0.05)
    }

    func testAlternateCCMXUsesItsPhotometricFitForTheLowLightLimit() throws {
        let fixture = try correlationFixture(grid: .fine, gain: 2)
        let reference = try MonitorMeasurements(text: fixture.referenceText)
        let fit = try MonitorCorrelation(reference: reference, colorimeter: fixture.target)
        let matrix = try fit.ccmx(name: "Observer fixture", display: "Fixture", technology: "", refresh: "n",
                                  reference: reference, colorimeter: fixture.target)
        let correction = try CorrectionDocument(text: matrix)
        let observer = fixture.observer
        XCTAssertEqual(reference.nativeReferenceObserverID, observer.identity.id)
        XCTAssertEqual(correction.referenceObserverSHA256, observer.identity.sha256)
        XCTAssertFalse(correction.matchesNativeObserver(NativeObserver.standard.identity))
        XCTAssertThrowsError(try correction.correctedReading(fixture.raw[0]))
        let corrected = try correction.correctedReading(fixture.raw[0], observer: observer)
        XCTAssertEqual(corrected.observer, observer.identity)
        XCTAssertNil(corrected.standardXYZ)
        XCTAssertEqual(corrected.y, fixture.selected[0].y, accuracy: 1e-8)
        XCTAssertEqual(corrected.photometricY, fixture.raw[0].y / 2, accuracy: 1e-8)

        func darkRead(_ physicalY: Double) throws -> NativeMeterReading {
            let xyz = fixture.raw[0].xyz * (physicalY * 2 / fixture.raw[0].y)
            return try correction.correctedReading(colorimeterReading(xyz), observer: observer)
        }
        let belowRange = try darkRead(0.13)
        XCTAssertEqual(belowRange.photometricY, 0.13, accuracy: 1e-10)
        XCTAssertNil(belowRange.chromaticityX)
        XCTAssertNotNil(try darkRead(0.25).chromaticityX)

        let key = CorrectionDocument.photometricYKeyword
        let legacyMatrix = matrix.components(separatedBy: "\n").filter { !$0.contains(key) }.joined(separator: "\n")
        let legacy = try CorrectionDocument(text: legacyMatrix)
        XCTAssertThrowsError(try legacy.validateNativeObserver(observer.identity)) {
            XCTAssertTrue($0.localizedDescription.contains("paired .ti3 charts"))
        }
        XCTAssertThrowsError(try legacy.correctedReading(fixture.raw[0], observer: observer))
        let row = try XCTUnwrap(correction.metadata[key])
        XCTAssertThrowsError(try CorrectionDocument(text: matrix.replacingOccurrences(of: row, with: "NaN 0 0")))
    }

    func testAlternateCCMXValidatesErrorsWithinEachObserver() throws {
        let fixture = try correlationFixture(grid: .standard, gain: 1)
        let reference = try MonitorMeasurements(text: fixture.referenceText)
        let fit = try MonitorCorrelation(reference: reference, colorimeter: fixture.target)
        let luminance = try XCTUnwrap(fit.nearBlackLuminanceError)
        XCTAssertEqual(luminance.raw, 0, accuracy: 1e-10)
        XCTAssertEqual(luminance.corrected, 0, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(fit.nearBlackChromaticityError.raw), 0, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(fit.nearBlackChromaticityError.corrected), 0, accuracy: 1e-10)
        XCTAssertTrue(fit.validationCSV.contains("Corrected Y (cd/m²)"))
        XCTAssertTrue(fit.validationCSV.contains("Raw delta u'v' (CIE 1931)"))
        XCTAssertTrue(fit.validationCSV.contains("Corrected delta u'v' (\(fixture.observer.identity.name))"))

        let validation = try NativeCorrelationChart.validate(reference: fixture.selected, colorimeter: fixture.raw, using: fit)
        XCTAssertEqual(try XCTUnwrap(validation.white).rawError, 0, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(validation.white).correctedError, 0, accuracy: 1e-10)
        XCTAssertTrue(validation.csv.contains("Corrected Y (cd/m²)"))
        let white = try XCTUnwrap(validation.csv.split(separator: "\n").dropFirst().first)
        let whiteValues = white.split(separator: ",")
        for column in 3...5 {
            XCTAssertEqual(try XCTUnwrap(Double(whiteValues[column])), fixture.raw[0].y, accuracy: 1e-10)
        }

        let gridKey = NativeCorrelationChart.referenceGridKeyword
        let noDeclaredGrid = fixture.referenceText.components(separatedBy: "\n").filter { !$0.contains(gridKey) }.joined(separator: "\n")
        let limitedReference = try MonitorMeasurements(text: noDeclaredGrid)
        let limited = try MonitorCorrelation(reference: limitedReference, colorimeter: fixture.target)
        XCTAssertNil(limited.nearBlackChromaticityError.raw)
        XCTAssertEqual(try XCTUnwrap(limited.nearBlackChromaticityError.corrected), 0, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(limited.nearBlackLuminanceError).corrected, 0, accuracy: 1e-10)
    }

    private func colorimeterReading(_ xyz: SIMD3<Double>) -> NativeMeterReading {
        NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z, spectrum: [], minimumChromaticityLuminance: 0)
    }

    private func correlationFixture(grid: NativeSpectralGrid, gain: Double) throws -> (
        observer: NativeObserver, selected: [NativeMeterReading], raw: [NativeMeterReading],
        referenceText: String, target: MonitorMeasurements
    ) {
        let observer = try NativeObserver.resolve("2015_2")
        let spectra = try NativeCorrelationChart.patches.map { rgb in
            var values = Array(repeating: 0.0, count: grid.sampleCount)
            let stride = grid == .fine ? 3 : 1
            values[7 * stride] = rgb.z * 15
            values[16 * stride] = rgb.y * 15
            values[24 * stride] = rgb.x * 15
            return try CIE1931.reading(spectrum: values, grid: grid)
        }
        let reference = try spectra.map(observer.reweight)
        let raw = spectra.map { colorimeterReading($0.xyz * gain) }
        let referenceText = try NativeCorrelationChart.ti3(readings: reference, meter: "i1Pro 3 Plus",
                        serial: nil, display: "Fixture", displayUUID: "display", presetID: "preset", spectral: true)
        let target = try MonitorMeasurements(text: NativeCorrelationChart.ti3(readings: raw, meter: "i1Display Pro",
                        serial: nil, display: "Fixture", displayUUID: "display", presetID: "preset", spectral: false))
        return (observer, reference, raw, referenceText, target)
    }
}
