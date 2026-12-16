// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TazaVoice",
    platforms: [.macOS("14.2")],
    targets: [
        .executableTarget(name: "TazaVoice", path: "Sources/TazaVoice")
    ]
)
