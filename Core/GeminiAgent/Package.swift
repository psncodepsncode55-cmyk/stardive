// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GeminiAgent",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "GeminiAgent", targets: ["GeminiAgent"])],
    dependencies: [.package(path: "../StardiveProtocol"), .package(path: "../RunnerClient")],
    targets: [
        .target(name: "GeminiAgent", dependencies: ["StardiveProtocol", "RunnerClient"]),
        .testTarget(name: "GeminiAgentTests", dependencies: ["GeminiAgent"]),
    ],
    swiftLanguageModes: [.v5]
)