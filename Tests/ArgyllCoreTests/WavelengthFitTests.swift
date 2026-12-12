import XCTest
@testable import ArgyllCore

final class WavelengthFitTests: XCTestCase {
    private let wavelengths = (0..<128).map { 350 + 3.25 * Double($0) }

    private func signal(shift: Double = 0, width: Double = 5.15, peak: Double = 11_600) -> [Double] {
        (0..<128).map { index in
            let x = (Double(index) - 76 - shift) / width
            return peak * exp(-0.5 * x * x)
        }
    }

    private func fit(_ measured: [Double]) throws -> WavelengthFit {
        let width = try I1Pro3Factory.validateReferenceWidth(measured, wavelengths: wavelengths,
                                                            nominal: 39.29, tolerance: 10)
        return try I1Pro3Factory.fitReference(measured, referenceSpectrum: signal(), width: width,
                                             wavelengths: wavelengths, maximumWavelengthError: 5)
    }

    func testRealTranslationsAreNotClampedOrRejectedByBrightness() throws {
        for peak in [11_360.0, 19_370] {
            for shift in [-0.40, -0.04, 0, 0.36, 0.40] {
                let result = try fit(signal(shift: shift, peak: peak))
                let accepted = try NativeI1Pro3Plus.validatedShift(Array(repeating: result, count: 3))
                XCTAssertEqual(accepted, shift, accuracy: 0.011)
                XCTAssertLessThan(result.normalizedRMS, 0.01)
            }
        }
    }

    func testDistortedSignalWithinWidthToleranceCannotPassByRepeating() throws {
        let normal = try fit(signal())
        let narrow = try fit(signal(width: 4.12, peak: 19_370))
        XCTAssertEqual(narrow.widthNM, 31.5, accuracy: 0.3)
        XCTAssertLessThan(narrow.normalizedRMS * narrow.normalizedRMS, 0.02)
        XCTAssertGreaterThan(narrow.normalizedRMS, 0.03)
        for group in [[narrow, narrow, narrow], [normal, narrow, normal], [normal, normal, narrow]] {
            XCTAssertThrowsError(try NativeI1Pro3Plus.validatedShift(group)) { error in
                XCTAssertTrue(error.localizedDescription.contains("reference shape"))
            }
        }
    }

    func testShapeLimitAndShiftAgreementAreIndependent() throws {
        func sample(_ rms: Double, _ shift: Double = 0.36) -> WavelengthFit {
            WavelengthFit(shift: shift, normalizedRMS: rms, peak: 12_000, widthNM: 39.3)
        }
        let good = sample(0.03)
        XCTAssertEqual(try NativeI1Pro3Plus.validatedShift([good, good, good]), 0.36)
        for rms in [(0.03 as Double).nextUp, 0.1128, -.infinity, .infinity, .nan, -0.01] {
            XCTAssertThrowsError(try NativeI1Pro3Plus.validatedShift([good, sample(rms), good]))
        }
        XCTAssertThrowsError(try NativeI1Pro3Plus.validatedShift([good, sample(0.001, -0.04), good]))
        XCTAssertThrowsError(try NativeI1Pro3Plus.validatedShift([good, good]))
    }

    func testMalformedReferenceCannotYieldUsableFit() {
        for reference in [[], [0], Array(signal().dropLast()), Array(repeating: 0, count: 128),
                          Array(repeating: .nan, count: 128), signal(shift: -75)] {
            XCTAssertThrowsError(try I1Pro3Factory.fitReference(signal(), referenceSpectrum: reference,
                                                               width: 39, wavelengths: wavelengths, maximumWavelengthError: 5))
        }
    }

    func testChecksumValidFactoryRejectsInvalidReferenceCoefficients() throws {
        // A synthetic revision-1 record with just the fields required at connection.
        let base = 32
        var bytes = [UInt8](repeating: 0, count: 16_384)
        func write(_ index: Int, _ bits: UInt32) {
            withUnsafeBytes(of: bits.bigEndian) { bytes.replaceSubrange(index..<(index + 4), with: $0) }
        }
        func checksum(_ data: [UInt8]) -> UInt32 {
            var crc = UInt32.max
            for byte in data {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0x82f63b78 : 0) }
            }
            return ~crc
        }
        write(4, 1)
        bytes[17] = UInt8(base)
        write(0, checksum(Array(bytes[4..<24])))
        write(base + 0x2b0, 0x20)
        write(base + 0x2c0, 0x30)
        write(base + 0x288, 60_000)
        write(base + 0x284, Float(0.1).bitPattern)
        write(base + 0x4f0, Float(5).bitPattern)
        write(base + 0x4f4, Float(39).bitPattern)
        write(base + 0x4f8, Float(10).bitPattern)
        for i in 0..<36 { write(base + 0x13c + i * 4, Float(1).bitPattern) }
        for i in 0..<128 {
            for offset in [0xf24, 0x1124] { write(base + offset + i * 4, Float(wavelengths[i]).bitPattern) }
        }
        func reference(_ bins: [Int], strength: UInt16 = 11_600) {
            bytes.replaceSubrange(base + 0x2f0..<base + 0x3f0, with: repeatElement(UInt8(0), count: 256))
            for bin in bins {
                let index = base + 0x2f0 + 2 * bin
                withUnsafeBytes(of: strength.bigEndian) { bytes.replaceSubrange(index..<(index + 2), with: $0) }
            }
        }
        reference([75, 76, 77])
        func record() -> Data {
            let block = bytes[base + 4..<base + 0x298] + bytes[base + 0x2b0..<base + 0x2c50]
            write(base, checksum(Array(block)))
            return Data(bytes)
        }
        XCTAssertNoThrow(try I1Pro3Factory(data: record()))
        let valid = bytes
        for bins in [[], [76], [75, 76], [1, 2, 3], [124, 125, 126], [75, 76, 77]] {
            reference(bins, strength: bins == [75, 76, 77] ? 500 : 11_600)
            XCTAssertThrowsError(try I1Pro3Factory(data: record())) { error in
                guard case TileCalibrationError.configuration = error else { return XCTFail("Expected a factory error") }
                XCTAssertTrue(error.localizedDescription.contains("factory wavelength reference"))
                XCTAssertFalse(error.localizedDescription.contains("Reseat"))
            }
        }
        reference([2, 76, 125], strength: 501)
        let factory = try I1Pro3Factory(data: record())
        XCTAssertThrowsError(try factory.wavelengthFit(measured: Array(repeating: 0, count: 128))) { error in
            guard case TileCalibrationError.reference = error else { return XCTFail("Expected a weak measured signal") }
        }
        let malformed: [(Int, Float)] = [(0x4f4, .nan), (0x4f4, 0), (0x4f8, .infinity), (0x4f8, -1),
                                         (0xf24, .nan), (0xf28, 350), (0x1124, -.infinity)]
        for (offset, value) in malformed {
            bytes = valid
            write(base + offset, value.bitPattern)
            XCTAssertThrowsError(try I1Pro3Factory(data: record())) { failure in
                XCTAssertTrue(failure.localizedDescription.contains("optical coefficients"))
            }
        }
    }

    func testSixStepsAreInclusiveAcrossSearchGrid() throws {
        let grid = Array(stride(from: -3.2, through: 3.2, by: 0.02))
        for i in 0..<(grid.count - 6) {
            let median = grid[i+3]
            XCTAssertEqual(try NativeI1Pro3Plus.stableWavelengthShift([grid[i+6], grid[i], median]), median)
            if i + 7 < grid.count {
                XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([median, grid[i], grid[i+7]]))
            }
        }
        for value in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try NativeI1Pro3Plus.stableWavelengthShift([0, value, 0]))
        }
    }

    func testTileAttemptsSaveDistinctFilesAndRawPayload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let packet = Data([0, 1, 0xff, 4, 0])
        for accepted in [false, true] {
            var trace = TileCalibrationTrace(serial: 42, sensor: 5, secondsPerTick: 0.000015,
                                             reference: signal(), linearity: [0, 1, 0, 0],
                                             reflectiveWavelengths: wavelengths, emissiveWavelengths: wavelengths,
                                             nominalWidth: accepted ? 39 : .nan, widthTolerance: 10, maximumWavelengthError: 5)
            trace.bursts = [.init(ticks: 6545, count: 1, led: true, frames: packet)]
            if accepted { trace.acceptedShift = -0.04 }
            else { trace.failure = "Rejected" }
            try trace.save(in: directory)
            let url = directory.appendingPathComponent("tile-calibration-\(trace.calibrationID.uuidString).json")
            let data = try Data(contentsOf: url)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["calibrationID"] as? String, trace.calibrationID.uuidString)
            if !accepted { XCTAssertEqual(object["nominalWidth"] as? String, "NaN") }
            XCTAssertEqual(object["failure"] as? String, trace.failure)
            XCTAssertEqual(object["acceptedShift"] as? Double, trace.acceptedShift)
            let bursts = try XCTUnwrap(object["bursts"] as? [[String: Any]])
            let encoded = try XCTUnwrap(bursts.first?["frames"] as? String)
            XCTAssertEqual(Data(base64Encoded: encoded), packet)
            XCTAssertThrowsError(try trace.save(in: url)) { error in
                guard case TileCalibrationError.storage = error else { return XCTFail("Expected storage error") }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }
}
