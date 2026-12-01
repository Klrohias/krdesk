// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KRDeskCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "KRDeskCore", targets: ["KRDeskCore"])],
    targets: [
        .target(name: "KRDeskCore", path: "KRDeskCore"),
        .testTarget(name: "KRDeskCoreTests", dependencies: ["KRDeskCore"], path: "KRDeskCoreTests"),
    ]
)
