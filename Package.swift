// swift-tools-version: 5.9
import Foundation
import PackageDescription

// Decode-only FFmpeg written by scripts/build-ffmpeg.sh into ThirdParty/ffmpeg.
// The path follows this manifest, so the package builds from any directory.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let ffmpegRoot = packageRoot + "/ThirdParty/ffmpeg"
let ffmpegIncludes = [
    "-I\(ffmpegRoot)/include",
]
let ffmpegLibs = [
    "-L\(ffmpegRoot)/lib",
    "-lavformat",
    "-lavcodec",
    "-lswscale",
    "-lswresample",
    "-lavutil",
    "-Xlinker", "-rpath", "-Xlinker", "\(ffmpegRoot)/lib",
]

let package = Package(
    name: "ThePlayer",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ThePlayer", targets: ["ThePlayer"]),
    ],
    targets: [
        .target(
            name: "CPlayer",
            path: "Sources/CPlayer",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(ffmpegIncludes),
            ]
        ),
        .executableTarget(
            name: "ThePlayer",
            dependencies: ["CPlayer"],
            path: "Sources/ThePlayer",
            linkerSettings: [
                .unsafeFlags(ffmpegLibs + [
                    "-framework", "CoreFoundation",
                    "-framework", "CoreVideo",
                    "-framework", "VideoToolbox",
                ]),
            ]
        ),
    ]
)
