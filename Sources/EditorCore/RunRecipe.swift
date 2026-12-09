import Foundation

/// How to run a source file: the shell command for its language, to be run
/// in the file's own folder. Compiled languages build into a temporary folder
/// so nothing is left beside the source.
public enum RunRecipe {
    /// What a file needs in order to run.
    public struct Recipe: Equatable, Sendable {
        /// The command, as shown above the output.
        public let command: String
        /// The command as printed above the output: a compiled language's build folder is
        /// written `$TMPDIR`, the step that makes it is left out, and plain names are unquoted.
        public var shown: String {
            command.replacingOccurrences(of: "mkdir -p \(RunRecipe.out) && ", with: "").replacingOccurrences(of: RunRecipe.out, with: "$TMPDIR")
                // Quotes the shell needs only for unusual names are not shown around plain ones.
                .replacingOccurrences(of: "'([A-Za-z0-9_.+-]+)'", with: "$1", options: .regularExpression)
        }
        /// The program it starts with (`python3`, `cc`), nil for a `#!` line.
        public let tool: String?
        /// The tool's everyday name ("Python", "Node.js").
        public let name: String
        /// A command that installs the tool.
        public let install: String

        /// Tools Kaimara can download into its own folder when this one is
        /// missing (names in the mise registry); empty when it cannot.
        public let managed: [String]
        /// The tool comes with Apple's Command Line Tools.
        public var isApple: Bool { tool.map { ["cc", "c++", "swift"].contains($0) } ?? false }

        /// The command guarded by a check that the tool exists, so a missing
        /// one gives a plain sentence (and exit status 127) in place of the
        /// shell's "command not found" or macOS's placeholder programs.
        public var script: String { script(toolchains: nil) }

        /// As `script`, and when the tool is missing from the Mac but was
        /// installed by Kaimara into `toolchains`, runs with that one. A missing
        /// tool Kaimara could install exits with `RunRecipe.installable`, one
        /// from Apple's tools with `RunRecipe.needsAppleTools`.
        public func script(toolchains: String?) -> String {
            guard let tool else { return command }
            let found = "if { \(RunRecipe.check(tool)); }; then \(command)\n"
            func fail(_ text: String, _ status: Int32) -> String {
                "else printf '\\033[33m%s\\033[0m\\n' \(RunRecipe.quote(text)); exit \(status); fi"
            }
            if isApple {
                return found + fail("\(name) isn't installed on this Mac. Click “Install Apple's Tools” above the editor: macOS asks to download them. When it has finished, run again.", RunRecipe.needsAppleTools)
            }
            guard let toolchains, !managed.isEmpty else {
                return found + fail("\(name) isn't installed on this Mac (no \(tool) found). To install it:  \(install)", 127)
            }
            let present = managed.map { "[ -d \(RunRecipe.quote(toolchains + "/data/installs/" + $0)) ]" }.joined(separator: " && ")
            return RunRecipe.mise(toolchains) + found
                + "elif [ -x \"$M\" ] && \(present); then cm exec -- /bin/zsh -c \(RunRecipe.quote(command))\n"
                + fail("\(name) isn't installed on this Mac. Click “Install \(name)” above the editor and Kaimara downloads it into its own folder; nothing else on the Mac is changed.", RunRecipe.installable)
        }

        /// Downloads the tool installer (mise) if Kaimara does not have it yet,
        /// then the tools, all inside `toolchains`.
        public func installScript(toolchains: String) -> String { RunRecipe.installScript(tools: managed, toolchains: toolchains) }
    }

    /// Downloads the installer (mise) if Kaimara does not have it yet, then
    /// `tools` (registry names), all inside `toolchains`.
    public static func installScript(tools: [String], toolchains: String) -> String {
        let d = quote(toolchains)
        // The installer is fetched by its current version number, and fetched again when Kaimara's
        // copy is older: the site's "mise-latest-…" files are not kept current (in December 2026
        // they still held the October 2025 release, which cannot install today's Python).
        // They remain the fallback when the version number cannot be read.
        return "set -e; set -o pipefail; mkdir -p \(d)\n" + mise(toolchains)
            + "[ \"$(uname -m)\" = x86_64 ] && a=x64 || a=arm64\n"
            + "v=$(curl -fsSL --max-time 15 https://mise.jdx.dev/VERSION 2>/dev/null | tr -d '[:space:]' || true)\n"
            + "case \"$v\" in [0-9][0-9][0-9][0-9].*) u=\"https://mise.jdx.dev/v$v/mise-v$v-macos-$a.tar.gz\";; *) v=; u=\"https://mise.jdx.dev/mise-latest-macos-$a.tar.gz\";; esac\n"
            + "have=$({ [ -x \"$M\" ] && \"$M\" --version 2>/dev/null | cut -d' ' -f1; } || true)\n"
            + "if [ ! -x \"$M\" ] || { [ -n \"$v\" ] && [ \"$have\" != \"$v\" ]; }; then echo 'Getting the installer (mise)…'; "
            + "curl -fL --progress-bar \"$u\" | tar -xz -C \(d); fi\n"
            + "cm use -g \(tools.map { $0 + "@latest" }.joined(separator: " "))"
    }

    /// Exit statuses of `Recipe.script(toolchains:)` for a missing tool.
    public static let installable: Int32 = 197
    public static let needsAppleTools: Int32 = 198

    /// Shell lines defining `$M` (Kaimara's own mise) and `cm`, which runs it
    /// against Kaimara's folder only: a mise the user has is left alone, and
    /// Rust's rustup and cargo homes, which default to the home folder, stay inside too.
    public static func mise(_ toolchains: String) -> String {
        func q(_ sub: String) -> String { quote(toolchains + "/" + sub) }
        return "M=\(q("mise/bin/mise"))\n"
            + "cm() { MISE_DATA_DIR=\(q("data")) MISE_CACHE_DIR=\(q("cache")) MISE_CONFIG_DIR=\(q("config")) MISE_STATE_DIR=\(q("state")) MISE_RUSTUP_HOME=\(q("data/rustup")) MISE_CARGO_HOME=\(q("data/cargo")) MISE_YES=1 \"$M\" \"$@\"; }\n"
    }

    /// The languages Kaimara can install, as shown in Settings: the name in the
    /// mise registry, the everyday name, and what else it needs.
    public static let languages: [(tool: String, name: String, requires: [String])] = [
        ("python", "Python", []), ("node", "Node.js", []), ("java", "Java", []), ("go", "Go", []),
        ("rust", "Rust", []), ("zig", "Zig", []), ("kotlin", "Kotlin", ["java"]), ("scala", "Scala", ["java"]),
        ("groovy", "Groovy", ["java"]), ("julia", "Julia", []), ("lua", "Lua", []), ("dart", "Dart", []),
        ("crystal", "Crystal", []), ("nim", "Nim", []), ("powershell", "PowerShell", []),
    ]

    /// What Kaimara installs for a missing tool. Only tools whose install was
    /// tried on a Mac without them.
    static let managed: [String: [String]] = [
        "python3": ["python"], "node": ["node"], "npx": ["node"], "javac": ["java"], "go": ["go"],
        "rustc": ["rust"], "zig": ["zig"], "kotlinc": ["java", "kotlin"], "scala": ["java", "scala"],
        "groovy": ["java", "groovy"], "julia": ["julia"], "lua": ["lua"], "dart": ["dart"],
        "crystal": ["crystal"], "nim": ["nim"], "pwsh": ["powershell"],
    ]

    /// The command for `fileName` (a name in the working directory), or nil
    /// when the kind of file is not known. `firstLine` lets a `#!` line decide
    /// for files without a known extension.
    public static func command(fileName: String, firstLine: String? = nil) -> String? {
        recipe(fileName: fileName, firstLine: firstLine)?.command
    }

    public static func recipe(fileName: String, firstLine: String? = nil) -> Recipe? {
        let ext = (fileName as NSString).pathExtension
        let f = quote(fileName)
        let stem = quote((fileName as NSString).deletingPathExtension)
        if let c = byExtension(ext.lowercased(), f: f, stem: stem) {
            let tool = tool(of: c)
            let info = tools[tool] ?? (tool, "brew install \(tool)")
            return Recipe(command: c, tool: tool, name: info.name, install: info.install, managed: managed[tool] ?? [])
        }
        if let line = firstLine, line.hasPrefix("#!") {
            let interpreter = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if !interpreter.isEmpty { return Recipe(command: "\(interpreter) \(f)", tool: nil, name: "", install: "", managed: []) }
        }
        return nil
    }

    /// The program a command starts with, skipping the `mkdir … &&` of a build.
    private static func tool(of command: String) -> String {
        let body = command.hasPrefix("mkdir -p") ? String(command[(command.range(of: " && ")?.upperBound ?? command.startIndex)...]) : command
        return String(body.prefix { $0 != " " })
    }

    /// A shell test that `tool` really exists. macOS ships placeholders in
    /// /usr/bin for Apple's developer tools and for Java, which exist as files
    /// but only ask for an install.
    static func check(_ tool: String) -> String {
        switch tool {
        case "cc", "c++", "swift": "xcode-select -p >/dev/null 2>&1"
        // Homebrew's JDK is "keg-only": installed, but not on the PATH. Use it when nothing else answers.
        case "javac": "javac -version >/dev/null 2>&1 || { for d in /opt/homebrew/opt/openjdk/bin /usr/local/opt/openjdk/bin; do if [ -x \"$d/javac\" ]; then PATH=\"$d:$PATH\"; break; fi; done; javac -version >/dev/null 2>&1; }"
        case "kotlinc", "scala", "groovy", "clojure": "command -v \(tool) >/dev/null 2>&1 && java -version >/dev/null 2>&1"
        case "python3": "command -v python3 >/dev/null 2>&1 && { [ \"$(command -v python3)\" != /usr/bin/python3 ] || xcode-select -p >/dev/null 2>&1; }"
        default: "command -v \(tool) >/dev/null 2>&1"
        }
    }

    private static let tools: [String: (name: String, install: String)] = [
        "python3": ("Python", "brew install python"),
        "node": ("Node.js", "brew install node"),
        "npx": ("Node.js", "brew install node"),
        "cc": ("The C compiler (Apple's Command Line Tools)", "xcode-select --install"),
        "c++": ("The C++ compiler (Apple's Command Line Tools)", "xcode-select --install"),
        "swift": ("Swift (Apple's Command Line Tools)", "xcode-select --install"),
        "javac": ("The Java compiler (a JDK)", "brew install openjdk"),
        "kotlinc": ("Kotlin", "brew install kotlin"),
        "scala": ("Scala", "brew install scala"),
        "groovy": ("Groovy", "brew install groovy"),
        "go": ("Go", "brew install go"),
        "rustc": ("Rust", "brew install rust"),
        "zig": ("Zig", "brew install zig"),
        "nim": ("Nim", "brew install nim"),
        "crystal": ("Crystal", "brew install crystal"),
        "dmd": ("D", "brew install dmd"),
        "gfortran": ("Fortran", "brew install gcc"),
        "runghc": ("Haskell", "brew install ghc"),
        "ocaml": ("OCaml", "brew install ocaml"),
        "elixir": ("Elixir", "brew install elixir"),
        "escript": ("Erlang", "brew install erlang"),
        "clojure": ("Clojure", "brew install clojure/tools/clojure"),
        "ruby": ("Ruby", "brew install ruby"),
        "php": ("PHP", "brew install php"),
        "perl": ("Perl", "brew install perl"),
        "lua": ("Lua", "brew install lua"),
        "Rscript": ("R", "brew install r"),
        "julia": ("Julia", "brew install julia"),
        "dart": ("Dart", "brew install dart-lang/dart/dart"),
        "dotnet": ("C# scripting (.NET)", "brew install dotnet && dotnet tool install -g dotnet-script"),
        "pwsh": ("PowerShell", "brew install powershell"),
        "fish": ("fish", "brew install fish"),
        "tclsh": ("Tcl", "brew install tcl-tk"),
    ]

    /// Single-quoted for the shell.
    public static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Wraps `command` so it runs in the user's login shell: the PATH and
    /// version managers (pyenv, conda, nvm) set up in their profile apply, as
    /// they would in a terminal.
    public static func inLoginShell(_ command: String, shell: String?) -> String {
        let name = shell.map { ($0 as NSString).lastPathComponent } ?? ""
        let sh = ["zsh", "bash"].contains(name) ? shell! : "/bin/zsh"
        return "exec \(quote(sh)) -lic \(quote(command))"
    }

    fileprivate static let out = "\"${TMPDIR:-/tmp}/kaimara-run\""

    private static func build(_ compile: String, _ stem: String, run: String? = nil) -> String {
        "mkdir -p \(out) && \(compile) && \(run ?? "\(out)/\(stem)")"
    }

    private static func byExtension(_ ext: String, f: String, stem: String) -> String? {
        switch ext {
        case "py", "pyw": "python3 -u \(f)"
        case "js", "mjs", "cjs": "node \(f)"
        case "ts", "mts", "cts", "tsx": "npx --yes tsx \(f)"
        case "c": build("cc -Wall -g \(f) -o \(out)/\(stem)", stem)
        case "cpp", "cc", "cxx", "c++", "cp": build("c++ -std=c++20 -Wall -g \(f) -o \(out)/\(stem)", stem)
        case "m": build("cc -Wall -g -framework Foundation \(f) -o \(out)/\(stem)", stem)
        case "mm": build("c++ -std=c++20 -Wall -g -framework Foundation \(f) -o \(out)/\(stem)", stem)
        // Compiled, not `java File.java`: that needs Java 11, and this works on any.
        case "java": build("javac -d \(out)/\(stem).classes \(f)", stem, run: "java -cp \(out)/\(stem).classes \(stem)")
        case "kt": build("kotlinc \(f) -include-runtime -d \(out)/\(stem).jar", stem, run: "java -jar \(out)/\(stem).jar")
        case "kts": "kotlinc -script \(f)"
        case "scala", "sc": "scala \(f)"
        case "groovy": "groovy \(f)"
        case "swift": "swift \(f)"
        case "go": "go run \(f)"
        case "rs": build("rustc -g \(f) -o \(out)/\(stem)", stem)
        case "zig": "zig run \(f)"
        case "nim": "nim r --hints:off \(f)"
        case "cr": "crystal run \(f)"
        case "d": build("dmd -g \(f) -of=\(out)/\(stem)", stem)
        case "f90", "f95", "f03", "f08", "f", "for": build("gfortran \(f) -o \(out)/\(stem)", stem)
        case "hs": "runghc \(f)"
        case "ml": "ocaml \(f)"
        case "ex", "exs": "elixir \(f)"
        case "erl": "escript \(f)"
        case "clj": "clojure -M \(f)"
        case "rb": "ruby \(f)"
        case "php": "php \(f)"
        case "pl", "pm": "perl \(f)"
        case "lua": "lua \(f)"
        case "r": "Rscript \(f)"
        case "jl": "julia \(f)"
        case "dart": "dart run \(f)"
        case "cs": "dotnet script \(f)"
        case "ps1": "pwsh \(f)"
        case "sh": "sh \(f)"
        case "bash": "bash \(f)"
        case "zsh": "zsh \(f)"
        case "fish": "fish \(f)"
        case "awk": "awk -f \(f)"
        case "tcl": "tclsh \(f)"
        case "html", "htm": "open \(f)"
        default: nil
        }
    }
}

/// The release lines of a language a user may want to stay on ("3.12",
/// "21"), worked out from the list of every published version.
public enum VersionLines {
    /// Languages whose release lines are whole major versions (Java 21, Node 22);
    /// the others keep one major for years (Python 3, Go 1, Lua 5), so their lines are major.minor ("3.12").
    public static let byMajor: Set<String> = ["java", "node"]

    /// Newest first.
    public static func choices(from versions: [String], tool: String, limit: Int = 8) -> [String] {
        // Finished releases only: digits and dots.
        let stable = versions.compactMap { v -> [Int]? in
            let parts = v.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return parts.isEmpty || parts.contains(nil) ? nil : parts.map { $0! }
        }
        guard !stable.isEmpty else { return [] }
        let depth = byMajor.contains(tool) ? 1 : 2
        var seen = Set<[Int]>()
        var lines: [[Int]] = []
        for v in stable where v.count >= depth {
            let line = Array(v.prefix(depth))
            if seen.insert(line).inserted { lines.append(line) }
        }
        lines.sort { $0.lexicographicallyPrecedes($1) }
        return lines.suffix(limit).reversed().map { $0.map(String.init).joined(separator: ".") }
    }

    /// Whether an installed version is on a line ("3.12.4" is on "3.12", not on "3.1").
    public static func version(_ version: String, isOn line: String) -> Bool {
        version == line || version.hasPrefix(line + ".")
    }
}
