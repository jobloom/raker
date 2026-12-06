// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RakerKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RakerFoundation", targets: ["RakerFoundation"]),
        .library(name: "RakerModel", targets: ["RakerModel"]),
        .library(name: "SafetyPolicy", targets: ["SafetyPolicy"]),
        .library(name: "FileSystemKit", targets: ["FileSystemKit"]),
        .library(name: "SystemKit", targets: ["SystemKit"]),
        .library(name: "AppCatalog", targets: ["AppCatalog"]),
        .library(name: "RuleEngine", targets: ["RuleEngine"]),
        .library(name: "SpaceIndex", targets: ["SpaceIndex"]),
        .library(name: "ScanEngine", targets: ["ScanEngine"]),
        .library(name: "Persistence", targets: ["Persistence"]),
        .library(name: "CleanEngine", targets: ["CleanEngine"]),
        .library(name: "DuplicateEngine", targets: ["DuplicateEngine"]),
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        .library(name: "VisualizationKit", targets: ["VisualizationKit"]),
        .library(name: "AppShell", targets: ["AppShell"]),
        .executable(name: "raker", targets: ["RakerCLI"]),
        .executable(name: "RakerDevApp", targets: ["RakerDevApp"]),
    ],
    dependencies: [
        // swift-argument-parser 1.8.2 and GRDB.swift 7.12.0, kept in the repository so Raker
        // builds with nothing fetched (Packages/Vendor/README.md).
        .package(path: "../Vendor/swift-argument-parser"),
        .package(path: "../Vendor/GRDB.swift"),
    ],
    targets: [
        // Base and domain
        .target(name: "RakerFoundation"),
        .target(name: "RakerModel", dependencies: ["RakerFoundation"]),
        .target(name: "SafetyPolicy"),

        // Platform adapters
        .target(name: "FileSystemKit", dependencies: ["RakerFoundation", "RakerModel"]),
        .target(name: "SystemKit", dependencies: ["RakerModel"]),
        .target(
            name: "AppCatalog",
            dependencies: ["RakerFoundation", "RakerModel", "FileSystemKit", "SystemKit", "RuleEngine", "ScanEngine"]
        ),

        // Engines
        .target(
            name: "RuleEngine",
            dependencies: ["RakerFoundation", "RakerModel", "SafetyPolicy"],
            resources: [.copy("Resources/baseline-pack.json")]
        ),
        .target(name: "SpaceIndex", dependencies: ["RakerFoundation", "RakerModel", "FileSystemKit"]),
        .target(
            name: "ScanEngine",
            dependencies: ["RakerFoundation", "RakerModel", "SafetyPolicy", "FileSystemKit", "SpaceIndex", "RuleEngine"]
        ),
        .target(name: "Persistence", dependencies: ["RakerModel", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(
            name: "CleanEngine",
            dependencies: ["RakerFoundation", "RakerModel", "SafetyPolicy", "FileSystemKit", "Persistence"]
        ),
        .target(
            name: "DuplicateEngine",
            dependencies: ["RakerFoundation", "RakerModel", "SafetyPolicy", "FileSystemKit", "SpaceIndex"]
        ),

        // Presentation
        .target(name: "DesignSystem", dependencies: ["RakerFoundation"]),
        .target(name: "VisualizationKit", dependencies: ["DesignSystem"]),
        .target(
            name: "AppShell",
            dependencies: [
                "RakerFoundation", "RakerModel", "SafetyPolicy", "FileSystemKit", "SystemKit", "RuleEngine", "SpaceIndex",
                "ScanEngine", "Persistence", "CleanEngine", "DuplicateEngine", "AppCatalog", "DesignSystem", "VisualizationKit",
            ]
        ),

        // Shells
        .executableTarget(
            name: "RakerCLI",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                "RakerFoundation", "RakerModel", "SafetyPolicy", "FileSystemKit", "SystemKit", "RuleEngine",
                "SpaceIndex", "ScanEngine", "Persistence", "CleanEngine", "DuplicateEngine", "AppCatalog",
            ]
        ),
        // Runs the SwiftUI shell without an Xcode project; the Xcode app target replaces it later.
        .executableTarget(
            name: "RakerDevApp", dependencies: ["AppShell"],
            resources: [.copy("Resources/Raker.icns")]
        ),

        // Tests
        .testTarget(name: "RakerFoundationTests", dependencies: ["RakerFoundation"]),
        .testTarget(name: "RakerModelTests", dependencies: ["RakerModel"]),
        .testTarget(name: "SafetyPolicyTests", dependencies: ["SafetyPolicy"]),
        .testTarget(name: "FileSystemKitTests", dependencies: ["FileSystemKit", "RakerFoundation"]),
        .testTarget(name: "RuleEngineTests", dependencies: ["RuleEngine", "RakerModel"]),
        .testTarget(name: "SystemKitTests", dependencies: ["SystemKit", "RakerModel"]),
        .testTarget(name: "AppCatalogTests", dependencies: ["AppCatalog", "RuleEngine", "RakerModel"]),
        .testTarget(
            name: "ScanEngineTests",
            dependencies: ["ScanEngine", "SpaceIndex", "FileSystemKit", "RuleEngine", "RakerModel", "Persistence"]
        ),
        .testTarget(
            name: "PersistenceTests",
            dependencies: ["Persistence", "RakerModel", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "CleanEngineTests", dependencies: ["CleanEngine", "Persistence", "FileSystemKit", "RakerModel"]),
        .testTarget(
            name: "DuplicateEngineTests",
            dependencies: ["DuplicateEngine", "ScanEngine", "SpaceIndex", "FileSystemKit", "RakerModel"]
        ),
        .testTarget(name: "VisualizationKitTests", dependencies: ["VisualizationKit"]),
        .testTarget(
            name: "AppShellTests",
            dependencies: [
                "AppShell", "AppCatalog", "Persistence", "RakerFoundation", "RakerModel", "FileSystemKit", "SystemKit",
                "ScanEngine", "SpaceIndex", .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
    ]
)
