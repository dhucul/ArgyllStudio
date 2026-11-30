// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ArgyllStudio",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ArgyllStudio", targets: ["ArgyllStudio"])],
    targets: [
        .target(name: "CArgyllPTY"),
        .target(name: "CMonitorUSB", cSettings: [.unsafeFlags(["-fobjc-arc"])],
                linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")]),
        .target(name: "ArgyllCore", dependencies: ["CArgyllPTY", "CMonitorUSB"], resources: [.process("Resources")]),
        .executableTarget(name: "ArgyllStudio", dependencies: ["ArgyllCore"]),
        .testTarget(name: "ArgyllCoreTests", dependencies: ["ArgyllCore"]),
        .testTarget(name: "StudioModelTests", dependencies: ["ArgyllStudio", "ArgyllCore"])
    ],
    swiftLanguageModes: [.v5]
)
