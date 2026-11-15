// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DeckMix",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DeckMix",
            path: "Sources/DeckMix",
            swiftSettings: [.unsafeFlags(["-Ounchecked"])]
        )
    ]
)
