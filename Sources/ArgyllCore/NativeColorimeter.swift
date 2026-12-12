import Foundation
import simd
import CMonitorUSB

/// Native reader for the retail i1Display family, including Calibrite Display Plus HL.
public actor NativeI1DisplayPro {
    private var transport: MonitorHID?
    private var matrix = matrix_identity_double3x3
    private var dark = SIMD3<Double>.zero
    public private(set) var serialNumber: String?

    public init() {}

    public func connect() throws -> String {
        close()
        let hid = try MonitorHID(vendor: 0x0765, product: 0x5020)
        let firmware = try command(hid, code: 0, payload: [0x12])
        let locked = try command(hid, code: 0, payload: [0x20])
        if locked[2] == 0 && locked[3] != 0 {
            let challenge = try command(hid, code: 0x99)
            let answer = try command(hid, code: 0x9a, payload: Self.authentication(challenge))
            guard answer[2] == 0x77 else {
                throw ArgumentError.invalid("This colorimeter did not accept the retail instrument handshake.")
            }
        }
        // The internal EEPROM range contains the three dark offsets followed by the unit serial.
        let baseline = try command(hid, code: 8, payload: [4, 32])
        let capped = (0..<3).map { index -> Double in
            let value = Self.word(baseline, at: 4 + 4 * index)
            return value == UInt32.max ? 0 : Double(value) / 6_000_000
        }
        var data: [UInt8] = []
        let length = 0x26 + 351 * 3 * 4
        for offset in stride(from: 0, to: length, by: 59) {
            let count = min(59, length - offset)
            let reply = try command(hid, code: 0x12, payload: [UInt8(offset >> 8), UInt8(truncatingIfNeeded: offset), UInt8(count)])
            data += reply[5..<(5 + count)]
        }
        let nextMatrix = try Self.factoryMatrix(data)
        matrix = nextMatrix
        dark = SIMD3(capped[0], capped[1], capped[2])
        serialNumber = Self.serialNumber(in: baseline)
        transport = hid
        return String(decoding: firmware.dropFirst(2).prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func measure() throws -> NativeMeterReading {
        guard let hid = transport else { throw ArgumentError.invalid("Connect the USB colorimeter first.") }
        let diffuser = try command(hid, code: 0x94, echo: false)
        guard diffuser[1] == 0 else { throw ArgumentError.invalid("Move the ambient diffuser away from the colorimeter’s lens.") }
        var seconds = 0.5
        var sample = try frequencies(hid, exposure: seconds)
        if sample.rates.min() < 200 {
            seconds = 3
            sample = try frequencies(hid, exposure: seconds)
        }
        let rate = simd_max(sample.rates - dark, .zero)
        guard rate.max() < 250_000 else { throw ArgumentError.invalid("The colorimeter saturated on this patch.") }
        let xyz = matrix * rate
        try Task.checkCancellation()
        return NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z, spectrum: [], minimumChromaticityLuminance: 0)
            .recorded(with: .colorimeter(seconds: seconds, countFallback: sample.fallback, rates: sample.rates))
    }

    public func close() {
        transport = nil
        serialNumber = nil
    }

    static func serialNumber(in reply: [UInt8]) -> String? {
        guard reply.count == 64 else { return nil }
        let serial = String(decoding: reply[16..<36].prefix { $0 != 0 && $0 != 0xff }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serial.isEmpty, serial.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }),
              serial.contains(where: { ($0.isLetter || $0.isNumber) && $0 != "0" }) else { return nil }
        return serial
    }

    private func frequencies(_ hid: MonitorHID, exposure: Double) throws -> (rates: SIMD3<Double>, fallback: Bool) {
        var ticks = UInt32(exposure * 12_000_000).littleEndian
        let time = withUnsafeBytes(of: &ticks) { Array($0) }
        let response = try command(hid, code: 4, payload: time + [0, 7, 0xe8, 0x03],
                                   timeout: exposure + 4, allowedStatus: 0x83)
        if response[0] == 0x83 {
            let fallback = try command(hid, code: 1, payload: time, timeout: exposure + 3)
            return (SIMD3(Double(Self.word(fallback, at: 2)), Double(Self.word(fallback, at: 6)),
                         Double(Self.word(fallback, at: 10))) / (2 * exposure), true)
        }
        func rate(_ channel: Int) -> Double {
            let edges = Self.word(response, at: 2 + 4 * channel)
            let clocks = Self.word(response, at: 14 + 4 * channel)
            return clocks > 0 && edges > 1 ? Double(edges - 1) * 12_000_000 / Double(clocks) : 0
        }
        return (SIMD3(rate(0), rate(1), rate(2)), false)
    }

    private func command(_ hid: MonitorHID, code: UInt8, payload: [UInt8] = [], timeout: Double = 2,
                         echo: Bool = true, allowedStatus: UInt8? = nil) throws -> [UInt8] {
        try Task.checkCancellation()
        let report = Data([code] + payload + [UInt8](repeating: 0, count: 63 - payload.count))
        let bytes = [UInt8](try hid.exchange(report, timeout: timeout))
        guard bytes.count == 64, bytes[0] == 0 || bytes[0] == allowedStatus,
              !echo || bytes[1] == code else {
            throw ArgumentError.invalid("The colorimeter rejected command \(String(code, radix: 16)) or returned an unexpected reply.")
        }
        return bytes
    }

    private static func word(_ data: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(data[offset + $1]) << (8 * $1) }
    }

    private static func factoryMatrix(_ data: [UInt8]) throws -> simd_double3x3 {
        func sensitivity(_ channel: Int, _ nm: Int) -> Double {
            Double(Float(bitPattern: word(data, at: 0x26 + (channel * 351 + nm - 380) * 4))) / 1000
        }
        let observer = try CIE1931.curves.get()
        var gram = simd_double3x3()
        var cross = simd_double3x3()
        for row in observer where (380...730).contains(row[0]) {
            let nm = Int(row[0])
            let sensor = SIMD3(sensitivity(0, nm), sensitivity(1, nm), sensitivity(2, nm))
            guard sensor.min() >= 0, sensor.max().isFinite else {
                throw ArgumentError.invalid("The colorimeter returned invalid spectral sensitivities.")
            }
            let cmf = SIMD3(row[1], row[2], row[3])
            let weight = nm == 380 || nm == 730 ? 0.5 : 1.0
            for channel in 0..<3 {
                gram[channel] += (weight * sensor[channel]) * sensor
                cross[channel] += (weight * 0.683 * sensor[channel]) * cmf
            }
        }
        guard gram.determinant > 0, gram.determinant / pow(gram[0][0] + gram[1][1] + gram[2][2], 3) > 1e-10 else {
            throw ArgumentError.invalid("The colorimeter’s factory spectral sensitivities are singular.")
        }
        return cross * gram.inverse
    }

    // Protocol handshake for the retail X-Rite i1Display Pro family.
    private static func authentication(_ challenge: [UInt8]) -> [UInt8] {
        let input = challenge[35...42].map { $0 ^ challenge[3] }
        func assemble(_ indexes: [Int]) -> UInt32 {
            indexes.reduce(0) { ($0 << 8) | UInt32(input[$1]) }
        }
        let a = assemble([3, 0, 4, 6]), b = assemble([1, 7, 2, 5])
        let first: UInt32 = 0 &- 0xe9622e9f
        let second: UInt32 = 0 &- 0x8d63e133
        let words = [first &- b, second &- a, first &* b, second &* a]
        func byte(_ word: UInt32, _ at: Int) -> UInt8 { UInt8(truncatingIfNeeded: word >> (at * 8)) }
        let sum = input.reduce(0) { $0 + Int($1) } + (0..<4).reduce(0) { $0 + Int(byte(first, $1)) + Int(byte(second, $1)) }
        let low = sum & 255, high = sum >> 8
        let map = [(0, 2, low), (2, 1, -high), (3, 0, high), (1, 2, low),
                   (2, 2, -high), (3, 2, -low), (1, 3, -low), (0, 0, -high),
                   (3, 1, low), (2, 3, -high), (0, 1, low), (1, 1, -high),
                   (1, 0, high), (3, 3, high), (2, 0, low), (0, 3, -low)]
        return [UInt8](repeating: 0, count: 23) + map.map { word, offset, addend in
            UInt8(truncatingIfNeeded: Int(byte(words[word], offset)) + addend) ^ challenge[2]
        }
    }
}
