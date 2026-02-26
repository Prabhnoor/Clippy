// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClipboardToolbar",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "ClipboardToolbar", targets: ["ClipboardToolbar"])
    ],
    targets: [
        .executableTarget(
            name: "ClipboardToolbar",
            path: "Sources/ClipboardToolbar"
        )
    ]
)
