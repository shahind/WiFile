// swift-tools-version:5.9
// WiFile for macOS. The engine (WiFileCore) speaks the same UDP/TCP protocol as the
// Windows app, so Macs and PCs share one folder and one chat.
import PackageDescription

let package = Package(
    name: "WiFile",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "WiFileCore", path: "Sources/WiFileCore"),
        .executableTarget(name: "WiFile", dependencies: ["WiFileCore"], path: "Sources/WiFile"),
        .executableTarget(name: "WiFileTests", dependencies: ["WiFileCore"], path: "Tests/WiFileTests"),
    ]
)
