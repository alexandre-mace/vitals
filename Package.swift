// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "vitals",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VitalsKit", targets: ["VitalsKit"]),
        .executable(name: "Vitals", targets: ["Vitals"]),
    ],
    targets: [
        .target(name: "VitalsKit"),
        .executableTarget(name: "Vitals", dependencies: ["VitalsKit"]),
    ]
)
