import Foundation

/// Languages the editor knows how to highlight. Detection is by file name.
public enum SourceLanguage: String, CaseIterable, Sendable {
    case swift, python, javascript, typescript, tsx, json, c, cpp, java, ruby, shell, lua, go, rust, latex
    case plainText

    public static func detect(fileName: String) -> SourceLanguage {
        let base = (fileName as NSString).lastPathComponent
        switch base {
        case "composer.lock", "Pipfile.lock", "flake.lock", ".eslintrc", ".babelrc", ".prettierrc", ".swcrc":
            return .json
        default: break
        }
        let ext = (base as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .swift
        case "py", "pyi": return .python
        case "js", "mjs", "cjs", "jsx": return .javascript
        case "ts", "mts", "cts": return .typescript
        case "tsx": return .tsx
        case "json", "jsonc", "geojson", "webmanifest", "resolved": return .json
        case "c", "h": return .c
        case "cpp", "cc", "cxx", "c++", "cp", "hpp", "hh", "hxx", "h++", "mm", "ino": return .cpp
        case "java": return .java
        case "rb", "rake", "gemspec": return .ruby
        case "sh", "bash", "zsh", "command": return .shell
        case "lua", "rockspec": return .lua
        case "go": return .go
        case "rs": return .rust
        case "tex", "ltx", "latex", "sty", "cls": return .latex
        default: return .plainText
        }
    }

    /// Best guess from the first bytes of a file the name didn't identify:
    /// a `#!` line names the interpreter; text that opens with `{` or `[`
    /// and parses as JSON is JSON. Cheap: looks at most 64 KB.
    public static func sniff(_ text: String) -> SourceLanguage {
        let head = text.prefix(65_536)
        if head.hasPrefix("#!") {
            let line = head.prefix { $0 != "\n" }
            if line.contains("python") { return .python }
            if line.contains("node") || line.contains("deno") || line.contains("bun") { return .javascript }
            if line.contains("ruby") { return .ruby }
            if line.contains("lua") { return .lua }
            if line.hasSuffix("sh") || line.contains("sh ") || line.contains("bash") || line.contains("zsh") { return .shell }
            return .plainText
        }
        let trimmed = head.drop { $0.isWhitespace }
        guard let first = trimmed.first, first == "{" || first == "[" else { return .plainText }
        if text.utf8.count <= 65_536,
           (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil {
            return .json
        }
        // Large file: trust a JSON-looking opening (`{"` or `[` + value).
        let next = trimmed.dropFirst().drop { $0.isWhitespace }.first
        if first == "{", next == "\"" || next == "}" { return .json }
        if first == "[", let n = next, "[{\"]0123456789-tfn".contains(n) { return .json }
        return .plainText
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
        case .cpp: "C++"
        case .java: "Java"
        case .ruby: "Ruby"
        case .shell: "Shell"
        case .lua: "Lua"
        case .go: "Go"
        case .rust: "Rust"
        case .latex: "LaTeX"
        case .plainText: "Plain Text"
        }
    }
}
