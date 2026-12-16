// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TinyMail",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "TinyMail",
            path: "Sources/TinyMail"
        )
    ]
)
