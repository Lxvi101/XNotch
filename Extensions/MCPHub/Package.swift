// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MCPHub",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MCPHub", type: .dynamic, targets: ["MCPHub"])],
    dependencies: [
        .package(path: "../../Kit"),
        .package(url: "https://github.com/tornikegomareli/Aurora.git",
                 revision: "a3f9296a1e7744529b69d8a9f9e360bf3c8c81bf")
    ],
    targets: [
        .target(name: "MCPHub", dependencies: [
            .product(name: "XNotchKit", package: "Kit"),
            .product(name: "Aurora", package: "Aurora")
        ]),
        .testTarget(name: "MCPHubTests", dependencies: ["MCPHub"])
    ]
)
