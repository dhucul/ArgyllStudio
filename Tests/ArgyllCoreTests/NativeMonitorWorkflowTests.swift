import ColorSync
import CoreGraphics
import XCTest
import simd
@testable import ArgyllCore

final class NativeMonitorWorkflowTests: XCTestCase {
    private let primaries = simd_double3x3(columns: (
        SIMD3(41.24, 21.26, 1.93), SIMD3(35.76, 71.52, 11.92), SIMD3(18.05, 7.22, 95.05)
    ))

    private func measured(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        primaries * SIMD3(pow(rgb.x, 2.4), pow(rgb.y, 2.4), pow(rgb.z, 2.4))
    }

    func testNativeCalibrationInvertsMeasuredRampsAndLimitsWhiteHeadroom() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let target = MonitorCalibrationTarget(luminance: 80, whitePoint: .d65, tone: .gamma22)
        let plan = try response.calibration(to: target, count: 101)
        let end = SIMD3<Double>(plan.table.channels.map { Double($0[100]) })
        XCTAssertEqual(measured(end).y, 80, accuracy: 0.9)
        let middle = SIMD3<Double>(plan.table.channels.map { Double($0[50]) })
        XCTAssertEqual(measured(middle).y, 80 * pow(0.5, 2.2), accuracy: 0.6)
        XCTAssertLessThan(try XCTUnwrap(monitorChromaticityError(measured(end), plan.white)), 0.002)
        XCTAssertTrue(plan.table.channels.allSatisfy { zip($0, $0.dropFirst()).allSatisfy { $0 <= $1 } })
        let beyond = MonitorCalibrationTarget(luminance: 200, whitePoint: .d65, tone: .gamma24)
        let limited = try response.calibration(to: beyond, count: 101)
        XCTAssertTrue(limited.limitedByWhiteHeadroom)
        XCTAssertLessThanOrEqual(limited.white.y, 101)
    }

    func testGeneratedProfileLoadsInColorSyncAndCarriesItsCalibration() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let gamma = try MonitorGammaTable.identity(count: 256).scaled(by: 0.8)
        let bytes = try NativeMonitorProfile.make(name: "Métrique D65", display: response, calibration: gamma)
        XCTAssertNotNil(CGColorSpace(iccData: bytes as CFData))
        let colorSync = try XCTUnwrap(ColorSyncProfileCreate(bytes as CFData, nil)?.takeRetainedValue())
        let description = ColorSyncProfileCopyDescriptionString(colorSync)?.takeRetainedValue() as String?
        XCTAssertEqual(description, "Métrique D65")
        let pcs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericXYZ))
        let source = try XCTUnwrap(CGColorSpace(iccData: bytes as CFData))
        let white = try XCTUnwrap(CGColor(colorSpace: source, components: [1, 1, 1, 1]))
        let xyz = try XCTUnwrap(white.converted(to: pcs, intent: .relativeColorimetric, options: nil)?.components)
        XCTAssertEqual(xyz[0], 0.9642, accuracy: 0.01)
        XCTAssertEqual(xyz[1], 1, accuracy: 0.01)
        XCTAssertEqual(xyz[2], 0.8249, accuracy: 0.01)
        var count = 0
        let curveData = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(colorSync, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, 256)
        XCTAssertEqual(curveData.count, 3 * count * MemoryLayout<Float>.size)
        let red = curveData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: (count - 1) * MemoryLayout<Float>.size, as: Float.self) }
        XCTAssertEqual(red, 0.8, accuracy: 0.0001)
    }

    func testReplacementCalibrationPreservesProfileCharacterization() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let original = try NativeMonitorProfile.make(name: "Restore test", display: response, calibration: nil)
        let identity = try MonitorGammaTable.identity(count: 256)
        let first = try NativeMonitorProfile.replacingCalibration(in: original, with: identity)
        let second = try NativeMonitorProfile.replacingCalibration(in: first, with: try identity.scaled(by: 0.99))
        let source = try XCTUnwrap(ColorSyncProfileCreate(original as CFData, nil)?.takeRetainedValue())
        let changed = try XCTUnwrap(ColorSyncProfileCreate(second as CFData, nil)?.takeRetainedValue())
        func tag(_ profile: ColorSyncProfile, _ signature: String) -> Data? {
            ColorSyncProfileCopyTag(profile, signature as CFString)?.takeRetainedValue() as Data?
        }
        for signature in ["desc", "wtpt", "lumi", "chad", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC"] {
            XCTAssertEqual(tag(source, signature), tag(changed, signature))
        }
        var count = 0
        let embedded = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(changed, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, 256)
        XCTAssertEqual(embedded.count, 3 * count * MemoryLayout<Float>.size)
        let white = embedded.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: (count - 1) * MemoryLayout<Float>.size, as: Float.self)
        }
        XCTAssertEqual(white, 0.99, accuracy: 1.0 / 65535)
    }

    @MainActor
    func testShadowCorrectionMeasuresSixPercentAndKeepsTheRestOfTheTable() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        var active = base
        let result = try await MonitorShadowCalibration.refine(
            base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
            read: { self.shadowReading($0, table: active) },
            apply: { active = $0 }, progress: { _ in }
        )

        XCTAssertEqual(result.report.outcome, .applied)
        let corrected = try XCTUnwrap(result.table)
        XCTAssertEqual(active.channels, corrected.channels)
        XCTAssertLessThan(try XCTUnwrap(result.report.candidateError), 0.75 * (try XCTUnwrap(result.report.baselineError)))
        XCTAssertEqual(try XCTUnwrap(result.report.whiteShift), 0, accuracy: 1e-8)
        XCTAssertEqual(result.report.candidate.filter { $0.rgb == SIMD3(repeating: 0.06) }.count, 4)
        for level in [0.04, 0.08, 0.12, 0.18, 1.0] {
            XCTAssertTrue(result.report.baseline.contains { $0.rgb == SIMD3(repeating: level) })
            XCTAssertTrue(result.report.candidate.contains { $0.rgb == SIMD3(repeating: level) })
        }
        for (before, after) in zip(base.channels, corrected.channels) {
            XCTAssertTrue(zip(after, after.dropFirst()).allSatisfy { $0 <= $1 })
            for index in before.indices {
                let level = Double(index) / Double(before.count - 1)
                if level <= 0.04 || level >= 0.078 { XCTAssertEqual(before[index], after[index]) }
            }
        }

        let characterization = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        func profile(with table: MonitorGammaTable) throws -> ColorSyncProfile {
            let bytes = try NativeMonitorProfile.make(name: "Shadow test", display: characterization, calibration: table)
            return try XCTUnwrap(ColorSyncProfileCreate(bytes as CFData, nil)?.takeRetainedValue())
        }
        let baseProfile = try profile(with: base)
        let correctedProfile = try profile(with: corrected)
        for signature in ["wtpt", "lumi", "rTRC", "gTRC", "bTRC"] {
            let original = try XCTUnwrap(ColorSyncProfileCopyTag(baseProfile, signature as CFString)?.takeRetainedValue() as Data?)
            let revised = try XCTUnwrap(ColorSyncProfileCopyTag(correctedProfile, signature as CFString)?.takeRetainedValue() as Data?)
            XCTAssertEqual(original, revised)
        }
        var count = 0
        let embedded = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(correctedProfile, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, corrected.count)
        XCTAssertEqual(embedded.count, 3 * count * MemoryLayout<Float>.size)
        let shadowIndex = Int(0.06 * Double(count - 1))
        let green = embedded.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: (count + shadowIndex) * MemoryLayout<Float>.size, as: Float.self)
        }
        XCTAssertEqual(green, corrected.channels[1][shadowIndex], accuracy: 1.0 / 65535)
    }

    @MainActor
    func testShadowCorrectionRestoresBaseAfterNeighborOrWhiteDrift() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        for driftLevel in [0.08, 1] {
            var active = base
            let result = try await MonitorShadowCalibration.refine(
                base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
                read: { rgb in
                    let xyz = self.shadowReading(rgb, table: active)
                    return rgb == SIMD3(repeating: driftLevel) && active.channels != base.channels
                        ? xyz * SIMD3(0.93, 1, 0.92) : xyz
                },
                apply: { active = $0 }, progress: { _ in }
            )

            XCTAssertNil(result.table)
            XCTAssertEqual(active.channels, base.channels)
            XCTAssertEqual(result.report.outcome, driftLevel == 1 ? .whiteCheckFailed : .neighborCheckFailed)
            XCTAssertEqual(result.report.failedNeighbor, driftLevel == 1 ? nil : 0.08)
        }
    }

    @MainActor
    func testShadowCorrectionSkipsOutOfRangeGrayAndRestoresOnCancellation() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        var writes = 0
        let dark = try await MonitorShadowCalibration.refine(
            base: base, targetY: 0.15, minimumY: 0.2,
            read: { self.shadowReading($0, table: base) * 0.5 },
            apply: { _ in writes += 1 }, progress: { _ in }
        )
        XCTAssertEqual(dark.report.outcome, .belowMeterRange)
        XCTAssertNil(dark.report.baselineError)
        XCTAssertEqual(writes, 0)

        var active = base
        do {
            _ = try await MonitorShadowCalibration.refine(
                base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
                read: {
                    guard active.channels == base.channels else { throw CancellationError() }
                    return self.shadowReading($0, table: active)
                },
                apply: { active = $0; writes += 1 }, progress: { _ in }
            )
            XCTFail("Expected the interrupted measurement to throw")
        } catch is CancellationError {
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(active.channels, base.channels)
        }
    }

    private func shadowReading(_ rgb: SIMD3<Double>, table: MonitorGammaTable) -> SIMD3<Double> {
        var drive = SIMD3<Double>.zero
        for channel in 0..<3 {
            let position = rgb[channel] * Double(table.count - 1)
            let lower = min(table.count - 2, Int(position))
            let curve = table.channels[channel]
            drive[channel] = Double(curve[lower]) + (position - Double(lower)) * Double(curve[lower + 1] - curve[lower])
        }
        drive.y += 0.008 * max(0, 1 - pow((drive.y - 0.06) / 0.02, 2))
        return 1.2 * (primaries * SIMD3(pow(drive.x, 2.2), pow(drive.y, 2.2), pow(drive.z, 2.2)))
    }

    func testRejectsIncompleteChartsAndMalformedSavedGammaTables() throws {
        let white = SIMD3<Double>(repeating: 1)
        XCTAssertThrowsError(try MonitorCharacterization(readings: [MonitorPatchReading(rgb: white, xyz: measured(white))]))
        XCTAssertThrowsError(try JSONDecoder().decode(MonitorGammaTable.self, from: Data(#"{"channels":[[]]}"#.utf8)))
    }
}
