import Foundation

/// Languages the editor knows how to highlight. Detection is by file name.
public enum SourceLanguage: String, CaseIterable, Sendable {
    case swift, python, javascript, typescript, tsx, json, c, go, rust
    case plainText

    public static func detect(fileName: String) -> SourceLanguage {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .swift
        case "py", "pyi": return .python
        case "js", "mjs", "cjs", "jsx": return .javascript
        case "ts", "mts", "cts": return .typescript
        case "tsx": return .tsx
        case "json", "jsonc": return .json
        case "c", "h": return .c
        case "go": return .go
        case "rs": return .rust
        default: return .plainText
        }
    }

    public var displayName: String {
        switch self {
        case .swift: "Swift"
        case .python: "Python"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .tsx: "TSX"
        case .json: "JSON"
        case .c: "C"
        case .go: "Go"
        case .rust: "Rust"
        case .plainText: "Plain Text"
        }
    }
}
