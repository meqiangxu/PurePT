// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "PurePT",
  defaultLocalization: "en",
  platforms: [
    .macOS(.v14),
    .iOS(.v17),
  ],
  products: [
    .library(name: "PurePTCore", targets: ["PurePTCore"]),
    .executable(name: "PurePT", targets: ["PurePT"]),
  ],
  dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1")
  ],
  targets: [
    .target(
      name: "PurePTCore",
      dependencies: [],
      path: "Sources/PurePTCore",
      resources: [
        .copy("Resources/Localizable.xcstrings"),
        .copy("Resources/TrackerErrorDictionary.json"),
      ]
    ),
    .executableTarget(
      name: "PurePT",
      dependencies: [
        "PurePTCore",
        .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
      ],
      path: "Sources/PurePT"
    ),
    .testTarget(
      name: "PurePTCoreTests",
      dependencies: ["PurePTCore"],
      path: "Tests/PurePTCoreTests"
    ),
    .testTarget(
      name: "PurePTTests",
      dependencies: ["PurePT", "PurePTCore"],
      path: "Tests/PurePTTests"
    ),
    .testTarget(
      name: "PurePTIntegrationTests",
      dependencies: ["PurePT", "PurePTCore"],
      path: "Tests/PurePTIntegrationTests"
    ),
  ]
)
