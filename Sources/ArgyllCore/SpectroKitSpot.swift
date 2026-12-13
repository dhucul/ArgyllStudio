import CMonitorUSB
import CoreGraphics
import Foundation

/// Each request runs in a fresh copy of the executable, before SwiftUI starts.
/// A missing or incompatible private framework must not take down the session.
package enum SpectroKitSpot {
    package enum Correction: String, Sendable {
        case frameworkDefault
        case studioDisplayXDR = "typeA"

        // Pro Display Calibrator 214.3.3 maps this Apple product family
        // to project J427 and passes typeA to connectedDevicesWithDisplayType:.
        init(vendor: UInt32, product: UInt32) {
            self = vendor == 0x0610 && (0xae40...0xae43).contains(product) ? .studioDisplayXDR : .frameworkDefault
        }

        package init(display: CGDirectDisplayID) {
            self.init(vendor: CGDisplayVendorNumber(display), product: CGDisplayModelNumber(display))
        }

        var displayType: String? { self == .frameworkDefault ? nil : rawValue }
    }

    package struct Meter: Codable, Equatable, Sendable {
        package let serial: String
        package let edr: String
    }

    private struct Sample: Decodable {
        let L, x, y: Double
    }

    package struct InvalidSample: LocalizedError {
        package var errorDescription: String? { "SpectroKit returned invalid luminance or chromaticity." }
    }

    private struct Failure: Decodable { let error: String }
    private static let probe = "--spectrokit-probe"
    private static let read = "--spectrokit-read"

    package static func handleHelperRequest() {
        let args = CommandLine.arguments
        guard args.count >= 2, args[1] == probe || args[1] == read else { return }
        alarm(25)
        let correction: Correction
        if args.count == 2 {
            correction = Correction(display: CGMainDisplayID())
        } else {
            guard args.count == 3, let selection = Correction(rawValue: args[2]) else { exit(1) }
            correction = selection
        }
        let reply = ASReadSpectroKit(args[1] == read, correction.displayType)
        guard let data = try? JSONSerialization.data(withJSONObject: reply), data.count < 4096 else { exit(1) }
        FileHandle.standardOutput.write(data)
        exit(0)
    }

    package static func connect(correction: Correction) async throws -> Meter {
        try decodeMeter(await request(probe, correction), correction: correction)
    }

    package static func measure(_ expected: Meter, correction: Correction) async throws -> NativeMeterReading {
        try decodeReading(await request(read, correction), expected: expected, correction: correction)
    }

    private static func request(_ flag: String, _ correction: Correction) async throws -> Data {
        try Task.checkCancellation()
        let task = Process()
        let pipe = Pipe()
        task.executableURL = Bundle.main.executableURL
        task.arguments = [flag, correction.rawValue]
        task.standardOutput = pipe
        try task.run()
        do {
            while task.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            try Task.checkCancellation()
        } catch {
            if task.isRunning { task.terminate() }
            throw error
        }
        guard task.terminationStatus == 0 else {
            throw ArgumentError.invalid("The SpectroKit reader stopped or timed out. Reconnect the meter or turn off SpectroKit.")
        }
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }

    static func decodeMeter(_ data: Data, correction: Correction = .frameworkDefault) throws -> Meter {
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(Failure.self, from: data) {
            throw ArgumentError.invalid(failure.error)
        }
        guard let meter = try? decoder.decode(Meter.self, from: data),
              !meter.serial.isEmpty, !meter.edr.isEmpty else {
            throw ArgumentError.invalid("SpectroKit did not identify the meter and its correction.")
        }
        if let type = correction.displayType, meter.edr != type + ".edr" {
            throw ArgumentError.invalid("SpectroKit did not confirm the Studio Display XDR correction. Restart the spot session.")
        }
        return meter
    }

    static func decodeReading(_ data: Data, expected: Meter, correction: Correction = .frameworkDefault) throws -> NativeMeterReading {
        guard try decodeMeter(data, correction: correction) == expected else {
            throw ArgumentError.invalid("The SpectroKit meter or correction changed. Restart the spot session.")
        }
        guard let sample = try? JSONDecoder().decode(Sample.self, from: data),
              sample.L >= 0, sample.x >= 0, sample.y >= 0, sample.x + sample.y <= 1,
              sample.L == 0 || sample.y > 0 else {
            throw InvalidSample()
        }
        let scale = sample.L == 0 ? 0 : sample.L / sample.y
        guard scale.isFinite else { throw InvalidSample() }
        return NativeMeterReading(x: scale * sample.x, y: sample.L, z: scale * (1 - (sample.x + sample.y)),
                                  spectrum: [], minimumChromaticityLuminance: 0, observer: NativeObserver.standard.identity)
    }
}
