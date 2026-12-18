// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JJBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "JJBridgeCore", targets: ["JJBridgeCore"]),
        .executable(name: "jj-bridge", targets: ["JJBridgeServer"]),
        .executable(name: "jj-visual-probe", targets: ["JJVisualProbe"]),
    ],
    targets: [
        .target(
            name: "JJBridgeCore",
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "JJBridgeServer", dependencies: ["JJBridgeCore"]),
        .executableTarget(name: "JJVisualProbe", dependencies: ["JJBridgeCore"]),
        .testTarget(name: "JJBridgeCoreTests", dependencies: ["JJBridgeCore"], resources: [.copy("Fixtures")]),
    ]
)
