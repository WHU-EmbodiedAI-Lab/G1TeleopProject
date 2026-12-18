// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "G1Controller",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "G1Controller", resources: [.copy("Model")]),
        .testTarget(name: "G1ControllerTests", dependencies: ["G1Controller"])
    ]
)
