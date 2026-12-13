import Foundation

extension SpectroKitComparison {
    // Use the same summaries in the JSON, the table and the closest-reference readout.
    package struct Agreement: Encodable {
        package let direct: Summary
        package let modeled: Summary
    }

    enum WhiteRepeatability: String, Encodable {
        case stable, unstable, unavailable

        init(_ samples: [SIMD3<Double>?]) {
            let valid = samples.compactMap { $0 }
            guard valid.count == samples.count, valid.count >= 2 else {
                self = .unavailable
                return
            }
            self = repeatableWhite(valid) ? .stable : .unstable
        }
    }

    package enum Group: String, CaseIterable, Encodable {
        case white = "White"
        case grey = "Greys above 10%"
        case shadow = "Greys up to 10%"
        case colour = "Colours"
    }

    package struct Row: Identifiable {
        package let id: Int
        package let rgb: SIMD3<Double>
        let measuredY: Double
        package let referenceXYZ: SIMD3<Double>?
        package let hl: NativeMeterReading
        var whiteWarning: String?
        var scoreY = true
        var scoreColour = true

        package var group: Group {
            guard rgb.x == rgb.y, rgb.y == rgb.z else { return .colour }
            if rgb.x == 1 { return .white }
            return rgb.x <= 0.1 ? .shadow : .grey
        }

        // A model changes the integral, never the instrument's exposure or range.
        package var inRange: Bool { NativeI1Pro3Plus.displayLuminanceRange.contains(measuredY) }
        package var referenceXY: SIMD2<Double>? {
            inRange ? referenceXYZ.flatMap(Chromaticity.xy) : nil
        }
        package var deltaY: Double? {
            guard inRange, let y = referenceXYZ?.y, y > 0 else { return nil }
            return hl.y - y
        }
        package var percent: Double? {
            guard let deltaY, let y = referenceXYZ?.y else { return nil }
            let value = 100 * deltaY / y
            return value.isFinite ? value : nil
        }
        package var deltaUV: Double? {
            guard let a = referenceXY, let b = hl.chromaticity else { return nil }
            return Chromaticity.deltaUVPrime(a, b)
        }
        package var status: String {
            let issue: String?
            if !inRange {
                issue = measuredY < NativeI1Pro3Plus.displayLuminanceRange.lowerBound ? "Below range" : "Over range"
            } else if percent == nil {
                issue = "Reference unavailable"
            } else if !scoreY {
                issue = "Other reference unavailable"
            } else {
                issue = deltaUV == nil ? "No colour" : (!scoreColour ? "Colour excluded" : nil)
            }
            return [issue, whiteWarning].compactMap { $0 }.joined(separator: " · ")
        }
    }

    package struct Summary: Encodable {
        package let group: Group?
        package let count, luminanceCount, colourCount: Int
        package let excludedLuminanceCount, excludedColourCount: Int
        package let biasPercent, meanAbsolutePercent, meanAbsoluteY, meanDeltaUV: Double?
        package let largestPercentPatch, largestUVPatch: Int?

        init(_ rows: [Row], group: Group? = nil) {
            func mean(_ values: [Double]) -> Double? {
                values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            }
            self.group = group
            count = rows.count
            let luminance = rows.filter(\.scoreY)
            let colour = rows.filter(\.scoreColour)
            let percentages = luminance.compactMap(\.percent)
            let distances = colour.compactMap(\.deltaUV)
            luminanceCount = percentages.count
            colourCount = distances.count
            excludedLuminanceCount = count - luminanceCount
            excludedColourCount = count - colourCount
            biasPercent = mean(percentages)
            meanAbsolutePercent = mean(percentages.map(abs))
            meanAbsoluteY = mean(luminance.compactMap(\.deltaY).map(abs))
            meanDeltaUV = mean(distances)
            largestPercentPatch = luminance.max {
                abs($0.percent ?? 0) < abs($1.percent ?? 0)
            }?.id
            largestUVPatch = colour.max {
                ($0.deltaUV ?? 0) < ($1.deltaUV ?? 0)
            }?.id
        }
    }

    package struct Evaluation: Encodable {
        package let rows: [Row]
        package let white: Row?
        package let summary: Summary
        package let groups: [Summary]
        let referenceWhite, hlWhite: WhiteRepeatability
        package let whiteWarning: String?

        // The parent report already includes the original readings and spectra.
        private enum CodingKeys: CodingKey {
            case summary, groups, referenceWhite, hlWhite, whiteWarning
        }

        static func paired(reference: Reference, hl: [NativeMeterReading]) -> (direct: Self, modeled: Self) {
            var direct: [Row] = []
            var modeled: [Row] = []
            for (index, sample) in reference.readings.enumerated() {
                func row(_ xyz: SIMD3<Double>?) -> Row {
                    Row(id: index + 1, rgb: reference.patches[index], measuredY: sample.photometricY,
                        referenceXYZ: xyz, hl: hl[index])
                }
                var a = row(sample.xyz)
                // Keep signed XYZ. A small negative X or Z invalidates xy but can leave Y usable.
                var b = row(a.inRange ? I1ProfilerColorimetry.integratedEmissiveXYZ(spectrum: sample.spectrum) : nil)
                a.scoreY = a.percent != nil && b.percent != nil
                b.scoreY = a.scoreY
                a.scoreColour = a.deltaUV != nil && b.deltaUV != nil
                b.scoreColour = a.scoreColour
                direct.append(a)
                modeled.append(b)
            }
            return (Self(rows: direct, mode: .directUSB), Self(rows: modeled, mode: .i1ProfilerModel))
        }

        private init(rows: [Row], mode: ReferenceMode) {
            var pairs = rows
            let whites = pairs.filter { $0.group == .white }
            referenceWhite = WhiteRepeatability(whites.map { $0.referenceXY == nil ? nil : $0.referenceXYZ })
            hlWhite = WhiteRepeatability(whites.map { $0.hl.chromaticity == nil ? nil : $0.hl.xyz })
            let checks = [(mode == .directUSB ? "i1Pro 3 Plus" : "i1Profiler model", referenceWhite),
                          ("Display Plus HL", hlWhite)]
            let issues = checks.compactMap { meter, check -> String? in
                switch check {
                case .stable: return nil
                case .unstable: return "\(meter) white is unstable"
                case .unavailable: return "\(meter) white check unavailable"
                }
            }
            whiteWarning = issues.isEmpty ? nil : issues.joined(separator: " · ")
            for i in pairs.indices where pairs[i].group == .white {
                pairs[i].whiteWarning = whiteWarning
            }
            self.rows = pairs
            summary = Summary(pairs)
            groups = Group.allCases.compactMap { group in
                let subset = pairs.filter { $0.group == group }
                return subset.isEmpty ? nil : Summary(subset, group: group)
            }
            guard issues.isEmpty else { white = nil; return }
            let count = Double(whites.count)
            let xyz = whites.compactMap(\.referenceXYZ).reduce(.zero, +) / count
            let meter = whites.map(\.hl.xyz).reduce(.zero, +) / count
            let meanHL = NativeMeterReading(x: meter.x, y: meter.y, z: meter.z, spectrum: [], minimumChromaticityLuminance: 0)
            white = Row(id: 0, rgb: SIMD3(repeating: 1), measuredY: whites.map(\.measuredY).reduce(0, +) / count,
                        referenceXYZ: xyz, hl: meanHL)
        }
    }
}
