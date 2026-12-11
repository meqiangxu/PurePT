// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "PurePT",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .executable(name: "PurePT", targets: ["PurePT"])
  ],
  targets: [
    .executableTarget(
      name: "PurePT",
      path: "Sources/PurePT"
    ),
    .testTarget(
      name: "PurePTTests",
      dependencies: ["PurePT"],
      path: "Tests/PurePTTests"
    ),
  ]
)
