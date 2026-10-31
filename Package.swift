// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Nitid",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Nitid", targets: ["NitidApp"]),
        .executable(name: "nitid-cli", targets: ["NitidCLI"]),
    ],
    targets: [
        .target(name: "NitidCore"),
        .target(name: "NitidUI", dependencies: ["NitidCore"]),
        .executableTarget(name: "NitidApp", dependencies: ["NitidUI"]),
        .executableTarget(name: "NitidCLI", dependencies: ["NitidCore"]),
        .testTarget(name: "NitidCoreTests", dependencies: ["NitidCore"]),
        .testTarget(name: "NitidUITests", dependencies: ["NitidUI", "NitidCore"]),
    ]
)
