// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FolderSliceCore",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "AppCore", targets: ["AppCore"]),
        .library(name: "TriggerEngine", targets: ["TriggerEngine"]),
        .library(name: "PanelWindowKit", targets: ["PanelWindowKit"]),
        .library(name: "FileIndexEngine", targets: ["FileIndexEngine"]),
        .library(name: "PreviewEngine", targets: ["PreviewEngine"]),
        .library(name: "DragDropKit", targets: ["DragDropKit"]),
        .library(name: "SystemPermissionsKit", targets: ["SystemPermissionsKit"]),
        .library(name: "StorageSettingsKit", targets: ["StorageSettingsKit"]),
        .library(name: "CreatorToolsKit", targets: ["CreatorToolsKit"]),
    ],
    targets: [
        // MARK: - 1. Leaf Modules (Zero Internal Dependencies)
        .target(
            name: "StorageSettingsKit",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SystemPermissionsKit",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - 2. Core Domain Engines
        .target(
            name: "TriggerEngine",
            dependencies: [
                "SystemPermissionsKit",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "FileIndexEngine",
            dependencies: [
                "SystemPermissionsKit",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PreviewEngine",
            dependencies: [
                "FileIndexEngine",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "DragDropKit",
            dependencies: [
                "FileIndexEngine",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "CreatorToolsKit",
            dependencies: [
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - 3. Panel Window Host
        .target(
            name: "PanelWindowKit",
            dependencies: [
                "FileIndexEngine",
                "PreviewEngine",
                "DragDropKit",
                "SystemPermissionsKit",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - 4. Top-Level Application Coordinator
        .target(
            name: "AppCore",
            dependencies: [
                "TriggerEngine",
                "PanelWindowKit",
                "FileIndexEngine",
                "PreviewEngine",
                "DragDropKit",
                "SystemPermissionsKit",
                "StorageSettingsKit",
                "CreatorToolsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // MARK: - 5. Unit Test Targets (9/9)
        .testTarget(
            name: "StorageSettingsKitTests",
            dependencies: ["StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SystemPermissionsKitTests",
            dependencies: ["SystemPermissionsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "TriggerEngineTests",
            dependencies: ["TriggerEngine", "SystemPermissionsKit", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "FileIndexEngineTests",
            dependencies: ["FileIndexEngine", "SystemPermissionsKit", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PreviewEngineTests",
            dependencies: ["PreviewEngine", "FileIndexEngine", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "DragDropKitTests",
            dependencies: ["DragDropKit", "FileIndexEngine", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "CreatorToolsKitTests",
            dependencies: ["CreatorToolsKit", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PanelWindowKitTests",
            dependencies: ["PanelWindowKit", "FileIndexEngine", "TriggerEngine", "StorageSettingsKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AppCoreTests",
            dependencies: [
                "AppCore",
                "FileIndexEngine",
                "TriggerEngine",
                "PanelWindowKit",
                "SystemPermissionsKit",
                "StorageSettingsKit",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
