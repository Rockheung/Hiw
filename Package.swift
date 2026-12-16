// swift-tools-version:5.9
import PackageDescription

// FFmpeg(LGPL)은 scripts/build-ffmpeg.sh 로 vendor/ffmpeg 에 먼저 빌드해야 한다.
let ff = Context.packageDirectory + "/vendor/ffmpeg"
let ffSwift: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-I\(ff)/include"])]
let ffLink: [LinkerSetting] = [.unsafeFlags(["-L\(ff)/lib",
    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
    "-Xlinker", "-rpath", "-Xlinker", "\(ff)/lib"])]

let package = Package(
    name: "Hiw",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CFFmpeg", path: "Sources/CFFmpeg"),
        .executableTarget(name: "Hiw", dependencies: ["CFFmpeg"], path: "Sources/Hiw",
            swiftSettings: ffSwift, linkerSettings: ffLink),
        .testTarget(name: "HiwTests", dependencies: ["Hiw"], path: "Tests/HiwTests",
            swiftSettings: ffSwift, linkerSettings: ffLink),
    ]
)
