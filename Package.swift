// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Leash",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LeashCore", targets: ["LeashCore"]),
        .executable(name: "Leash", targets: ["Leash"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .target(
            name: "LeashCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "Leash",
            dependencies: [
                "LeashCore",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            linkerSettings: [
                // Sparkle.framework is embedded in Contents/Frameworks by Scripts/build.sh
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        ),
        .testTarget(
            name: "LeashTests",
            dependencies: ["LeashCore"]
        )
    ]
)
