// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "chapscreen",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "chapscreen",
            path: "Sources/chapscreen",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("AppKit"),
            ]
        )
    ]
)
