// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "MonoKitty",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "MonoKitty", targets: ["MonoKitty"])
    ],
    targets: [
        .target(name: "MonoKitty"),
        .testTarget(name: "MonoKittyTests", dependencies: ["MonoKitty"])
    ]
)
