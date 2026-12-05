import XCTest
@testable import ArgyllCore

final class NativeMeterTests: XCTestCase {
    func testWavelengthCalibrationRequiresThreeConsistentReferences() throws {
        XCTAssertEqual(try NativeI1Pro3Plus.stableWavelengthShift([-0.02, -0.06, -0.04]), -0.04, accuracy: 1e-12)
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04, 0.46]))
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04, .nan]))
        XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([-0.04, -0.04]))
    }

    func testUSBColorimeterSerialComesFromTheConnectedUnit() {
        var reply = [UInt8](repeating: 0, count: 64)
        let serial = Array("CB123456".utf8)
        reply.replaceSubrange(16..<(16 + serial.count), with: serial)
        XCTAssertEqual(NativeI1DisplayPro.serialNumber(in: reply), "CB123456")
        let dotted = Array("MODEL.1234.AB.005678".utf8)
        reply.replaceSubrange(16..<(16 + dotted.count), with: dotted)
        XCTAssertEqual(NativeI1DisplayPro.serialNumber(in: reply), "MODEL.1234.AB.005678")
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: Array(repeating: 0x2e, count: 64)))
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: Array(repeating: 0x30, count: 64)))
        XCTAssertNil(NativeI1DisplayPro.serialNumber(in: [0, 8]))
    }
    func testCIEObserverConvertsEqualEnergySpectrumToAbsoluteXYZ() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: 1, count: 36))
        XCTAssertEqual(reading.y, 72.98, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityX), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityY), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(reading.spectrum.count, 36)
    }

    func testAmbientIrradianceIsReportedAsIlluminanceAndDarknessHasNoColour() throws {
        let spectrum = Array(repeating: 1.0, count: NativeSpectralGrid.standard.sampleCount)
        let reading = try NativeAmbientReading(spectrum: spectrum)
        XCTAssertEqual(reading.illuminanceLux, 72.98, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(reading.chromaticityX), 1.0 / 3, accuracy: 0.0001)
        XCTAssertNotNil(reading.colourTemperatureKelvin)
        XCTAssertEqual(reading.spectralIrradiance, spectrum)

        let dark = try NativeAmbientReading(spectrum: spectrum.map { _ in 0 })
        XCTAssertEqual(dark.illuminanceLux, 0)
        XCTAssertNil(dark.chromaticityX)
        XCTAssertNil(dark.colourTemperatureKelvin)
    }

    func testAmbientFactoryFactorsScaleEachSpectralBand() throws {
        let radiance = Array(repeating: 2.0, count: NativeSpectralGrid.standard.sampleCount)
        let factors = radiance.indices.map { Double($0 + 1) }
        let corrected = try I1Pro3Factory.ambientGains(radianceGains: radiance, factors: factors)
        XCTAssertEqual(corrected, factors.map { 2 * $0 })
        XCTAssertThrowsError(try I1Pro3Factory.ambientGains(radianceGains: radiance, factors: [1]))
        XCTAssertThrowsError(try I1Pro3Factory.ambientGains(radianceGains: radiance, factors: [0] + factors.dropFirst()))
    }

    func testWeakNonzeroAmbientReadingKeepsLuxAndOmitsColour() throws {
        let spectrum = Array(repeating: 0.0001, count: NativeSpectralGrid.standard.sampleCount)
        let reading = try NativeAmbientReading(spectrum: spectrum)
        XCTAssertEqual(reading.illuminanceLux, 0.007298, accuracy: 0.000001)
        XCTAssertTrue(reading.isBelowColourReportingFloor)
        XCTAssertNil(reading.chromaticityX)
        XCTAssertNil(reading.chromaticityY)
        XCTAssertNil(reading.colourTemperatureKelvin)
        XCTAssertEqual(reading.spectralIrradiance, spectrum)

        let data = try JSONEncoder().encode(reading)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(record["illuminanceLux"] as? Double), reading.illuminanceLux, accuracy: 1e-12)
        XCTAssertNil(record["chromaticityX"])
        XCTAssertNil(record["chromaticityY"])
        XCTAssertNil(record["colourTemperatureKelvin"])

        let aboveFloor = try NativeAmbientReading(spectrum: spectrum.map { $0 * 150 })
        XCTAssertFalse(aboveFloor.isBelowColourReportingFloor)
        XCTAssertNotNil(aboveFloor.chromaticityX)
        XCTAssertNotNil(aboveFloor.chromaticityY)
        XCTAssertNotNil(aboveFloor.colourTemperatureKelvin)
    }

    func testReflectivePacketsUseTheVisibleExposureAndRejectTruncatedFrames() throws {
        var bytes = [UInt8](repeating: 0, count: 2 * 564)
        for (packet, value) in [UInt8(40), 80].enumerated() {
            let base = packet * 564
            for cell in 0..<5 { bytes[base + 12 + 2 * cell] = 20 }
            bytes[base + 24] = value
            bytes[base + 25] = 1
            bytes[base + 278] = 77
            bytes[base + 296] = 150 // Second exposure's first active pixel.
        }
        let frames = try NativeI1Pro3Plus.decodeReflectiveBurst(Data(bytes), count: 2)
        XCTAssertEqual(frames.map { $0.visible.count }, [129, 129])
        XCTAssertEqual(frames.map { $0.visible[0] }, [20, 20])
        XCTAssertEqual(frames.map { $0.visible[1] }, [296, 336])
        XCTAssertEqual(frames.map { $0.visible[128] }, [77, 77])
        XCTAssertEqual(frames.map { $0.ultraviolet[1] }, [150, 150])
        XCTAssertThrowsError(try NativeI1Pro3Plus.decodeReflectiveBurst(Data(bytes.dropLast()), count: 2))
    }

    func testReflectiveApertureSeparatesStandardAndPolarizedCalibrationAndCapture() {
        for condition in ReflectiveCondition.allCases {
            for (sensor, onTile) in [(UInt8(1), false), (5, true), (2, false), (6, true)] {
                let aperture = ReflectiveAperture(sensor: sensor)
                XCTAssertEqual(aperture.accepts(condition, onTile: onTile), condition.usesPolarizer == (sensor == 2 || sensor == 6))
                XCTAssertFalse(aperture.accepts(condition, onTile: !onTile))
            }
            XCTAssertFalse(ReflectiveAperture(sensor: 0).accepts(condition, onTile: false))
        }
    }

    func testUnpolarizedConditionsSeparateFluorescenceFromBaseReflectance() throws {
        let count = ReflectiveSwatchReading.bandCount
        func flat(_ value: Double) -> [Double] { Array(repeating: value, count: count) }
        let model = I1Pro3ReflectanceModel(visibleWhite: flat(500), ultravioletWhite: flat(500),
            radianceGain: flat(1), reflectedUV: flat(0), fluorescenceShape: flat(1),
            legacyWeight: flat(0.001), daylightWeight: flat(0.002), cutoffWeight: flat(0.001))
        try model.validate()
        let tile = flat(1)
        let neutral = try model.spectrum(visible: flat(200), ultraviolet: flat(200), tile: tile, condition: .m2)
        XCTAssertEqual(neutral[8], 0.4, accuracy: 0.00001)
        let readings = try [ReflectiveCondition.m2, .m0, .m1].map {
            try model.spectrum(visible: flat(200), ultraviolet: flat(240), tile: tile, condition: $0)[8]
        }
        XCTAssertEqual(readings[0], 0.4, accuracy: 0.00001)
        XCTAssertEqual(readings[1], 0.44, accuracy: 0.00001)
        XCTAssertEqual(readings[2], 0.48, accuracy: 0.00001)
        XCTAssertThrowsError(try model.spectrum(visible: flat(200), ultraviolet: flat(240), tile: tile, condition: .m3))
    }

    func testReflectiveStabilityRejectsMovementBetweenColoursWithEqualAverageSignal() {
        let first = Array(repeating: 4000.0, count: 64) + Array(repeating: 1000.0, count: 64)
        let second = Array(repeating: 1000.0, count: 64) + Array(repeating: 4000.0, count: 64)
        XCTAssertEqual(first.reduce(0, +), second.reduce(0, +))

        let stationary = Array(repeating: first, count: 22)
        let moving = Array(repeating: first, count: 11) + Array(repeating: second, count: 11)
        XCTAssertTrue(NativeI1Pro3Plus.reflectiveFramesAreStable(stationary))
        XCTAssertFalse(NativeI1Pro3Plus.reflectiveFramesAreStable(moving))
        XCTAssertFalse(NativeI1Pro3Plus.reflectiveFramesAreStable(Array(repeating: first, count: 21) + [second]))
    }

    func testReflectiveStabilityAcceptsDarkNoiseAndRejectsBrightnessChanges() {
        let dark = (0..<128).map { $0.isMultiple(of: 2) ? 25.0 : -15.0 }
        XCTAssertTrue(NativeI1Pro3Plus.reflectiveFramesAreStable([dark, Array(dark.reversed())]))

        let dim = Array(repeating: 2000.0, count: 128)
        let bright = Array(repeating: 3000.0, count: 128)
        XCTAssertFalse(NativeI1Pro3Plus.reflectiveFramesAreStable([dim, bright]))
    }

    func testWhiteTileRatioProducesRelativeD50LabAndKeepsValuesAboveOne() throws {
        let count = ReflectiveSwatchReading.bandCount
        XCTAssertEqual(count, 36)
        let white = (0..<count).map { 100 + Double($0) }
        let tile = Array(repeating: 0.8, count: count)
        let spectrum = try ReflectiveSwatchReading.normalize(swatch: white.map { 0.625 * $0 }, white: white, tile: tile)
        let gray = try ReflectiveSwatchReading(spectrum: spectrum, condition: .m2)
        XCTAssertEqual(gray.relativeXYZ.x, 48.21, accuracy: 0.02)
        XCTAssertEqual(gray.relativeXYZ.y, 50, accuracy: 1e-10)
        XCTAssertEqual(gray.relativeXYZ.z, 41.26, accuracy: 0.02)
        XCTAssertEqual(gray.lab.x, 76.0693, accuracy: 0.0001)
        XCTAssertEqual(gray.lab.y, 0, accuracy: 1e-10)
        XCTAssertEqual(gray.lab.z, 0, accuracy: 1e-10)

        let overOne = try ReflectiveSwatchReading.normalize(swatch: white.map { 1.5 * $0 }, white: white, tile: tile)
        XCTAssertTrue(overOne.allSatisfy { abs($0 - 1.2) < 1e-10 })
        let dark = try ReflectiveSwatchReading(spectrum: Array(repeating: 0, count: count), condition: .m3)
        XCTAssertEqual(dark.lab, .zero)
        XCTAssertThrowsError(try ReflectiveSwatchReading.normalize(swatch: white, white: [0] + white.dropFirst(), tile: tile))
    }

    func testFineGridPreservesTheCIEScaleAndRecordsItsSampling() throws {
        let standard = try CIE1931.reading(spectrum: Array(repeating: 1, count: NativeSpectralGrid.standard.sampleCount))
        let fine = try CIE1931.reading(spectrum: Array(repeating: 1, count: NativeSpectralGrid.fine.sampleCount), grid: .fine)
        XCTAssertEqual(fine.x, standard.x, accuracy: 1e-10)
        XCTAssertEqual(fine.y, standard.y, accuracy: 1e-10)
        XCTAssertEqual(fine.z, standard.z, accuracy: 1e-10)
        XCTAssertEqual(fine.spectrum.count, 106)
        XCTAssertEqual(fine.spectralGrid, .fine)
        XCTAssertEqual(WhiteReading(native: fine, instrument: "i1Pro 3 Plus").method, "Direct USB · 3.33 nm")
        let encoded = try JSONEncoder().encode(fine)
        XCTAssertEqual(try JSONDecoder().decode(NativeMeterReading.self, from: encoded).spectralGrid, .fine)
        let legacy = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        var untagged = try XCTUnwrap(legacy)
        untagged.removeValue(forKey: "spectralGrid")
        let legacyData = try JSONSerialization.data(withJSONObject: untagged)
        XCTAssertNil(try JSONDecoder().decode(NativeMeterReading.self, from: legacyData).spectralGrid)
    }

    func testObserverTableRequiresCompleteOrderedFiniteRows() throws {
        let rows = (360...830).map { "\($0),0.1,0.2,0.3" }
        XCTAssertEqual(try CIE1931.parseObserverTable(rows.joined(separator: "\r\n")).count, rows.count)
        XCTAssertThrowsError(try CIE1931.parseObserverTable(""))
        XCTAssertThrowsError(try CIE1931.parseObserverTable(rows.dropLast().joined(separator: "\n")))

        for badRow in ["532,0.1,0.2,0.3", "533.5,0.1,0.2,0.3", "533,0.1,nan,0.3",
                       "533,0.1,,0.3", "533,0.1,0.2,0.3,"] {
            var invalid = rows
            invalid[533 - 360] = badRow
            XCTAssertThrowsError(try CIE1931.parseObserverTable(invalid.joined(separator: "\n")), badRow)
        }
    }

    func testFineGridIntegratesPeakBetweenObserverSamples() throws {
        var spectrum = Array(repeating: 0.0, count: NativeSpectralGrid.fine.sampleCount)
        spectrum[46] = 1 // Peak at 533⅓ nm, with zeros at 530 and 536⅔ nm.
        let xyz = try CIE1931.tristimulus(spectrum: spectrum, grid: .fine)
        // Independent rational-arithmetic Simpson integration on 1/3 nm intervals.
        XCTAssertEqual(xyz.x, 0.46760255270203704, accuracy: 1e-12)
        XCTAssertEqual(xyz.y, 2.045123462244074, accuracy: 1e-12)
        XCTAssertEqual(xyz.z, 0.07687818698035186, accuracy: 1e-12)
    }

    func testTriangularBandsIntegrateCurvatureOnIrregularDetectorGrid() {
        let wavelengths = (0..<128).map { 350.0 + 3.5 * Double($0) + 0.2 * sin(Double($0)) }
        let detector = wavelengths.map { pow(($0 - 555) / 100, 2) }
        let count = NativeSpectralGrid.standard.sampleCount
        let spectra = I1Pro3Factory.reconstructSpectra(detector: detector, wavelengths: wavelengths,
            gains: Array(repeating: 1, count: count), strayLight: Array(repeating: 0, count: count * count),
            includeFine: true)
        for (grid, values) in [(NativeSpectralGrid.standard, spectra.standard), (.fine, spectra.fine)] {
            for (band, value) in values.enumerated() {
                let width = grid.spacingNanometers
                let center = grid.startNanometers + Double(band) * width
                // A normalized symmetric triangular kernel has variance width²/6.
                let expected = (pow(center - 555, 2) + width * width / 6) / 10000
                XCTAssertEqual(value, expected, accuracy: 1e-12)
            }
        }
    }

    func testTriangularBandsIntegrateAcrossChangingDetectorCubics() {
        // Alternating 3 and 4 nm gaps with a single detector peak at 532 nm.
        let wavelengths = (0..<128).map { Double(350 + 3 * $0 + $0 / 2) }
        var detector = Array(repeating: 0.0, count: wavelengths.count)
        detector[52] = 1
        let count = NativeSpectralGrid.standard.sampleCount
        let spectra = I1Pro3Factory.reconstructSpectra(detector: detector, wavelengths: wavelengths,
            gains: Array(repeating: 1, count: count), strayLight: Array(repeating: 0, count: count * count),
            includeFine: true)
        // Exact references from Boole’s rule in rational arithmetic on each quartic piece.
        XCTAssertEqual(spectra.standard[15], 694483.0 / 2310000, accuracy: 1e-12)
        XCTAssertEqual(spectra.fine[46], 33751.0 / 63000, accuracy: 1e-12)
    }

    func testFineGridReconstructsTheDetectorCurveAndUsesFactoryCorrections() {
        let wavelength = (0..<128).map { 351 + Double($0) * 3.5 }
        let standardCount = NativeSpectralGrid.standard.sampleCount
        let flat = Array(repeating: 2.0, count: wavelength.count)
        let gains = (0..<standardCount).map { 1 + Double($0) / 100 }
        var stray = Array(repeating: 0.0, count: standardCount * standardCount)
        for band in 0..<standardCount {
            stray[band * standardCount + (band + 1) % standardCount] = Double(band) / 1000
        }
        let calibrated = I1Pro3Factory.reconstructSpectra(detector: flat, wavelengths: wavelength,
                                                           gains: gains, strayLight: stray, includeFine: true)
        let standardIndex = 15
        let expectedStandard = (2 + 2 * Double(standardIndex) / 1000) * gains[standardIndex]
        XCTAssertEqual(calibrated.standard[standardIndex], expectedStandard, accuracy: 1e-10)
        let fineIndex = 46
        let coarsePosition = Double(fineIndex) / 3
        let expectedFine = (2 + 2 * coarsePosition / 1000) * (1 + coarsePosition / 100)
        XCTAssertEqual(calibrated.fine[fineIndex], expectedFine, accuracy: 1e-10)

        let peak = wavelength.map { exp(-pow(($0 - 533.3) / 4, 2)) }
        let unityGains = Array(repeating: 1.0, count: standardCount)
        let zeroStray = Array(repeating: 0.0, count: stray.count)
        let spectra = I1Pro3Factory.reconstructSpectra(detector: peak, wavelengths: wavelength,
                                                        gains: unityGains, strayLight: zeroStray, includeFine: true)
        let standardOnly = I1Pro3Factory.reconstructSpectra(detector: peak, wavelengths: wavelength,
                                                             gains: unityGains, strayLight: zeroStray, includeFine: false)
        XCTAssertEqual(spectra.standard, standardOnly.standard)
        XCTAssertTrue(standardOnly.fine.isEmpty)
        XCTAssertGreaterThan(spectra.fine[fineIndex], max(spectra.standard[15], spectra.standard[16]))
    }

    func testBelowRangeSpectrumRetainsSignedLuminanceAndWithholdsChromaticity() throws {
        let reading = try CIE1931.reading(spectrum: Array(repeating: -0.001, count: 36))
        XCTAssertEqual(reading.y, -0.07298, accuracy: 0.00005)
        XCTAssertNil(reading.chromaticityX)
        XCTAssertNil(reading.chromaticityY)
        let stored = WhiteReading(native: reading, instrument: "X-Rite i1Pro3 Plus")
        XCTAssertEqual(stored.chromaticityReliable, false)
        XCTAssertEqual(stored.luminance, reading.y)
        XCTAssertNil(stored.cct)
        let csv = WhiteReading.csv([stored])
        XCTAssertTrue(csv.contains(",cd/m²,,,,X-Rite i1Pro3 Plus,"))
    }

    func testOverRangeFlagUsesPhotometricYAndSurvivesStorageAndCSVExport() throws {
        let observer = try NativeObserver.resolve(CIEObserver.cie2015Two.rawValue)
        let meter = "X-Rite i1Pro3 Plus"
        let limit = NativeI1Pro3Plus.displayLuminanceRange.upperBound
        let high = NativeMeterReading(x: 3_800, y: 4_000, z: 4_400, spectrum: [], minimumChromaticityLuminance: 0.2,
                                      observer: observer.identity, standardXYZ: SIMD3(4_750, 5_001, 5_450))
        let atLimit = NativeMeterReading(x: 4_750, y: 5_000, z: 5_450, spectrum: [], minimumChromaticityLuminance: 0.2)
        let flagged = WhiteReading(native: high, instrument: meter, observer: observer, meterLuminanceMaximum: limit)
        let unflagged = WhiteReading(native: atLimit, instrument: meter, meterLuminanceMaximum: limit)
        let older = WhiteReading(native: high, instrument: meter, observer: observer)
        let restored = try JSONDecoder().decode([WhiteReading].self, from: JSONEncoder().encode([flagged, unflagged, older]))
        XCTAssertEqual(restored[0].luminance, 4_000)
        XCTAssertEqual(restored[0].isAboveMeterLuminanceRange, true)
        XCTAssertEqual(restored[1].isAboveMeterLuminanceRange, false)
        XCTAssertNil(restored[2].isAboveMeterLuminanceRange)
        let lines = WhiteReading.csv(restored).split(separator: "\n")
        XCTAssertEqual(lines.map { $0.split(separator: ",", omittingEmptySubsequences: false).last },
                       ["Over range", "Yes", "No", ""])
    }

    func testNativeWhiteReadoutUsesAbsoluteYAndCIEColorTemperature() throws {
        let whitePoints: [(x: Double, y: Double, kelvin: Double)] = [
            (0.31271, 0.32902, 6504), // CIE D65
            (0.44757, 0.40745, 2856)  // CIE illuminant A
        ]
        for point in whitePoints {
            for luminance in [1.0, 120.0] {
                let total = luminance / point.y
                let raw = NativeMeterReading(x: point.x * total, y: luminance, z: (1 - point.x - point.y) * total,
                                             spectrum: [], minimumChromaticityLuminance: 0)
                let reading = WhiteReading(native: raw, instrument: "Direct USB meter")
                XCTAssertEqual(reading.luminance, luminance)
                XCTAssertEqual(reading.luminanceUnit, "cd/m²")
                XCTAssertEqual(reading.x, point.x, accuracy: 1e-12)
                XCTAssertEqual(reading.y, point.y, accuracy: 1e-12)
                XCTAssertEqual(try XCTUnwrap(reading.cct), point.kelvin, accuracy: 2)
            }
        }
    }

    func testNativeReadoutWithholdsCCTForSaturatedColorAndChromaticityForInvalidXYZ() {
        let green = NativeMeterReading(x: 0.265, y: 0.690, z: 0.045,
                                       spectrum: [], minimumChromaticityLuminance: 0)
        let greenReading = WhiteReading(native: green, instrument: "Direct USB meter")
        XCTAssertEqual(greenReading.chromaticityReliable, true)
        XCTAssertNil(greenReading.cct)

        for xyz in [SIMD3<Double>(-0.01, 0.1, 0.1), SIMD3(0.1, 0, 0.1), SIMD3(.infinity, 1, 1)] {
            let raw = NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z,
                                         spectrum: [], minimumChromaticityLuminance: 0)
            let reading = WhiteReading(native: raw, instrument: "Direct USB meter")
            XCTAssertEqual(reading.chromaticityReliable, false)
            XCTAssertNil(reading.cct)
        }
    }

    func testInvalidCalibrationMemoryAndSpectrumAreRejected() {
        XCTAssertThrowsError(try I1Pro3Factory(data: Data(repeating: 0, count: 16_384)))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: [1, 2, 3]))
        XCTAssertThrowsError(try CIE1931.reading(spectrum: Array(repeating: .infinity, count: 36)))
    }
}
