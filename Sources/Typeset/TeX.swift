import Foundation
import GitKit

/// Compiles LaTeX with whichever engine is installed (Tectonic preferred:
/// it fetches packages on demand; then latexmk, then pdflatex), into a cache
/// folder, never next to the source, so the project stays clean.
public enum TeX {
    public enum Engine: Equatable, Sendable {
        case tectonic(URL), latexmk(URL), pdflatex(URL)
        public var name: String {
            switch self { case .tectonic: "Tectonic"; case .latexmk: "latexmk"; case .pdflatex: "pdfLaTeX" }
        }
    }

    public struct Issue: Equatable, Sendable {
        public var line: Int?
        public var message: String
        public init(line: Int?, message: String) { self.line = line; self.message = message }
    }

    public struct Result: Sendable {
        public var pdf: URL?
        public var log: String
        public var issues: [Issue]
        public var engine: Engine
        public var succeeded: Bool { pdf != nil }
        public init(pdf: URL?, log: String, issues: [Issue], engine: Engine) {
            self.pdf = pdf; self.log = log; self.issues = issues; self.engine = engine
        }
    }

    public static let searchDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/Library/TeX/texbin", "/usr/bin"]

    /// The first engine found in the usual places (GUI apps get a short PATH).
    public static func findEngine(in dirs: [String] = searchDirs) -> Engine? {
        func find(_ name: String) -> URL? {
            for d in dirs {
                let u = URL(fileURLWithPath: d).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: u.path) { return u }
            }
            return nil
        }
        if let u = find("tectonic") { return .tectonic(u) }
        if let u = find("latexmk") { return .latexmk(u) }
        if let u = find("pdflatex") { return .pdflatex(u) }
        return nil
    }

    /// Where a document's build goes: ~/Library/Caches/Kaimara/latex/<hash of its path>.
    public static func buildDirectory(for source: URL) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var h: UInt64 = 1469598103934665603
        for b in source.standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return caches.appendingPathComponent("Kaimara/latex/" + String(h, radix: 36))
    }

    /// Compiles `text` (the editor's current text, saved or not) as if it were
    /// the file at `source`: \input and images resolve from the file's folder.
    public static func compile(_ text: String, source: URL, engine: Engine, timeout: TimeInterval = 120) async throws -> Result {
        let out = buildDirectory(for: source)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let name = source.deletingPathExtension().lastPathComponent
        let tex = out.appendingPathComponent(name + ".tex")
        let pdf = out.appendingPathComponent(name + ".pdf")
        try Data(text.utf8).write(to: tex, options: .atomic)
        try? FileManager.default.removeItem(at: pdf)
        let dir = source.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (searchDirs + [(env["PATH"] ?? "")]).joined(separator: ":")
        // Inputs and graphics from the source folder (the trailing ':' keeps the defaults).
        env["TEXINPUTS"] = dir.path + "//:"
        let exe: URL, args: [String]
        switch engine {
        case .tectonic(let u):
            exe = u; args = ["--outdir", out.path, "-Z", "search-path=\(dir.path)", "--keep-logs", "--synctex", tex.path]
        case .latexmk(let u):
            exe = u; args = ["-pdf", "-interaction=nonstopmode", "-halt-on-error", "-synctex=1", "-outdir=\(out.path)", tex.path]
        case .pdflatex(let u):
            exe = u; args = ["-interaction=nonstopmode", "-halt-on-error", "-synctex=1", "-output-directory=\(out.path)", tex.path]
        }
        let r = try await Task.detached {
            try ProcessRunner.run(exe, arguments: args, currentDirectory: dir, environment: env, timeout: timeout)
        }.value
        var log = r.stdoutString + r.stderrString
        if let file = try? String(contentsOf: out.appendingPathComponent(name + ".log"), encoding: .utf8) { log += "\n" + file }
        let ok = r.status == 0 && FileManager.default.fileExists(atPath: pdf.path)
        return Result(pdf: ok ? pdf : nil, log: log, issues: parseIssues(log), engine: engine)
    }

    /// Errors from a TeX log: Tectonic's "error: file.tex:12: message" lines,
    /// and TeX's "! message" followed by "l.12 ..." lines.
    public static func parseIssues(_ log: String) -> [Issue] {
        var issues: [Issue] = []
        let lines = log.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let l = lines[i]
            if l.hasPrefix("error: ") {
                let rest = String(l.dropFirst(7))
                let parts = rest.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3, parts[0].hasSuffix(".tex"), let n = Int(parts[1]) {
                    issues.append(Issue(line: n, message: parts[2].trimmingCharacters(in: .whitespaces)))
                } else if !rest.hasPrefix("halted on potentially-recoverable error") {
                    issues.append(Issue(line: nil, message: rest.trimmingCharacters(in: .whitespaces)))
                }
            } else if l.hasPrefix("! ") {
                let message = String(l.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                var line: Int?
                for j in (i + 1)..<min(lines.count, i + 12) where lines[j].hasPrefix("l.") {
                    let digits = lines[j].dropFirst(2).prefix { $0.isNumber }
                    line = Int(digits); break
                }
                issues.append(Issue(line: line, message: message))
            }
            i += 1
        }
        // The same error often appears in both the console output and the log file.
        var seen = Set<String>()
        return issues.filter { seen.insert("\($0.line ?? -1)|\($0.message)").inserted }
    }
}
