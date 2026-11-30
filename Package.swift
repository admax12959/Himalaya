// swift-tools-version: 6.0
import PackageDescription

let librarySwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault")
]

let appSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny")
]

let package = Package(
    name: "Himalaya",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "HimalayaCore", targets: ["HimalayaCore"]),
        .library(name: "HimalayaInfra", targets: ["HimalayaInfra"]),
        .library(name: "HimalayaDesign", targets: ["HimalayaDesign"]),
        .executable(name: "Himalaya", targets: ["HimalayaApp"])
    ],
    targets: [
        .target(
            name: "HimalayaCore",
            path: "Sources/HimalayaCore",
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "HimalayaInfra",
            dependencies: ["HimalayaCore"],
            path: "Sources/HimalayaInfra",
            swiftSettings: librarySwiftSettings
        ),
        .target(
            name: "HimalayaDesign",
            dependencies: ["HimalayaCore"],
            path: "Sources/HimalayaDesign",
            swiftSettings: librarySwiftSettings
        ),
        .executableTarget(
            name: "HimalayaApp",
            dependencies: [
                "HimalayaCore",
                "HimalayaInfra",
                "HimalayaDesign"
            ],
            path: "Sources/HimalayaApp",
            swiftSettings: appSwiftSettings
        ),
        .testTarget(
            name: "HimalayaFormalTests",
            dependencies: ["HimalayaCore"],
            path: "Tests/HimalayaFormalTests",
            swiftSettings: appSwiftSettings
        ),
        .testTarget(
            name: "HimalayaPropertyTests",
            dependencies: [
                "HimalayaCore",
                "HimalayaInfra",
                "HimalayaDesign"
            ],
            path: "Tests/HimalayaPropertyTests",
            swiftSettings: appSwiftSettings
        ),
        .testTarget(
            name: "HimalayaE2ETests",
            dependencies: [
                "HimalayaCore",
                "HimalayaInfra"
            ],
            path: "Tests/HimalayaE2ETests",
            swiftSettings: appSwiftSettings
        )
    ]
)
