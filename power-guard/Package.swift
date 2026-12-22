// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PowerGuard",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PowerGuard", targets: ["PowerGuard"])
    ],
    targets: [
        .executableTarget(
            name: "PowerGuard",
            path: "Sources/PowerGuard",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreAudio")
            ]
        )
    ]
)
