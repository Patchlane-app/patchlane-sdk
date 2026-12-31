// swift-tools-version: 5.9
import Foundation
import PackageDescription

// Flutter 3.41 and later put a FlutterFramework package next to this one, and
// expect plugins to depend on it. Flutter 3.38 and earlier have none: Xcode
// finds the framework through the app's own search paths there.
// This folder is a link, so its parent is cut from the path: ".." would follow
// the link.
let hasFlutterPackage = FileManager.default.fileExists(
    atPath: (Context.packageDirectory as NSString).deletingLastPathComponent
        + "/FlutterFramework")

let package = Package(
    name: "patchlane_flutter",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "patchlane-flutter", targets: ["patchlane_flutter"])
    ],
    dependencies: hasFlutterPackage
        ? [.package(name: "FlutterFramework", path: "../FlutterFramework")]
        : [],
    targets: [
        .target(
            name: "patchlane_flutter",
            dependencies: hasFlutterPackage
                ? [.product(name: "FlutterFramework", package: "FlutterFramework")]
                : []
        )
    ]
)
