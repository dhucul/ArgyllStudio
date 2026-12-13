import XCTest
@testable import ArgyllCore

final class SpectroKitSpotTests: XCTestCase {
    private let identity = Data(#"{"serial":"HL1","edr":"test"}"#.utf8)

    private func decode(_ values: String) throws -> NativeMeterReading {
        let meter = try SpectroKitSpot.decodeMeter(identity)
        let json = #"{"serial":"HL1","edr":"test","# + values + "}"
        return try SpectroKitSpot.decodeReading(Data(json.utf8), expected: meter)
    }

    func testJ427ProductFamilySelectsTypeAOnlyForAppleDisplays() {
        for product: UInt32 in 0xae40...0xae43 {
            let correction = SpectroKitSpot.Correction(vendor: 0x0610, product: product)
            XCTAssertEqual(correction.displayType, "typeA")
        }
        XCTAssertNil(SpectroKitSpot.Correction(vendor: 0x0610, product: 0xae3f).displayType)
        XCTAssertNil(SpectroKitSpot.Correction(vendor: 0x0610, product: 0xae44).displayType)
        XCTAssertNil(SpectroKitSpot.Correction(vendor: 0x1234, product: 0xae42).displayType)
    }

    func testXDRRejectsDefaultAndUnidentifiedCustomCorrections() throws {
        let probe = Data(#"{"serial":"HL1","edr":"typeA.edr"}"#.utf8)
        let meter = try SpectroKitSpot.decodeMeter(probe, correction: .studioDisplayXDR)
        XCTAssertEqual(meter.edr, "typeA.edr")
        for name in ["RG_Phosphor_Family_25Jul12", "CustomEDR", "typeH.edr"] {
            let json = Data(#"{"serial":"HL1","edr":"\#(name)","L":100,"x":0.3,"y":0.4}"#.utf8)
            XCTAssertThrowsError(try SpectroKitSpot.decodeMeter(json, correction: .studioDisplayXDR))
            XCTAssertThrowsError(try SpectroKitSpot.decodeReading(json, expected: meter, correction: .studioDisplayXDR))
        }
    }

    func testAbsoluteYxyAndHistory() throws {
        let reading = try decode(#""L":100,"x":0.32,"y":0.4"#)
        XCTAssertEqual(reading.x, 80, accuracy: 1e-10)
        XCTAssertEqual(reading.y, 100)
        XCTAssertEqual(reading.z, 70, accuracy: 1e-10)
        XCTAssertEqual(reading.observer, NativeObserver.standard.identity)
        XCTAssertTrue(reading.spectrum.isEmpty)
        var saved = WhiteReading(native: reading, instrument: DirectInstrument.displayPlusHL.rawValue)
        saved.spectroKitEDR = "test"
        let restored = try JSONDecoder().decode(WhiteReading.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.x, 0.32, accuracy: 1e-10)
        XCTAssertEqual(restored.y, 0.4, accuracy: 1e-10)
        XCTAssertTrue(WhiteReading.csv([restored]).contains("SpectroKit EDR · test"))
        XCTAssertFalse(restored.correctionDescription.contains("CCMX"))
    }

    func testBlackAndMalformedSamples() throws {
        let black = try decode(#""L":0,"x":0,"y":0"#)
        XCTAssertEqual(black.xyz, .zero)
        XCTAssertNil(black.chromaticityX)
        for bad in [#""L":1,"x":0.4,"y":0"#, #""L":1,"x":0.4,"y":0.7"#,
                    #""L":-1,"x":0.3,"y":0.3"#, #""L":2,"x":0.3"#, #""L":true,"x":0,"y":0.2"#] {
            XCTAssertThrowsError(try decode(bad))
        }
    }

    func testFailedProbeAndChangedDeviceOrEDR() throws {
        XCTAssertThrowsError(try SpectroKitSpot.decodeMeter(Data(#"{"error":"No meter"}"#.utf8))) {
            XCTAssertEqual($0.localizedDescription, "No meter")
        }
        let meter = try SpectroKitSpot.decodeMeter(identity)
        for json in [#"{"serial":"HL2","edr":"test","L":1,"x":0.3,"y":0.3}"#,
                     #"{"serial":"HL1","edr":"other","L":1,"x":0.3,"y":0.3}"#] {
            XCTAssertThrowsError(try SpectroKitSpot.decodeReading(Data(json.utf8), expected: meter))
        }
    }
}
