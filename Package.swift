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
        .copy("Resources/Localizable.xcstrings"),
        .copy("Resources/TrackerErrorDictionary.json"),
      ]
    ),
    .testTarget(
      name: "PurePTTests",
      dependencies: ["PurePT"],
      path: "Tests/PurePTTests"
    ),
    .testTarget(
      name: "PurePTIntegrationTests",
      dependencies: ["PurePT"],
      path: "Tests/PurePTIntegrationTests"
    ),
  ]
)
