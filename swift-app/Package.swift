// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Dash",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "Dash", targets: ["Dash"]),
        .executable(name: "dash-hands", targets: ["DashHands"]),
        .executable(name: "dash-ocr", targets: ["DashOCR"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "0.18.0"),
        .package(url: "https://github.com/paean-ai/silero-vad-swift.git", exact: "1.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "Dash",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "SileroVAD", package: "silero-vad-swift"),
            ],
            path: "Sources/Dash"
        ),
        .executableTarget(
            name: "DashHands",
            path: "Sources/DashHands",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .executableTarget(
            name: "DashOCR",
            path: "Sources/DashOCR",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Vision"),
                .linkedFramework("ImageIO"),
            ]
        ),
    ]
)
