import Foundation
import Testing
@testable import EditorCore

@Suite struct RunRecipeTests {
    @Test func interpretedLanguagesRunTheFile() {
        #expect(RunRecipe.command(fileName: "main.py") == "python3 -u 'main.py'")
        #expect(RunRecipe.command(fileName: "app.js") == "node 'app.js'")
        #expect(RunRecipe.command(fileName: "tool.swift") == "swift 'tool.swift'")
        #expect(RunRecipe.command(fileName: "x.go") == "go run 'x.go'")
    }

    @Test func compiledLanguagesBuildIntoATemporaryFolderThenRun() {
        let c = RunRecipe.command(fileName: "hello.c")
        #expect(c == "mkdir -p \"${TMPDIR:-/tmp}/kaimara-run\" && cc -Wall -g 'hello.c' -o \"${TMPDIR:-/tmp}/kaimara-run\"/'hello' && \"${TMPDIR:-/tmp}/kaimara-run\"/'hello'")
        #expect(RunRecipe.command(fileName: "a.cpp")?.contains("c++ -std=c++20") == true)
        #expect(RunRecipe.command(fileName: "a.rs")?.hasPrefix("mkdir -p") == true)
        #expect(RunRecipe.command(fileName: "Main.java")?.hasSuffix("&& java -cp \"${TMPDIR:-/tmp}/kaimara-run\"/'Main'.classes 'Main'") == true)
        #expect(RunRecipe.recipe(fileName: "Main.java")?.tool == "javac")
    }

    @Test func theLinePrintedAboveTheOutputIsTheShortForm() {
        #expect(RunRecipe.recipe(fileName: "hello.c")?.shown == "cc -Wall -g hello.c -o $TMPDIR/hello && $TMPDIR/hello")
        #expect(RunRecipe.recipe(fileName: "x.py")?.shown == "python3 -u x.py")
        // A name the shell would split keeps its quotes.
        #expect(RunRecipe.recipe(fileName: "my file.py")?.shown == "python3 -u 'my file.py'")
    }

    @Test func extensionsMatchWhateverTheirCase() {
        #expect(RunRecipe.command(fileName: "MAIN.PY") == "python3 -u 'MAIN.PY'")
        #expect(RunRecipe.command(fileName: "stats.R") == "Rscript 'stats.R'")
    }

    @Test func namesAreQuotedForTheShell() {
        #expect(RunRecipe.command(fileName: "my file.py") == "python3 -u 'my file.py'")
        #expect(RunRecipe.command(fileName: "it's.py") == "python3 -u 'it'\\''s.py'")
        #expect(RunRecipe.command(fileName: "$(rm -rf x).py") == "python3 -u '$(rm -rf x).py'")
    }

    @Test func aShebangDecidesForUnknownFiles() {
        #expect(RunRecipe.command(fileName: "deploy", firstLine: "#!/usr/bin/env python3") == "/usr/bin/env python3 'deploy'")
        #expect(RunRecipe.command(fileName: "deploy", firstLine: "#! /bin/sh") == "/bin/sh 'deploy'")
        #expect(RunRecipe.command(fileName: "main.py", firstLine: "#!/usr/bin/env python2") == "python3 -u 'main.py'")
    }

    @Test func unknownFilesHaveNoCommand() {
        #expect(RunRecipe.command(fileName: "notes.txt") == nil)
        #expect(RunRecipe.command(fileName: "data.json", firstLine: "{") == nil)
        #expect(RunRecipe.command(fileName: "Makefile", firstLine: "#!") == nil)
    }

    @Test func theToolIsNamedSoAMissingOneCanBeExplained() {
        let py = RunRecipe.recipe(fileName: "a.py")
        #expect(py?.tool == "python3" && py?.name == "Python")
        let c = RunRecipe.recipe(fileName: "a.c")
        #expect(c?.tool == "cc" && c?.install == "xcode-select --install")
        #expect(RunRecipe.recipe(fileName: "run", firstLine: "#!/bin/sh")?.tool == nil)
        #expect(RunRecipe.recipe(fileName: "run", firstLine: "#!/bin/sh")?.script == "/bin/sh 'run'")
    }

    /// The guard is real shell: run it for a tool that exists and one that cannot.
    @Test func theScriptRunsTheCommandOrSaysWhatIsMissing() throws {
        func sh(_ script: String) throws -> (Int32, String) {
            let p = Process(); let pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-c", script]
            p.standardOutput = pipe; p.standardError = pipe
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
            try p.run(); p.waitUntilExit()
            return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let dir = FileManager.default.temporaryDirectory
        try "echo ran-$((6*7))\n".write(to: dir.appendingPathComponent("kaimara-recipe.sh"), atomically: true, encoding: .utf8)
        let ok = try sh(#require(RunRecipe.recipe(fileName: "kaimara-recipe.sh")).script)
        #expect(ok.0 == 0 && ok.1.contains("ran-42"))
        let missing = RunRecipe.Recipe(command: "no-such-tool-kaimara 'x'", tool: "no-such-tool-kaimara", name: "Nothing", install: "brew install nothing", managed: [])
        let bad = try sh(missing.script)
        #expect(bad.0 == 127 && bad.1.contains("Nothing isn't installed on this Mac") && bad.1.contains("brew install nothing"))
    }

    /// With a stand-in for mise: a tool missing from the Mac asks to be
    /// installed, and once Kaimara has it, the command runs through it.
    @Test func aToolKaimaraCanInstallIsOfferedThenUsed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara tools \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipe = RunRecipe.Recipe(command: "echo \"via $KAIMARA_FAKE\" 'x y'", tool: "no-such-tool-kaimara", name: "Nothing",
                                      install: "brew install nothing", managed: ["nothing", "its-runtime"])
        let script = recipe.script(toolchains: dir.path)
        var r = try sh(script)
        #expect(r.0 == RunRecipe.installable && r.1.contains("Click “Install Nothing”"))

        // "Install": a mise that marks what it ran with, and the folders mise would have made.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("mise/bin"), withIntermediateDirectories: true)
        let fake = dir.appendingPathComponent("mise/bin/mise")
        try "#!/bin/sh\n[ \"$1\" = exec ] && [ \"$2\" = -- ] || exit 9\nshift 2\n[ \"$MISE_DATA_DIR\" = \"\(dir.path)/data\" ] || exit 8\nKAIMARA_FAKE=mise exec \"$@\"\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("data/installs/nothing"), withIntermediateDirectories: true)
        r = try sh(script)
        #expect(r.0 == RunRecipe.installable, "one of its two tools is still missing")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("data/installs/its-runtime"), withIntermediateDirectories: true)
        r = try sh(script)
        #expect(r.0 == 0 && r.1.contains("via mise x y"))
    }

    @Test func appleToolsAndUnmanagedToolsSayHowToGetThem() {
        let c = RunRecipe.recipe(fileName: "a.c")
        #expect(c?.isApple == true && c?.script(toolchains: "/t").contains("exit \(RunRecipe.needsAppleTools)") == true)
        let tcl = RunRecipe.recipe(fileName: "a.tcl")
        #expect(tcl?.managed.isEmpty == true && tcl?.script(toolchains: "/t").contains("exit 127") == true)
        #expect(RunRecipe.recipe(fileName: "a.py")?.installScript(toolchains: "/t t").contains("cm use -g python@latest") == true)
        // The installer comes by its version number (the "latest" files on the site go stale), and an older copy is replaced.
        let script = RunRecipe.installScript(tools: ["python"], toolchains: "/t t")
        #expect(script.contains("https://mise.jdx.dev/VERSION"))
        #expect(script.contains("mise-v$v-macos-$a.tar.gz"))
        #expect(script.contains("[ \"$have\" != \"$v\" ]"))
    }

    private func sh(_ script: String) throws -> (Int32, String) {
        let p = Process(); let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-c", script]
        p.standardOutput = pipe; p.standardError = pipe
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        try p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    @Test func theLoginShellWrapKeepsTheCommandIntact() {
        #expect(RunRecipe.inLoginShell("python3 -u 'a b.py'", shell: "/bin/zsh") == "exec '/bin/zsh' -lic 'python3 -u '\\''a b.py'\\'''")
        #expect(RunRecipe.inLoginShell("ls", shell: "/opt/homebrew/bin/fish").hasPrefix("exec '/bin/zsh' -lic"))
        #expect(RunRecipe.inLoginShell("ls", shell: nil).hasPrefix("exec '/bin/zsh' -lic"))
    }
}

@Suite struct VersionLinesTests {
    @Test func languagesWithManyMajorsOfferMajors() {
        let java = ["8.0.2", "11.0.2", "17.0.2", "21", "21.0.2", "22-ea", "22.0.1", "temurin-21.0.5+11", "openjdk-23"]
        #expect(VersionLines.choices(from: java, tool: "java") == ["22", "21", "17", "11", "8"])
    }

    @Test func languagesThatStayOnOneMajorOfferMinors() {
        let python = ["2.7.18", "3.11.9", "3.12.0", "3.12.4", "3.13.0rc1", "3.13.0", "3.14-dev"]
        #expect(VersionLines.choices(from: python, tool: "python") == ["3.13", "3.12", "3.11", "2.7"])
        #expect(VersionLines.choices(from: python, tool: "python", limit: 2) == ["3.13", "3.12"])
        #expect(VersionLines.choices(from: ["nightly", "dev"], tool: "python").isEmpty)
        // Lua 1 to 4 are history; its lines are 5.x.
        let lua = ["1.0", "2.1", "3.0", "4.0.1"] + (0...8).map { "5.1.\($0)" } + (0...8).map { "5.2.\($0)" } + (0...8).map { "5.3.\($0)" }
            + (0...9).map { "5.4.\($0)" } + ["5.5.0", "5.5.1"]
        #expect(VersionLines.choices(from: lua, tool: "lua", limit: 3) == ["5.5", "5.4", "5.3"])
    }

    @Test func aVersionIsOnItsOwnLineOnly() {
        #expect(VersionLines.version("3.12.4", isOn: "3.12") && VersionLines.version("21", isOn: "21"))
        #expect(!VersionLines.version("3.12.4", isOn: "3.1") && !VersionLines.version("210.1", isOn: "21"))
    }
}

struct UpdateFeedTests {
    let feed = Data(#"{"version": "0.10", "url": "https://kaimara.example/Kaimara-0.10.dmg", "notes": ["  One  ", "", "Two"], "minimumSystem": "14.0"}"#.utf8)

    @Test func versionsCompareByNumberNotByText() {
        #expect(UpdateFeed.isNewer("0.10", than: "0.9") && !UpdateFeed.isNewer("0.9", than: "0.10"))
        #expect(!UpdateFeed.isNewer("1.0", than: "1") && !UpdateFeed.isNewer("1", than: "1.0.0"))
        #expect(UpdateFeed.isNewer("1.0.1", than: "1.0") && UpdateFeed.isNewer("2", than: "1.9.9"))
        // What follows the numbers (a beta mark, a git hash) is not compared.
        #expect(!UpdateFeed.isNewer("0.2-beta", than: "0.2") && UpdateFeed.isNewer("0.3-beta", than: "0.2"))
    }

    @Test func aFeedIsReadWithItsNotesTidied() {
        let r = UpdateFeed.parse(feed)
        #expect(r?.version == "0.10" && r?.notes == ["One", "Two"] && r?.download.host == "kaimara.example")
    }

    @Test func onlyAnHttpsDownloadIsAccepted() {
        #expect(UpdateFeed.parse(Data(#"{"version": "2", "url": "http://kaimara.example/a.dmg"}"#.utf8)) == nil)
        #expect(UpdateFeed.parse(Data(#"{"version": "2", "url": "file:///tmp/a.dmg"}"#.utf8)) == nil)
        #expect(UpdateFeed.parse(Data(#"{"version": "new", "url": "https://kaimara.example/a.dmg"}"#.utf8)) == nil)
        #expect(UpdateFeed.parse(Data("<html>".utf8)) == nil)
    }

    @Test func aReleaseIsOfferedOnlyWhenNewerRunnableAndNotSkipped() {
        #expect(UpdateFeed.offer(feed: feed, running: "0.9", system: "15.1")?.version == "0.10")
        #expect(UpdateFeed.offer(feed: feed, running: "0.10", system: "15.1") == nil)
        #expect(UpdateFeed.offer(feed: feed, running: "0.9", system: "13.6") == nil)
        #expect(UpdateFeed.offer(feed: feed, running: "0.9", system: "15.1", skipped: "0.10") == nil)
    }
}
