// swift-tools-version:5.9
// แอป WL Karaoke N สำหรับ Mac — สร้างด้วย scripts/build_app.sh (ต้องดึงไลบรารีไว้ใน vendor/ ก่อน)
import PackageDescription

let root = Context.packageDirectory
let vendor = root + "/vendor"

let package = Package(
  name: "WLKaraokeN",
  platforms: [.macOS("14.4")],
  targets: [
    .target(
      name: "CSupport",
      path: "Sources/CSupport",
      cSettings: [
        .unsafeFlags([
          "-I\(vendor)/onnxruntime/include",
          "-I\(vendor)/whisper/include",
          "-O2",
        ]),
      ]
    ),
    .executableTarget(
      name: "WLKaraokeN",
      dependencies: ["CSupport"],
      path: "Sources/WLKaraokeN",
      swiftSettings: [.unsafeFlags(["-Ounchecked"])],
      linkerSettings: [
        .unsafeFlags([
          "-L\(vendor)/onnxruntime/lib",
          "-L\(vendor)/whisper/lib",
          "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        ]),
        .linkedLibrary("onnxruntime"),
        .linkedLibrary("whisper"),
        .linkedLibrary("ggml"),
        .linkedLibrary("ggml-base"),
        .linkedLibrary("ggml-cpu"),
        .linkedLibrary("ggml-metal"),
        .linkedLibrary("ggml-blas"),
        .linkedLibrary("c++"),
        .linkedFramework("Accelerate"),
        .linkedFramework("Metal"),
        .linkedFramework("MetalKit"),
        .linkedFramework("Foundation"),
        .linkedFramework("CoreAudio"),
        .linkedFramework("AudioToolbox"),
        .linkedFramework("AVFoundation"),
      ]
    ),
  ]
)
