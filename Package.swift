// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PhotoImport",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "iOSPhotoImport", targets: ["PhotoImport"])
    ],
    dependencies: [
        // Shared "Graphite & Ember" theme, components and build scripts.
        .package(url: "https://github.com/jammastergirish/GraphiteEmber.git", from: "1.1.0")
    ],
    targets: [
        // Everything that touches the phone or the disk. No UI, so it can be tested.
        .target(
            name: "PhotoImportCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PhotoImport",
            dependencies: [
                "PhotoImportCore",
                .product(name: "GraphiteEmber", package: "GraphiteEmber")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PhotoImportCoreTests",
            dependencies: ["PhotoImportCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
