// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Launchbit",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Launchbit", targets: ["Launchbit"])],
    targets: [.executableTarget(name: "Launchbit", path: "Sources")]
)
