// swift-tools-version:5.9
import PackageDescription

let package = Package(name: "UsageCommand", platforms: [.macOS(.v14)],
                      products: [.library(name: "UsageCommand", targets: ["UsageCommand"])],
                      targets: [.target(name: "UsageCommand")])
