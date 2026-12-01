// swift-tools-version: 6.0
import PackageDescription

// One package, layered targets:
//
//   KaimaraApp (executable, SwiftUI + AppKit; SwiftTerm for the terminal panel)
//     -> Agent       tool loop, workspace tools, review, cost meter
//          -> Providers   ChatProvider + Anthropic / OpenAI-compatible / Gemini / Claude Code
//          -> GitKit      git CLI wrapper, porcelain v2 parsing, hidden-ref checkpoints
//     -> EditorCore  text helpers + tree-sitter highlighting
//     -> Debugger    Debug Adapter Protocol client and session (lldb-dap, debugpy)
//     -> Tracing     whole-run traces (Code Trace tracers: Python, C/C++ via LLDB, Java via JDI) and their viewer
//     -> Typeset     LaTeX builds (Tectonic / latexmk / pdflatex) and error parsing
//
// Every library target is covered by `swift test`; the app target stays thin.
let package = Package(
    name: "Kaimara",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Kaimara", targets: ["KaimaraApp"]),
        .library(name: "EditorCore", targets: ["EditorCore"]),
        .library(name: "GitKit", targets: ["GitKit"]),
        .library(name: "Providers", targets: ["Providers"]),
        .library(name: "Agent", targets: ["Agent"]),
        .library(name: "Themes", targets: ["Themes"]),
        .library(name: "MarkdownRender", targets: ["MarkdownRender"]),
        .library(name: "PDFTone", targets: ["PDFTone"]),
        .library(name: "Typeset", targets: ["Typeset"]),
        .library(name: "Debugger", targets: ["Debugger"]),
        .library(name: "Tracing", targets: ["Tracing"]),
    ],
    dependencies: [
        // Grammars pinned to the tree-sitter ABI 14 releases that match
        // SwiftTreeSitter 0.9's runtime (tree-sitter 0.23.x).
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter", exact: "0.9.0"),
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.4-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-python", exact: "0.23.6"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-javascript", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", exact: "0.24.8"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c", exact: "0.23.6"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.23.3"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-java", exact: "0.23.5"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-ruby", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-bash", exact: "0.23.3"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-lua", exact: "0.3.0"),
        // CommonMark + GFM parser (tables, task lists, strikethrough) for the native preview.
        .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.7.3"),
        // VT100/xterm emulator and AppKit view for the terminal panel.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.11.2"),
    ],
    targets: [
        .target(
            name: "EditorCore",
            dependencies: [
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
                .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
                .product(name: "TreeSitterC", package: "tree-sitter-c"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterJava", package: "tree-sitter-java"),
                .product(name: "TreeSitterRuby", package: "tree-sitter-ruby"),
                .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
                .product(name: "TreeSitterLua", package: "tree-sitter-lua"),
            ]
        ),
        .target(name: "GitKit"),
        .target(name: "Themes", resources: [.copy("Themes")]),
        .target(name: "PDFTone"),
        .target(name: "Typeset", dependencies: ["GitKit"]),
        .target(
            name: "MarkdownRender",
            dependencies: ["EditorCore", .product(name: "Markdown", package: "swift-markdown")]
        ),
        .target(name: "Providers"),
        .target(name: "Debugger"),
        .target(name: "Tracing", resources: [.copy("Resources/Tracers"), .copy("Resources/viewer.html")]),
        .target(name: "Agent", dependencies: ["GitKit", "Providers"]),
        .executableTarget(
            name: "KaimaraApp",
            dependencies: ["EditorCore", "GitKit", "Providers", "Agent", "Themes", "MarkdownRender", "PDFTone", "Typeset", "Debugger", "Tracing",
                           .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
        .testTarget(name: "GitKitTests", dependencies: ["GitKit"]),
        .testTarget(name: "ThemesTests", dependencies: ["Themes"]),
        .testTarget(name: "PDFToneTests", dependencies: ["PDFTone"]),
        .testTarget(name: "TypesetTests", dependencies: ["Typeset"]),
        .testTarget(name: "MarkdownRenderTests", dependencies: ["MarkdownRender", "EditorCore"]),
        .testTarget(
            name: "ProvidersTests",
            dependencies: ["Providers"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "DebuggerTests", dependencies: ["Debugger"]),
        .testTarget(name: "TracingTests", dependencies: ["Tracing"]),
        .testTarget(name: "AgentTests", dependencies: ["Agent", "GitKit", "Providers"]),
    ]
)
