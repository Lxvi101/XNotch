// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Colab", platforms: [.macOS(.v14)],
    products: [.library(name: "Colab", type: .dynamic, targets: ["Colab"])],
    dependencies: [.package(path: "../../Kit"), .package(path: "../../Shared/UsageCommand")],
    targets: [
        .target(name: "Colab", dependencies: ["UsageCommand", .product(name: "XNotchKit", package: "Kit")]),
        .testTarget(name: "ColabTests", dependencies: ["Colab"])
    ])
