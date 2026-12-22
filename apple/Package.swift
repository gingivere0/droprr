// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DroprrCore",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "DroprrCore", targets: ["DroprrCore"]),
    ],
    targets: [
        .target(
            name: "DroprrCore",
            path: "Shared",
            exclude: ["Brand.xcassets"]
        ),
        .testTarget(
            name: "DroprrCoreTests",
            dependencies: ["DroprrCore"],
            path: "Tests/DroprrCoreTests"
        ),
    ]
)
