// swift-tools-version:5.9
import PackageDescription

// Lasso is split into targets so each part builds and tests on its own:
//   LassoCore     shared models, geometry and settings (no UI)
//   LassoRender   the Metal effects: frozen screen, glowing strokes, ripples, edge glow
//   LassoVoice    microphone, live captions, ChatGPT / OpenAI / on-device transcription
//   LassoOutput   screenshots, the annotated export, pasteboard and history
//   LassoInspect  names what a mark points at through Accessibility (element, page URL)
//   LassoOverlay  the full-screen overlay, input and the session state machine
//   Lasso         the XNotch extension: hotkey, notch page, settings, permissions
let package = Package(
    name: "Lasso",
    platforms: [.macOS(.v14)],
    products: [
        // An extension is a loadable bundle, so its product is a dynamic library.
        .library(name: "Lasso", type: .dynamic, targets: ["Lasso"])
    ],
    dependencies: [
        .package(path: "../../Kit")
    ],
    targets: [
        .target(name: "LassoCore"),
        .target(name: "LassoRender", dependencies: ["LassoCore"]),
        .target(name: "LassoVoice", dependencies: ["LassoCore"]),
        .target(name: "LassoOutput", dependencies: ["LassoCore"]),
        .target(name: "LassoInspect", dependencies: ["LassoCore"]),
        .target(name: "LassoOverlay", dependencies: ["LassoCore", "LassoRender", "LassoVoice", "LassoOutput", "LassoInspect"]),
        .target(name: "Lasso", dependencies: [
            .product(name: "XNotchKit", package: "Kit"),
            "LassoCore", "LassoRender", "LassoVoice", "LassoOutput", "LassoInspect", "LassoOverlay"
        ]),
        // Renders the effects offscreen to PNG frames, for tuning them without a screen.
        .executableTarget(name: "LassoPreview", dependencies: ["LassoCore", "LassoRender", "LassoOverlay", "LassoOutput"], path: "Tools/LassoPreview"),
        .testTarget(name: "LassoCoreTests", dependencies: ["LassoCore"]),
        .testTarget(name: "LassoVoiceTests", dependencies: ["LassoCore", "LassoVoice"]),
        .testTarget(name: "LassoOutputTests", dependencies: ["LassoCore", "LassoOutput"]),
        .testTarget(name: "LassoInspectTests", dependencies: ["LassoCore", "LassoInspect"])
    ]
)
