// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KRDeskCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "KRDeskCore", type: .static, targets: ["KRDeskCore"])],
    dependencies: [.package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.31.0")],
    targets: [
        .target(
            name: "KRDeskCore",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")],
            path: "KRDeskCore",
            plugins: ["GenerateProtocol"]
        ),
        .plugin(
            name: "GenerateProtocol",
            capability: .buildTool(),
            dependencies: [
                .product(name: "protoc", package: "swift-protobuf"),
                .product(name: "protoc-gen-swift", package: "swift-protobuf"),
            ]
        ),
        .testTarget(name: "KRDeskCoreTests", dependencies: ["KRDeskCore"], path: "KRDeskCoreTests"),
    ]
)
