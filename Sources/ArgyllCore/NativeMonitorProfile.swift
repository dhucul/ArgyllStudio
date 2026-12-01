import ColorSync
import CoreGraphics
import Foundation
import simd

public enum NativeMonitorProfile {
    private static let pcsWhite = SIMD3(0.9642, 1.0, 0.8249)
    private static let bradford = simd_double3x3(columns: (
        SIMD3(0.8951, -0.7502, 0.0389),
        SIMD3(0.2664, 1.7135, -0.0685),
        SIMD3(-0.1614, 0.0367, 1.0296)
    ))

    public static func make(name: String, display: MonitorCharacterization,
                            calibration: MonitorGammaTable?, date: Date = Date()) throws -> Data {
        let description = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, description.utf16.count <= 160 else {
            throw ArgumentError.invalid("Enter a profile name of up to 160 characters.")
        }

        let deviceWhite = display.white / display.white.y
        let coneWhite = bradford * deviceWhite
        guard coneWhite.min() > 0 else { throw ArgumentError.invalid("The display returned an invalid adopted white.") }
        let scale = (bradford * pcsWhite) / coneWhite
        let adaptation = bradford.inverse * simd_double3x3(diagonal: scale) * bradford
        let basis = display.fittedBasis
        let blackDrive = basis.inverse * display.black
        let scales = SIMD3(repeating: 1.0) + blackDrive
        guard scales.min() > 0 else {
            throw ArgumentError.invalid("The measured primaries and black point cannot represent the display white.")
        }
        let colorants = simd_mul(adaptation, basis) * simd_double3x3(diagonal: scales)
        // The matrix/TRC format can represent a black pedestal as the starting
        // value of each channel. For out-of-gamut black, preserve its measured
        // luminance with a neutral pedestal instead of encoding negative curves.
        let blackFraction = display.black.y / display.white.y
        let offsets = blackDrive.min() >= 0 ? blackDrive / scales : SIMD3(repeating: blackFraction)
        var chad = ICCBytes(type: "sf32")
        for row in 0..<3 {
            for column in 0..<3 { try chad.fixed(adaptation[column][row]) }
        }

        var tags: [(String, ICCBytes)] = [
            ("desc", .localized(description)), ("cprt", .localized("Created with Argyll Studio Direct USB")),
            ("wtpt", try .xyz(pcsWhite)), ("chad", chad),
            ("lumi", try .xyz(SIMD3(0, display.white.y, 0)))
        ]
        for (index, signature) in ["r", "g", "b"].enumerated() {
            tags.append((signature + "XYZ", try .xyz(colorants[index] / display.white.y)))
            let ramp = display.ramps[index]
            let floor = offsets[index]
            let curve = (0..<1024).map { floor + (1 - floor) * ramp.response(at: Double($0) / 1023) }
            tags.append((signature + "TRC", .curve(curve)))
        }
        if let calibration { tags.append(("vcgt", .videoTable(calibration))) }

        let headerSize = 128
        var directory = ICCBytes()
        directory.u32(UInt32(tags.count))
        var bodies = ICCBytes()
        let tableSize = 4 + 12 * tags.count
        for (name, tag) in tags {
            directory.signature(name)
            directory.u32(UInt32(headerSize + tableSize + bodies.data.count))
            directory.u32(UInt32(tag.data.count))
            bodies.data.append(tag.data)
            while bodies.data.count % 4 != 0 { bodies.data.append(0) }
        }

        var header = ICCBytes()
        header.u32(UInt32(headerSize + tableSize + bodies.data.count))
        header.u32(0)
        header.u32(0x04300000)
        for name in ["mntr", "RGB ", "XYZ "] { header.signature(name) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for field in [Calendar.Component.year, .month, .day, .hour, .minute, .second] {
            header.u16(UInt16(clamping: calendar.component(field, from: date)))
        }
        header.signature("acsp")
        header.signature("APPL")
        header.data.append(Data(repeating: 0, count: 20))
        header.u32(1)
        for value in [pcsWhite.x, pcsWhite.y, pcsWhite.z] { try header.fixed(value) }
        header.signature("ArgS")
        header.data.append(Data(repeating: 0, count: headerSize - header.data.count))

        let data = header.data + directory.data + bodies.data
        try verify(data)
        return data
    }

    /// Copies the original characterization, replacing only the video calibration tag.
    public static func replacingCalibration(in data: Data, with table: MonitorGammaTable) throws -> Data {
        guard let source = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue(),
              let profile = ColorSyncProfileCreateMutableCopy(source)?.takeRetainedValue() else {
            throw ArgumentError.invalid("ColorSync could not copy the active display profile.")
        }
        ColorSyncProfileSetTag(profile, "vcgt" as CFString, ICCBytes.videoTable(table).data as CFData)
        guard let result = ColorSyncProfileCopyData(profile, nil)?.takeRetainedValue() as Data? else {
            throw ArgumentError.invalid("ColorSync could not save the temporary calibration profile.")
        }
        try verify(result)
        return result
    }

    public static func verify(_ data: Data) throws {
        var creationError: Unmanaged<CFError>?
        guard let result = ColorSyncProfileCreate(data as CFData, &creationError) else {
            throw ArgumentError.invalid(creationError?.takeRetainedValue().localizedDescription ?? "ColorSync could not open the generated ICC profile.")
        }
        var validationError: Unmanaged<CFError>?
        let passed = ColorSyncProfileVerify(result.takeRetainedValue(), &validationError, nil)
        let error = validationError?.takeRetainedValue()
        guard passed else {
            throw ArgumentError.invalid(error?.localizedDescription ?? "ColorSync rejected the generated ICC profile.")
        }
    }

    /// Evaluate the serialized colorimetric transform and return display-relative results in absolute XYZ.
    public static func predict(_ patches: [SIMD3<Double>], using data: Data, whiteY: Double) throws -> [SIMD3<Double>] {
        guard let source = CGColorSpace(iccData: data as CFData),
              let pcs = CGColorSpace(name: CGColorSpace.genericXYZ),
              let profile = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue(),
              let chad = ColorSyncProfileCopyTag(profile, "chad" as CFString)?.takeRetainedValue() as Data?,
              chad.count == 44 else {
            throw ArgumentError.invalid("ColorSync could not open the ICC’s colorimetric transform.")
        }
        let adaptation = chad.withUnsafeBytes { bytes in
            func column(_ column: Int) -> SIMD3<Double> {
                SIMD3<Double>((0..<3).map { row in
                    let offset = 8 + (row * 3 + column) * 4
                    return Double(Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self))) / 65_536
                })
            }
            return simd_double3x3(columns: (column(0), column(1), column(2)))
        }
        guard abs(adaptation.determinant) > 1e-8 else {
            throw ArgumentError.invalid("The ICC’s chromatic adaptation is singular.")
        }
        let absolute = adaptation.inverse * whiteY
        let options = [CGColor.conversionBlackPointCompensation: false] as CFDictionary
        return try patches.map { rgb in
            guard let color = CGColor(colorSpace: source, components: [CGFloat(rgb.x), CGFloat(rgb.y), CGFloat(rgb.z), 1]),
                  let xyz = color.converted(to: pcs, intent: .relativeColorimetric, options: options)?.components,
                  xyz.count == 4 else {
                throw ArgumentError.invalid("ColorSync could not evaluate an ICC verification patch.")
            }
            return absolute * SIMD3(Double(xyz[0]), Double(xyz[1]), Double(xyz[2]))
        }
    }
}

private struct ICCBytes {
    var data = Data()

    init(type: String? = nil) {
        if let type { signature(type); u32(0) }
    }

    mutating func u16(_ value: UInt16) { data.append(contentsOf: [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]) }
    mutating func u32(_ value: UInt32) { u16(UInt16(value >> 16)); u16(UInt16(truncatingIfNeeded: value)) }
    mutating func signature(_ text: String) { data.append(contentsOf: text.utf8) }

    mutating func fixed(_ value: Double) throws {
        let scaled = (value * 65536).rounded()
        guard (Double(Int32.min)...Double(Int32.max)).contains(scaled) else {
            throw ArgumentError.invalid("ICC colorimetry exceeds the profile’s fixed-point range.")
        }
        u32(UInt32(bitPattern: Int32(scaled)))
    }

    static func xyz(_ value: SIMD3<Double>) throws -> ICCBytes {
        var tag = ICCBytes(type: "XYZ ")
        try tag.fixed(value.x)
        try tag.fixed(value.y)
        try tag.fixed(value.z)
        return tag
    }

    static func localized(_ text: String) -> ICCBytes {
        var tag = ICCBytes(type: "mluc")
        tag.u32(1)
        tag.u32(12)
        tag.signature("enUS")
        tag.u32(UInt32(text.utf16.count * 2))
        tag.u32(28)
        for value in text.utf16 { tag.u16(value) }
        return tag
    }

    static func curve(_ points: [Double]) -> ICCBytes {
        var tag = ICCBytes(type: "curv")
        tag.u32(UInt32(points.count))
        for value in points { tag.u16(UInt16((min(1, max(0, value)) * 65_535).rounded())) }
        return tag
    }

    static func videoTable(_ gamma: MonitorGammaTable) -> ICCBytes {
        var tag = ICCBytes(type: "vcgt")
        tag.u32(0)
        tag.u16(3)
        tag.u16(UInt16(gamma.count))
        tag.u16(2)
        for channel in gamma.channels {
            for value in channel { tag.u16(UInt16((Double(value) * 65_535).rounded())) }
        }
        return tag
    }
}
