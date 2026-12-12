import XCTest
@testable import ArgyllCore

final class CIEObserverTests: XCTestCase {
    func testObserverTokensRespectToolSupport() throws {
        let supported: Set<String> = ["1931_2", "1964_10", "2015_2", "2015_10", "1955_2", "shaw", "1978_2", "1964_10c"]
        XCTAssertEqual(Set(CIEObserver.allCases.map(\.rawValue)), supported)
        for observer in CIEObserver.allCases {
            var settings = CalibrationSettings()
            settings.observer = observer.rawValue
            settings.workflow = .detailed
            var commands = try settings.plan(base: "monitor") + [settings.report(raw: true)]
            if observer == .corrected1964 {
                XCTAssertThrowsError(try settings.whiteMeasurement(extra: ""))
            } else {
                commands.append(try settings.whiteMeasurement(extra: ""))
            }
            for command in commands where [.dispcal, .dispread, .spotread].contains(command.tool) {
                let flag = try XCTUnwrap(command.arguments.firstIndex(of: "-Q"))
                XCTAssertEqual(command.arguments[flag + 1], observer.rawValue)
            }
        }
    }

    func testLegacyHelpLabelsAreCorrectedWithoutChangingCustomObserverPaths() throws {
        for (saved, expected) in [("S&B 1955_2", "1955_2"), ("J&V 1978_2", "1978_2"), ("/tmp/Observer files/Custom.cmf", "/tmp/Observer files/Custom.cmf")] {
            var settings = CalibrationSettings(); settings.observer = saved
            let arguments = try settings.instrumentArguments
            let flag = arguments.firstIndex(of: "-Q")!
            XCTAssertEqual(arguments[flag + 1], expected)
            XCTAssertEqual(CIEObserver.commandValue(saved), expected)
        }
    }
}
