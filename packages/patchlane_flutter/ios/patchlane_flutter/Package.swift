// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "patchlane_flutter",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "patchlane-flutter", targets: ["patchlane_flutter"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "patchlane_flutter",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
