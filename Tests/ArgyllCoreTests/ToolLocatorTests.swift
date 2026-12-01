import XCTest
@testable import ArgyllCore

final class ToolLocatorTests: XCTestCase {
    func testInstallerAndAppUseTheSameHomebrewPathsAndRequiredTools() throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let json = try Data(contentsOf: project.appendingPathComponent("installer/requirements.json"))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(config["directories"] as? [String], ToolLocator.standardDirectories)
        XCTAssertEqual(config["tools"] as? [String], ToolLocator.requiredTools.map(\.rawValue))
    }

    func testIncompleteInstallationDoesNotHideACompleteHomebrewInstallation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgyllStudio-locator-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let partial = root.appendingPathComponent("partial"), complete = root.appendingPathComponent("Homebrew bin")
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: complete, withIntermediateDirectories: true)
        for tool in ToolLocator.requiredTools {
            let file = complete.appendingPathComponent(tool.rawValue)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try FileManager.default.copyItem(at: complete.appendingPathComponent("dispcal"), to: partial.appendingPathComponent("dispcal"))
        XCTAssertEqual(ToolLocator.directory(candidates: [partial.path, complete.path])?.path, complete.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: complete.appendingPathComponent("spotread").path)
        XCTAssertNil(ToolLocator.directory(candidates: [partial.path, complete.path]))
    }

    func testHomebrewStyleSymlinksAreAcceptedAndBrokenLinksAreRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgyllStudio-symlinks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let keg = root.appendingPathComponent("Cellar/argyll-cms/3.5.0/bin"), bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: keg, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in ToolLocator.requiredTools {
            let target = keg.appendingPathComponent(tool.rawValue)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent(tool.rawValue), withDestinationURL: target)
        }
        XCTAssertEqual(ToolLocator.directory(candidates: [bin.path])?.path, bin.path)
        XCTAssertEqual(ToolLocator.homebrewVersion(in: bin), "3.5.0")
        XCTAssertEqual(ToolLocator.homebrewVersion(in: keg), "3.5.0")
        try FileManager.default.removeItem(at: keg.appendingPathComponent("spotread"))
        XCTAssertNil(ToolLocator.directory(candidates: [bin.path]))
        try FileManager.default.removeItem(at: keg.appendingPathComponent("dispcal"))
        XCTAssertNil(ToolLocator.homebrewVersion(in: bin))
    }
}
