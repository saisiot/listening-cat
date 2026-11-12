// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MyRecorder",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "RecorderCore", targets: ["RecorderCore"]),
        .library(name: "RecorderCapture", targets: ["RecorderCapture"]),
        .executable(name: "my-recorder", targets: ["RecorderApp"]),
        .executable(name: "recorder-lab", targets: ["RecorderLab"]),
        .executable(name: "speech-probe", targets: ["SpeechProbe"]),
        .executable(name: "overlay-probe", targets: ["OverlayProbe"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "RecorderCore", dependencies: ["CSQLite"]),
        .target(name: "RecorderAudioBridge", publicHeadersPath: "include", linkerSettings: [.linkedFramework("AVFAudio")]),
        .target(name: "RecorderCapture", dependencies: ["RecorderCore", "RecorderAudioBridge"]),
        .executableTarget(name: "RecorderApp", dependencies: ["RecorderCapture", "RecorderCore"]),
        .executableTarget(name: "RecorderLab", dependencies: ["RecorderCore"]),
        .executableTarget(name: "SpeechProbe"),
        .executableTarget(name: "OverlayProbe"),
        .testTarget(name: "RecorderCoreTests", dependencies: ["RecorderCore"]),
        .testTarget(name: "RecorderCaptureTests", dependencies: ["RecorderCapture", "RecorderCore", "RecorderAudioBridge"]),
        .testTarget(name: "RecorderUITests", dependencies: ["RecorderApp", "RecorderCapture", "RecorderCore"]),
    ]
)
