// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Bloomin8",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Bloomin8Widget", targets: ["Bloomin8Widget"]),
        .executable(name: "Bloomin8App", targets: ["Bloomin8App"])
    ],
    targets: [
        // Everything that isn't tied to a particular presentation: the device
        // client, the photo/content controller, settings, BLE wake, and the
        // generated content sources. Shared verbatim by the menu bar widget
        // and the windowed app so fixes land once.
        .target(
            name: "Bloomin8Core",
            path: "Sources/Bloomin8Core"
        ),
        // A thin C wrapper over the ONNX Runtime library, which is loaded at
        // run time rather than linked (see FaceRuntime.h).
        .target(
            name: "CFaceRuntime",
            path: "Sources/CFaceRuntime",
            cSettings: [.headerSearchPath("ort")]
        ),
        // On-device face finding and matching for the People feature. App only.
        .target(
            name: "Bloomin8Faces",
            dependencies: ["Bloomin8Core", "CFaceRuntime"],
            path: "Sources/Bloomin8Faces"
        ),
        // The face worker: a helper process that locks itself out of the
        // network, then finds and fingerprints faces for the app.
        .executableTarget(
            name: "Bloomin8FaceWorker",
            dependencies: ["Bloomin8Core", "Bloomin8Faces", "CFaceRuntime"],
            path: "Sources/Bloomin8FaceWorker"
        ),
        // The menu bar widget: status item + transient popover.
        .executableTarget(
            name: "Bloomin8Widget",
            dependencies: ["Bloomin8Core"],
            path: "Sources/Bloomin8Widget"
        ),
        // The full window app: sidebar + gallery grid.
        .executableTarget(
            name: "Bloomin8App",
            dependencies: ["Bloomin8Core", "Bloomin8Faces"],
            path: "Sources/Bloomin8App"
        )
    ]
)
