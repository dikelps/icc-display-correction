// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ICCDisplayCorrection",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ICCDisplayCorrection", targets: ["ICCDisplayCorrection"])],
    targets: [.executableTarget(name: "ICCDisplayCorrection")]
)
