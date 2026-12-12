// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "PurePT",
  defaultLocalization: "en",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .executable(name: "PurePT", targets: ["PurePT"])
  ],
  targets: [
    .executableTarget(
      name: "PurePT",
      path: "Sources/PurePT",
      resources: [
        .copy("Resources/Localizable.xcstrings")
      ]
    ),
    .testTarget(
      name: "PurePTTests",
      dependencies: ["PurePT"],
      path: "Tests/PurePTTests"
    ),
  ]
)
