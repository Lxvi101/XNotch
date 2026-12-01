// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Notchcast",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Notchcast", type: .dynamic, targets: ["Notchcast"])
    ],
    dependencies: [
        .package(path: "../../Kit")
    ],
    targets: [
        .target(name: "Notchcast", dependencies: [.product(name: "XNotchKit", package: "Kit")]),
        .testTarget(name: "NotchcastTests", dependencies: ["Notchcast"])
    ]
)
