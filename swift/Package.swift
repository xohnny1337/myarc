// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MyArc",
    platforms: [.macOS("15.4")], // WKWebExtension needs 15.4
    targets: [
        .executableTarget(
            name: "MyArc",
            path: "Sources/MyArc",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
