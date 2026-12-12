import AppKit
import ColorSync
import XCTest
@testable import ArgyllCore
@testable import ArgyllStudio

final class NativeTransferTableTests: XCTestCase {
    private func profile(tag: Data?) throws -> Data {
        let base = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData())
        let source = try XCTUnwrap(ColorSyncProfileCreate(base, nil)?.takeRetainedValue())
        let copy = try XCTUnwrap(ColorSyncProfileCreateMutableCopy(source)?.takeRetainedValue())
        if let tag { ColorSyncProfileSetTag(copy, "vcgt" as CFString, tag as CFData) }
        return try XCTUnwrap(ColorSyncProfileCopyData(copy, nil)?.takeRetainedValue() as Data?)
    }

    // Type 1 vcgt stores gamma, minimum and maximum as 16.16 numbers for R, G and B.
    private func formula(_ values: [Double]) -> Data {
        var tag = Data([0x76, 0x63, 0x67, 0x74, 0, 0, 0, 0, 0, 0, 0, 1])
        for value in values {
            withUnsafeBytes(of: UInt32(value * 65536).bigEndian) { tag.append(contentsOf: $0) }
        }
        return tag
    }

    @MainActor
    func testFactoryXDRIdentityFormulaAndTemporarySampledCurve() throws {
        let data = try profile(tag: formula([1,0,1, 1,0,1, 1,0,1]))
        for count in [256, 1024] {
            let decoded = try XCTUnwrap(NativeProfileAssignment.transferTable(in: data, formulaSampleCount: count))
            XCTAssertEqual(decoded.channels, try MonitorGammaTable.identity(count: count).channels)
            let dimmed = try decoded.scaled(by: 0.8)
            let trial = try NativeMonitorProfile.replacingCalibration(in: data, with: dimmed)
            let sampled = try XCTUnwrap(NativeProfileAssignment.transferTable(in: trial, formulaSampleCount: 17))
            XCTAssertEqual(sampled.count, count)
            XCTAssertTrue(sampled.matches(dimmed, tolerance: 0.0001))
        }
    }

    @MainActor
    func testNonlinearICCPreflightUsesTheSelectedDisplayGrid() throws {
        let data = try profile(tag: formula([0.5,0,1, 2,0,1, 1,0,1]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".icc")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        for count in [256, 512, 1024, 4096] {
            let (_, embedded) = try NativeProfileAssignment.validatedProfile(at: url, calibrated: true, formulaSampleCount: count)
            let table = try XCTUnwrap(embedded)
            XCTAssertEqual(table.count, count)
            XCTAssertEqual(table.channels[0][1], sqrt(1 / Float(count - 1)), accuracy: 0.000001)
            XCTAssertEqual(table.channels[1][count - 2], pow(Float(count - 2) / Float(count - 1), 2), accuracy: 0.000001)
        }
    }

    @MainActor
    func testOnlyFormulaProfilesConsultTheDisplayGrid() throws {
        let data = try profile(tag: formula([1,0,1, 1,0,1, 1,0,1]))
        let sampled = try NativeMonitorProfile.replacingCalibration(in: data, with: .identity(count: 256))
        func unavailable() throws -> Int { throw ArgumentError.invalid("No display table available") }
        XCTAssertEqual(try NativeProfileAssignment.transferTable(in: sampled, formulaSampleCount: unavailable())?.count, 256)
        XCTAssertNil(try NativeProfileAssignment.transferTable(in: profile(tag: nil), formulaSampleCount: unavailable()))
        XCTAssertThrowsError(try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: unavailable()))
    }

    @MainActor
    func testSeparateRGBFormulaRangesAndExponents() throws {
        let data = try profile(tag: formula([2,0.125,0.875, 0.5,0,1, 1,0.25,0.75]))
        let table = try XCTUnwrap(NativeProfileAssignment.transferTable(in: data, formulaSampleCount: 5))
        XCTAssertEqual(table.channels[0][0], 0.125, accuracy: 0.00001)
        XCTAssertEqual(table.channels[0][2], 0.3125, accuracy: 0.00001)
        XCTAssertEqual(table.channels[0][4], 0.875, accuracy: 0.00001)
        XCTAssertEqual(table.channels[1][1], 0.5, accuracy: 0.00001)
        XCTAssertEqual(table.channels[2][1], 0.375, accuracy: 0.00001)
    }

    @MainActor
    func testMissingAndMalformedCalibrationRemainDistinct() throws {
        XCTAssertNil(try NativeProfileAssignment.transferTable(in: profile(tag: nil), formulaSampleCount: 0))
        for tag in [formula([0,0,1, 1,0,1, 1,0,1]), formula([1,0.75,0.25, 1,0,1, 1,0,1]),
                    formula([1,0,1.5, 1,0,1, 1,0,1]), formula([1,0,1])] {
            let data = try profile(tag: tag)
            XCTAssertThrowsError(try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: 256))
        }
        let data = try profile(tag: formula([1,0,1, 1,0,1, 1,0,1]))
        XCTAssertThrowsError(try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: 1))
    }

    @MainActor
    func testConnectedXDRBypassPreflightWithoutWritingDisplaySettings() throws {
        guard ProcessInfo.processInfo.environment["ARGYLL_TEST_XDR_PREFLIGHT"] == "1" else {
            throw XCTSkip("Set ARGYLL_TEST_XDR_PREFLIGHT=1 for a read-only check on a connected Studio Display XDR.")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.localizedName == "Studio Display XDR" })
        let id = NativeDisplayPatch.id(of: screen)
        let original = try NativeDisplayGamma.read(id)
        let profile = try XCTUnwrap(NativeProfileAssignment.activeProfile(id))
        let embedded = try XCTUnwrap(NativeProfileAssignment.transferTable(in: profile, formulaSampleCount: original.count))
        XCTAssertTrue(embedded.matches(original, tolerance: 0.0001))
        let bypass = try DirectCurveBypass.prepare(display: id, directory: FileManager.default.temporaryDirectory)
        let dimmed = try bypass.linear.scaled(by: 0.8)
        let trial = try NativeMonitorProfile.replacingCalibration(in: profile, with: dimmed)
        let decoded = try XCTUnwrap(NativeProfileAssignment.transferTable(in: trial, formulaSampleCount: original.count))
        XCTAssertTrue(decoded.matches(dimmed, tolerance: 0.0001))
        XCTAssertEqual(NativeProfileAssignment.activeProfile(id), profile)
        XCTAssertEqual(try NativeDisplayGamma.read(id).channels, original.channels)
    }
}
