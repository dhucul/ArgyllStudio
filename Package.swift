// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ArgyllStudio",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ArgyllStudio", targets: ["ArgyllStudio"])],
    targets: [
        .target(name: "CArgyllPTY"),
        .target(name: "ArgyllCore", dependencies: ["CArgyllPTY"]),
        .executableTarget(name: "ArgyllStudio", dependencies: ["ArgyllCore"]),
        .testTarget(name: "ArgyllCoreTests", dependencies: ["ArgyllCore"]),
        .testTarget(name: "StudioModelTests", dependencies: ["ArgyllStudio", "ArgyllCore"])
    ],
    swiftLanguageModes: [.v5]
)
