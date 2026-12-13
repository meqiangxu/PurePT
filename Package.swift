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
  dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1")
  ],
  targets: [
    .executableTarget(
      name: "PurePT",
      dependencies: [
        .product(name: "Sparkle", package: "Sparkle")
      ],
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
