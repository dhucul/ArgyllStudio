import Foundation

/// Two passes of the same ordered chart. Repeated patches stay distinct.
package struct SpectroKitComparison: Encodable {
    package enum Chart: String, CaseIterable, Codable {
        case quick, full

        package var patches: [SIMD3<Double>] {
            switch self {
            case .quick:
                let neutrals = [1.0, 0.75, 0.50, 0.25, 0.10].map { SIMD3(repeating: $0) }
                return neutrals + [SIMD3(1,0,0), SIMD3(0,1,0), SIMD3(0,0,1),
                                   SIMD3(0,1,1), SIMD3(1,0,1), SIMD3(1,1,0), SIMD3(repeating: 1)]
            case .full:
                return NativeCorrelationChart.patches
            }
        }

        package var title: String { (self == .quick ? "Quick" : "Full") + " · \(patches.count) patches" }
    }

    package struct Reference: Codable {
        package let chart: Chart
        package let readings: [NativeMeterReading]
        let captured: Date
        let displayUUID: String
        let preset: String
        let profileSHA256: String
        let patchProtocolID: String
        let serial: UInt32
        let observer: NativeObserver.Identity
        let instrument: String
        package let patches: [SIMD3<Double>]

        package init(chart: Chart, readings: [NativeMeterReading], displayUUID: String, preset: String,
                     profileSHA256: String, presentation: DirectPatchProtocol, serial: UInt32) throws {
            observer = NativeObserver.standard.identity
            instrument = DirectInstrument.spectrometer.rawValue
            self.chart = chart
            self.readings = readings
            self.displayUUID = displayUUID
            self.preset = preset
            self.profileSHA256 = profileSHA256
            self.serial = serial
            patchProtocolID = presentation.id
            captured = Date()
            patches = chart.patches
            try validate()
        }

        func validate() throws {
            guard instrument == DirectInstrument.spectrometer.rawValue, observer == NativeObserver.standard.identity,
                  DirectPatchProtocol(id: patchProtocolID) != nil, patches == chart.patches, serial != 0, readings.count == chart.patches.count,
                  readings.allSatisfy({ $0.spectralGrid == .standard && $0.spectrum.count == NativeSpectralGrid.standard.sampleCount &&
                      $0.spectrum.allSatisfy(\.isFinite) && $0.slitFunctionID == nil &&
                      $0.observer?.isStandard != false && $0.xyz.allFinite && $0.photometricY == $0.y }) else {
                throw ArgumentError.invalid("The comparison needs a complete CIE 1931 i1Pro 3 Plus chart at 10 nm.")
            }
        }
    }

    package typealias ReferenceMode = NativeCorrelationReferenceColorimetry

    private let reference: Reference
    private let meter: SpectroKitSpot.Meter
    private let colorimeter = DirectInstrument.displayPlusHL.rawValue
    package let captured: Date
    private let readings: [NativeMeterReading]
    package let selectedReference: ReferenceMode
    package let direct: Evaluation
    package let modeled: Evaluation
    package let agreement: Agreement
    // Preserve the original top-level white checks for existing report readers.
    let referenceWhite: WhiteRepeatability
    let hlWhite: WhiteRepeatability

    package init(reference: Reference, meter: SpectroKitSpot.Meter, readings: [NativeMeterReading],
                 selectedReference: ReferenceMode = .directUSB, captured: Date = Date()) throws {
        try reference.validate()
        guard meter.edr == "typeA.edr", !meter.serial.isEmpty, readings.count == reference.patches.count,
              readings.allSatisfy({ $0.observer?.isStandard == true && $0.xyz.allFinite && $0.xyz.min() >= 0 }) else {
            throw ArgumentError.invalid("The paired chart requires a complete Display Plus HL pass using typeA.edr.")
        }
        self.reference = reference
        self.meter = meter
        self.readings = readings
        self.selectedReference = selectedReference
        self.captured = captured
        (direct, modeled) = Evaluation.paired(reference: reference, hl: readings)
        agreement = Agreement(direct: direct.summary, modeled: modeled.summary)
        referenceWhite = direct.referenceWhite
        hlWhite = direct.hlWhite
    }

    package func evaluation(_ mode: ReferenceMode) -> Evaluation {
        mode == .directUSB ? direct : modeled
    }

    // Only decode the original measurements. Older reports have no model or analysis,
    // and cached numbers should never override the readings when reopening a session.
    package static func load(from url: URL) throws -> Self {
        struct Capture: Decodable {
            let reference: Reference
            let meter: SpectroKitSpot.Meter
            let colorimeter: String
            let captured: Date
            let readings: [NativeMeterReading]
            let selectedReference: ReferenceMode?
        }
        let data = try MeasurementFile.read(url, maximum: 16_777_216, label: "paired comparison")
        try Task.checkCancellation()
        guard let source = try? JSONDecoder().decode(Capture.self, from: data),
              source.colorimeter == DirectInstrument.displayPlusHL.rawValue else {
            throw ArgumentError.invalid("Choose a paired comparison.json containing both meters’ readings and the i1Pro spectra.")
        }
        return try Self(reference: source.reference, meter: source.meter, readings: source.readings,
                        selectedReference: source.selectedReference ?? .directUSB, captured: source.captured)
    }

    package func save(in directory: URL) throws -> URL {
        let csvURL = directory.appendingPathComponent("comparison.csv")
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("comparison.json"), options: .atomic)
        try csv.write(to: csvURL, atomically: true, encoding: .utf8)
        return csvURL
    }

    package var csv: String {
        let header = "Index,R %,G %,B %,i1Pro X,i1Pro Y cd/m²,i1Pro Z,i1Pro x,i1Pro y,HL X,HL Y cd/m²,HL Z,HL x,HL y,HL minus i1Pro Y cd/m²,HL minus i1Pro %,Delta u'v',Status,EDR,Observer,Patch protocol"
            + ",i1Profiler model X,i1Profiler model Y cd/m²,i1Profiler model Z,i1Profiler model x,i1Profiler model y,HL minus model Y cd/m²,HL minus model %,Model delta u'v',Model status,Group,Initial reference,Included in Y,Included in colour"
        func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        func columns(_ xyz: SIMD3<Double>?, _ xy: SIMD2<Double>?) -> [String] {
            [number(xyz?.x), number(xyz?.y), number(xyz?.z), number(xy?.x), number(xy?.y)]
        }
        func differences(_ row: Row) -> [String] {
            [number(row.deltaY), number(row.percent), number(row.deltaUV), row.status]
        }
        let body = zip(direct.rows, modeled.rows).map { row, model in
            var cells = [String(row.id)] + [row.rgb.x, row.rgb.y, row.rgb.z].map { String(Int(($0 * 100).rounded())) }
            cells += columns(row.referenceXYZ, row.referenceXY)
            cells += columns(row.hl.xyz, row.hl.chromaticity)
            cells += differences(row)
            cells += [meter.edr, "CIE 1931 2°", reference.patchProtocolID]
            cells += columns(model.referenceXYZ, model.referenceXY)
            cells += differences(model)
            cells += [row.group.rawValue, selectedReference.rawValue]
            cells += [row.scoreY ? "Yes" : "No", row.scoreColour ? "Yes" : "No"]
            return cells.joined(separator: ",")
        }
        return ([header] + body).joined(separator: "\n") + "\n"
    }
}
