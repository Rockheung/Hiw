// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "Hiw",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "Hiw", path: "Sources/Hiw")]
)
