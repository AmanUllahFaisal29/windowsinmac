// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WinMac",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "WinMac", path: "Sources/WinMac")
    ]
)
