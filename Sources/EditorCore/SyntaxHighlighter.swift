import Foundation
import SwiftTreeSitter
import TreeSitterBash
import TreeSitterC
import TreeSitterCPP
import TreeSitterJava
import TreeSitterLua
import TreeSitterRuby
import TreeSitterGo
import TreeSitterJSON
import TreeSitterJavaScript
import TreeSitterPython
import TreeSitterRust
import TreeSitterSwift
import TreeSitterTSX
import TreeSitterTypeScript

/// Theme-independent classification of a highlighted span.
public enum TokenKind: String, Sendable, CaseIterable {
    case keyword, string, comment, number, constant, type, function, property, attribute, `operator`

    /// Maps a tree-sitter capture name such as `keyword.function` or
    /// `variable.builtin` to a token kind. Returns nil for captures that are
    /// drawn in the default text color (plain variables, punctuation).
    public static func from(captureName: String) -> TokenKind? {
        let parts = captureName.split(separator: ".").map(String.init)
        guard let head = parts.first else { return nil }
        switch head {
        case "keyword", "include", "conditional", "repeat", "exception", "storageclass": return .keyword
        case "string", "character", "escape": return .string
        case "comment", "spell": return parts.count > 1 && parts[1] == "documentation" ? .comment : (head == "spell" ? nil : .comment)
        case "number", "float": return .number
        case "boolean", "constant": return .constant
        case "type", "constructor", "namespace", "module": return .type
        case "function", "method": return .function
        case "property", "field": return .property
        case "attribute", "label", "tag", "embedded": return .attribute
        case "operator": return .operator
        case "variable":
            if parts.count > 1 {
                if parts[1] == "builtin" { return .keyword }
                if parts[1] == "member" { return .property }
            }
            return nil
        default: return nil
        }
    }
}

public struct HighlightToken: Sendable, Equatable {
    public let range: NSRange
    public let kind: TokenKind
    public init(range: NSRange, kind: TokenKind) { self.range = range; self.kind = kind }
}

/// Tree-sitter based highlighter. Parses the whole document per call, which
/// is fast enough (single-digit milliseconds for typical source files) when
/// debounced; see README "Known limitations" for incremental parsing.
public final class SyntaxHighlighter: @unchecked Sendable {
    public static let shared = SyntaxHighlighter()

    let lock = NSLock()
    private var cache: [SourceLanguage: (Language, Query)] = [:]

    public init() {}

    public func supports(_ language: SourceLanguage) -> Bool { language != .plainText }

    /// Highlight tokens for `text`, ordered so later tokens are more specific
    /// and should be painted over earlier ones.
    public func highlight(_ text: String, language: SourceLanguage) -> [HighlightToken] {
        guard language != .plainText else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let (lang, query) = compiled(language) else { return [] }
        let parser = Parser()
        guard (try? parser.setLanguage(lang)) != nil, let tree = parser.parse(text) else { return [] }
        let cursor = query.execute(in: tree)
        let named = cursor.resolve(with: Predicate.Context(string: text)).highlights()
        let length = (text as NSString).length
        var tokens: [HighlightToken] = []
        tokens.reserveCapacity(named.count)
        for n in named {
            guard let kind = TokenKind.from(captureName: n.name) else { continue }
            let r = n.range
            guard r.location >= 0, r.length > 0, NSMaxRange(r) <= length else { continue }
            tokens.append(HighlightToken(range: r, kind: kind))
        }
        return tokens
    }

    /// The kind painted at `offset` after applying `tokens` in order (last wins).
    public static func kind(at offset: Int, in tokens: [HighlightToken]) -> TokenKind? {
        tokens.last { NSLocationInRange(offset, $0.range) }?.kind
    }

    func compiled(_ language: SourceLanguage) -> (Language, Query)? {
        if let c = cache[language] { return c }
        let lang: Language
        let source: String
        switch language {
        case .swift: lang = Language(language: tree_sitter_swift()); source = HighlightQueries.swift
        case .python: lang = Language(language: tree_sitter_python()); source = HighlightQueries.python
        case .javascript: lang = Language(language: tree_sitter_javascript()); source = HighlightQueries.javascript
        case .typescript:
            lang = Language(language: tree_sitter_typescript())
            source = HighlightQueries.typescriptOnly + "\n" + HighlightQueries.javascript
        case .tsx:
            lang = Language(language: tree_sitter_tsx())
            source = HighlightQueries.typescriptOnly + "\n" + HighlightQueries.javascript
        case .json: lang = Language(language: tree_sitter_json()); source = HighlightQueries.json
        case .c: lang = Language(language: tree_sitter_c()); source = HighlightQueries.c
        case .cpp:
            // The C++ queries extend the C ones, as the TypeScript ones extend JavaScript's.
            lang = Language(language: tree_sitter_cpp()); source = HighlightQueries.cppOnly + "\n" + HighlightQueries.c
        case .java: lang = Language(language: tree_sitter_java()); source = HighlightQueries.java
        case .ruby: lang = Language(language: tree_sitter_ruby()); source = HighlightQueries.ruby
        case .shell: lang = Language(language: tree_sitter_bash()); source = HighlightQueries.bash
        case .lua: lang = Language(language: tree_sitter_lua()); source = HighlightQueries.lua
        case .go: lang = Language(language: tree_sitter_go()); source = HighlightQueries.go
        case .rust: lang = Language(language: tree_sitter_rust()); source = HighlightQueries.rust
        case .plainText, .latex: return nil
        }
        guard let query = try? Query(language: lang, data: Data(source.utf8)) else { return nil }
        cache[language] = (lang, query)
        return (lang, query)
    }

    /// Whether the embedded query for `language` compiles against its grammar.
    /// Used by tests to catch query/grammar version drift.
    public func queryCompiles(_ language: SourceLanguage) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return compiled(language) != nil
    }
}

/// Per-document highlighter that keeps a tree-sitter tree and updates it
/// incrementally on each edit, then queries only the requested range
/// (normally the visible lines plus a margin).
///
/// Not thread-safe; use from one thread (the editor uses the main thread,
/// where an incremental reparse of a typical edit takes well under 1 ms).
public final class IncrementalHighlighter {
    public let language: SourceLanguage
    private let parser = Parser()
    private var tree: MutableTree?
    private let query: Query?
    private var text: String = ""

    public init(language: SourceLanguage) {
        self.language = language
        if let (lang, q) = SyntaxHighlighter.shared.compiledLocked(language), (try? parser.setLanguage(lang)) != nil {
            query = q
        } else {
            query = nil
        }
    }

    public var isEnabled: Bool { query != nil }

    /// True after a deferred edit until `reparseIfNeeded` runs.
    public private(set) var needsParse = false

    /// Applies any deferred edits with one incremental reparse.
    public func reparseIfNeeded() {
        guard needsParse, let tree else { return }
        self.tree = parser.parse(tree: tree, readBlock: Self.reader(text as NSString))
        needsParse = false
    }

    /// Full parse, used when a document is opened or replaced.
    public func reset(text: String) {
        self.text = text
        tree = query == nil ? nil : parser.parse(tree: nil as Tree?, readBlock: Self.reader(text as NSString))
    }

    /// Feeds the parser UTF-16 chunks straight from the NSString. (The
    /// String-based reader walks String indices for every chunk, which made
    /// each keystroke's reparse cost grow with the document.)
    static func reader(_ ns: NSString) -> Parser.ReadBlock {
        let length = ns.length
        return { byteOffset, _ in
            let start = byteOffset / 2
            guard start < length else { return nil }
            let n = min(4096, length - start)
            var buffer = [unichar](repeating: 0, count: n)
            ns.getCharacters(&buffer, range: NSRange(location: start, length: n))
            return buffer.withUnsafeBytes { Data($0) }
        }
    }

    /// Records an edit: `range` is the replaced range in the old text (UTF-16)
    /// and `newText` the full text after the edit.
    /// `oldLines` / `newLines` (line indexes before and after the edit) give
    /// tree-sitter real row/column points, which lets it reuse more of the tree.
    public func edit(replacing range: NSRange, with replacementLength: Int, newText: String,
                     oldLines: LineIndex? = nil, newLines: LineIndex? = nil, deferParse: Bool = false) {
        guard query != nil else { return }
        if let tree {
            // Byte offsets are UTF-16 offsets * 2, matching the parser's UTF-16 input.
            func point(_ offset: Int, _ lines: LineIndex?) -> Point {
                guard let lines else { return .zero }
                let line = lines.lineNumber(at: offset)
                return Point(row: UInt32(line - 1), column: UInt32((offset - lines.lineStarts[line - 1]) * 2))
            }
            let newEnd = range.location + replacementLength
            let edit = InputEdit(startByte: range.location * 2,
                                 oldEndByte: NSMaxRange(range) * 2,
                                 newEndByte: newEnd * 2,
                                 startPoint: point(range.location, oldLines),
                                 oldEndPoint: point(NSMaxRange(range), oldLines),
                                 newEndPoint: point(newEnd, newLines))
            tree.edit(edit)
            if deferParse {
                // The edited (stale) tree stays usable for queries; positions
                // are shifted. `reparseIfNeeded` brings it up to date later.
                needsParse = true
                text = newText
                return
            }
            self.tree = parser.parse(tree: tree, readBlock: Self.reader(newText as NSString))
            needsParse = false
        } else {
            self.tree = parser.parse(tree: nil as Tree?, readBlock: Self.reader(newText as NSString))
        }
        text = newText
    }

    /// Tokens intersecting `range`, ordered so later tokens win.
    public func tokens(in range: NSRange) -> [HighlightToken] {
        guard let query, let tree else { return [] }
        let cursor = query.execute(in: tree)
        cursor.setRange(range)
        let named = cursor.resolve(with: Predicate.Context(string: text)).highlights()
        let length = (text as NSString).length
        return named.compactMap { n in
            guard let kind = TokenKind.from(captureName: n.name) else { return nil }
            let r = n.range
            guard r.length > 0, NSMaxRange(r) <= length else { return nil }
            return HighlightToken(range: r, kind: kind)
        }
    }
}

extension SyntaxHighlighter {
    func compiledLocked(_ language: SourceLanguage) -> (Language, Query)? {
        lock.lock(); defer { lock.unlock() }
        return compiled(language)
    }
}
