import XCTest
@testable import ArgyllCore

final class ArgyllCoreTests: XCTestCase {
    func testArgumentQuotingRoundTrip() throws {
        let arguments = ["-v", "-D", "Dave's Monitor", "/path with spaces/profile.icc", "", "$(touch /tmp/never)", ";", "two\nlines", "a\\b"]
        XCTAssertEqual(try Arguments.parse(Arguments.render(arguments)), arguments)
        XCTAssertEqual(try Arguments.parse(#"-X "/Users/me/Display corrections/a.ccss" -Q 'S&B 1955_2'"#), ["-X", "/Users/me/Display corrections/a.ccss", "-Q", "S&B 1955_2"])
        XCTAssertThrowsError(try Arguments.parse("'unfinished"))
        XCTAssertThrowsError(try Arguments.parse("trailing\\"))
    }

    func testQuickProfileTargetsAndExplicitOutput() throws {
        var settings = CalibrationSettings()
        settings.display = 2; settings.instrument = 3; settings.highResolution = true
        let plan = try settings.plan(base: "monitor")
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].tool, .dispcal)
        for flag in ["-d2", "-c3", "-H", "-t6500", "-b120", "-g2.2", "-o"] { XCTAssertTrue(plan[0].arguments.contains(flag)) }
        XCTAssertEqual(plan[0].arguments.last, "monitor")
        XCTAssertEqual(plan[0].expectedFiles, ["monitor.cal", "monitor.icc"])
    }

    func testDetailedWorkflowUsesVideoRGBAndEmbedsCalibration() throws {
        var settings = CalibrationSettings(); settings.workflow = .detailed
        settings.correction = "/space in path/correction.ccss"
        let plan = try settings.plan(base: "display")
        XCTAssertEqual(plan.map(\.tool), [.dispcal, .targen, .dispread, .colprof])
        XCTAssertTrue(plan[1].arguments.contains("-d3"))
        XCTAssertTrue(plan[2].arguments.contains("-k"))
        XCTAssertTrue(plan[2].arguments.contains("display.cal"))
        XCTAssertFalse(plan[2].arguments.contains("-K"))
        XCTAssertTrue(plan[2].arguments.contains(settings.correction))
        XCTAssertEqual(plan[3].expectedFiles, ["display.icc"])
    }

    func testNativeAndBT1886DoNotPassUnwantedTargets() throws {
        var settings = CalibrationSettings(); settings.whitePoint = ""; settings.luminance = ""; settings.toneCurve = "bt1886"; settings.workflow = .calibration
        let args = try settings.plan(base: "native")[0].arguments
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("-t") || $0.hasPrefix("-b") }))
        XCTAssertFalse(args.contains("-o")); XCTAssertTrue(args.contains("-G2.4")); XCTAssertTrue(args.contains("-f0"))
        settings.luminance = "-100"; XCTAssertThrowsError(try settings.validate())
        settings.luminance = "120"; settings.whitePoint = "nonsense"; XCTAssertThrowsError(try settings.validate())
    }

    func testAbsoluteWhiteMeasurementAndPatch() throws {
        let settings = CalibrationSettings()
        let command = try settings.whiteMeasurement(extra: "-Y a")
        XCTAssertEqual(command.tool, .spotread)
        for flag in ["-e", "-x", "-T", "-Y", "a"] { XCTAssertTrue(command.arguments.contains(flag)) }
        XCTAssertFalse(command.arguments.contains("-O"), "-O may exit after tile calibration before a measurement")
        XCTAssertFalse(settings.whitePatch().arguments.contains("-n"), "Preserve the current video calibration")
        XCTAssertFalse(settings.whitePatch().arguments.contains("-I"))
    }

    func testDiscoveryKeepsArgyllNumbersAndPrefersI1Pro3() {
        let text = """
        Calibrate a Display, Version 3.5.0
         -d n Choose the display from the following list
            1 = 'Built-in display at 0, 0, width 2560, height 1600'
            2 = 'External display at 2560, 0, width 3840, height 2160'
         -dweb Display via web
         -c listno Choose instrument from the following list
            1 = '/dev/cu.Bluetooth-Incoming-Port'
            3 = 'usb:/bus0/dev2 (X-Rite i1 Pro3 Plus)'
         -r Report
        """
        let discovery = Discovery(help: text)
        XCTAssertEqual(discovery.version, "3.5.0")
        XCTAssertEqual(discovery.displays.map(\.id), [1, 2])
        XCTAssertEqual(discovery.instruments.map(\.id), [1, 3])
        XCTAssertEqual(discovery.preferredInstrument, 3)
    }

    func testProgressRecognizesCompactAndSpacedFractions() {
        XCTAssertEqual(OutputParser.progress(in: "Patch 1 of 4\rPatch 2/4"), 0.5)
        XCTAssertEqual(OutputParser.progress(in: "Sample 3 / 4"), 0.75)
        XCTAssertNil(OutputParser.progress(in: "Sample 3/0"))
    }

    func testReadoutParsingAndNoStaleTemperature() throws {
        let first = "Result is XYZ: 114.2 120.8 131.5, Yxy: 120.800000 0.31271 0.32902\nCCT = 6504K (Delta E 0.2)"
        let reading = try XCTUnwrap(OutputParser.latestWhite(in: first))
        XCTAssertEqual(reading.luminance, 120.8, accuracy: 0.001)
        XCTAssertEqual(reading.x, 0.31271, accuracy: 0.00001)
        XCTAssertEqual(reading.cct, 6504)
        let second = first + "\nResult is XYZ: 110 115 120, Yxy: 115 0.313 0.330\n"
        let next = try XCTUnwrap(OutputParser.latestWhite(in: second))
        XCTAssertEqual(next.luminance, 115); XCTAssertNil(next.cct)
        XCTAssertNil(OutputParser.latestWhite(in: "Place instrument on tile and press any key"))
        XCTAssertEqual(OutputParser.progress(in: "Patch 5 of 100\rPatch 20 of 100"), 0.2)
    }

    @MainActor
    func testTerminalHasControllingTTYAndAcceptsSingleKeys() async throws {
        let runner = TerminalRunner(), finished = expectation(description: "Interactive child completes")
        var output = "", sent = false, exitCode: Int32?
        let script = "import os,tty; tty.setraw(0); t=os.open('/dev/tty',os.O_RDWR); print('READY',flush=True); c=os.read(t,1); print('KEY='+c.decode(),flush=True)"
        try runner.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script], directory: FileManager.default.temporaryDirectory,
            output: { value in
                output += value
                if output.contains("READY"), !sent { sent = true; runner.send("7") }
            }, completion: { code in exitCode = code; finished.fulfill() })
        await fulfillment(of: [finished], timeout: 10)
        if runner.isRunning { runner.cancel() }
        XCTAssertEqual(exitCode, 0, output); XCTAssertTrue(output.contains("KEY=7"), output); XCTAssertFalse(runner.isRunning)
    }

    @MainActor
    func testStopReapsTerminalWithBackpressuredInput() async throws {
        let runner = TerminalRunner()
        let finished = expectation(description: "Stopped while the child was ignoring terminal input")
        let script = "import time,tty; tty.setraw(0); print('READY',flush=True); time.sleep(4)"
        try runner.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script],
                         directory: FileManager.default.temporaryDirectory, output: { value in
            if value.contains("READY") {
                runner.send(String(repeating: "x", count: 1_048_576))
                runner.cancel()
            }
        }, completion: { status in
            XCTAssertNotEqual(status, 0)
            finished.fulfill()
        })
        await fulfillment(of: [finished], timeout: 3)
    }

    @MainActor
    func testCancellationReapsChild() async throws {
        let runner = TerminalRunner(), finished = expectation(description: "Stopped child reaped")
        var exitCode: Int32?
        try runner.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", "import time; print('started',flush=True); time.sleep(30)"], directory: FileManager.default.temporaryDirectory,
            output: { _ in runner.cancel() }, completion: { code in exitCode = code; finished.fulfill() })
        await fulfillment(of: [finished], timeout: 6)
        XCTAssertNotEqual(exitCode, 0); XCTAssertFalse(runner.isRunning)
    }

    @MainActor
    func testInstalledDispwinManualWhitePatchWithInvisibleDisplay() async throws {
        guard let directory = ToolLocator.directory() else { throw XCTSkip("ArgyllCMS is not installed") }
        let runner = TerminalRunner(), finished = expectation(description: "Manual white patch completes")
        var output = "", advanced = false, exitCode: Int32?
        try runner.start(executable: directory.appendingPathComponent("dispwin"), arguments: ["-ddummy", "-m", "-C", "1,1,1"], directory: FileManager.default.temporaryDirectory,
            output: { text in
                output += text
                if output.contains("Patch no 1 color"), !advanced {
                    advanced = true
                    runner.send("\n")
                }
            }, completion: { code in exitCode = code; finished.fulfill() })
        runner.send("\n")
        await fulfillment(of: [finished], timeout: 10)
        if runner.isRunning { runner.cancel() }
        XCTAssertEqual(exitCode, 0, output)
        XCTAssertTrue(advanced, output)
        XCTAssertFalse(output.contains("Darkening screen"))
        XCTAssertFalse(output.contains("Lightening screen"))
    }

    @MainActor
    func testInstalledTargenGeneratesActualRGBTarget() async throws {
        guard let directory = ToolLocator.directory() else { throw XCTSkip("ArgyllCMS is not installed") }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ArgyllStudio-test-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let runner = TerminalRunner(), finished = expectation(description: "Real targen completes")
        var exitCode: Int32?, output = ""
        try runner.start(executable: directory.appendingPathComponent("targen"), arguments: ["-d3", "-g8", "-f32", "test"], directory: temporary,
            output: { output += $0 }, completion: { code in exitCode = code; finished.fulfill() })
        await fulfillment(of: [finished], timeout: 20)
        if runner.isRunning { runner.cancel() }
        XCTAssertEqual(exitCode, 0, output)
        let target = try String(contentsOf: temporary.appendingPathComponent("test.ti1"), encoding: .utf8)
        XCTAssertTrue(target.contains("RGB_R RGB_G RGB_B")); XCTAssertTrue(target.contains("NUMBER_OF_SETS"))
    }
}
