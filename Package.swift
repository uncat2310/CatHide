// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CatHide",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MosaicCore",
            targets: ["MosaicCore"]
        ),
        .executable(
            name: "CatHide",
            targets: ["CatHide"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", exact: "3.1.0")
    ],
    targets: [
        .target(
            name: "MosaicCore"
        ),
        .executableTarget(
            name: "CatHide",
            dependencies: [
                "MosaicCore",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")
            ],
            path: "Sources/MosaicPen"
        ),
        .executableTarget(
            name: "CatHideOCR",
            dependencies: ["MosaicCore"]
        ),
        .testTarget(
            name: "MosaicCoreTests",
            dependencies: ["MosaicCore"]
        )
    ]
)
