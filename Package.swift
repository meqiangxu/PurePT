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
    .library(name: "PurePTFoundationModels", targets: ["PurePTFoundationModels"]),
    .library(name: "PurePTWidget", targets: ["PurePTWidget"]),
    .executable(name: "PurePT", targets: ["PurePT"]),
    .executable(name: "purept-mcp", targets: ["purept-mcp"]),
    .executable(name: "purept-cli", targets: ["purept-cli"]),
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
    .target(
      name: "PurePTFoundationModels",
      dependencies: ["PurePTCore"],
      path: "Sources/PurePTFoundationModels"
    ),
    .target(
      name: "PurePTWidget",
      dependencies: ["PurePTCore"],
      path: "Sources/PurePTWidget"
    ),
    .executableTarget(
      name: "PurePT",
      dependencies: [
        "PurePTCore",
        "PurePTFoundationModels",
        .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
      ],
      path: "Sources/PurePT"
    ),
    .executableTarget(
      name: "purept-mcp",
      dependencies: ["PurePTCore"],
      path: "Sources/PurePTMCP"
    ),
    .executableTarget(
      name: "purept-cli",
      dependencies: ["PurePTCore"],
      path: "Sources/PurePTCLI"
    ),
    .testTarget(
      name: "PurePTCoreTests",
      dependencies: ["PurePTCore"],
      path: "Tests/PurePTCoreTests"
    ),
    .testTarget(
      name: "PurePTTests",
      dependencies: ["PurePT", "PurePTCore", "PurePTFoundationModels", "PurePTWidget"],
      path: "Tests/PurePTTests"
    ),
    .testTarget(
      name: "PurePTIntegrationTests",
      dependencies: ["PurePT", "PurePTCore"],
      path: "Tests/PurePTIntegrationTests"
    ),
  ]
)
