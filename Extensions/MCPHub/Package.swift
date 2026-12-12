// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MCPHub",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MCPHub", type: .dynamic, targets: ["MCPHub"])],
    dependencies: [.package(path: "../../Kit")],
    targets: [.target(name: "MCPHub", dependencies: [.product(name: "XNotchKit", package: "Kit")])]
)
