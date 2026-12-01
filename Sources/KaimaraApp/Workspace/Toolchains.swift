import EditorCore
import Foundation
import SwiftUI

/// The languages Kaimara has installed into its own folder: what is there,
/// what is newer, and installing, updating or removing them. Everything
/// runs Kaimara's own copy of mise against that folder only.
@MainActor
final class Toolchains: ObservableObject {
    static let shared = Toolchains()

    struct Language: Identifiable, Equatable {
        let id: String        // the name in the mise registry
        let name: String
        let requires: [String]
        var version: String?  // installed by Kaimara
        var latest: String?   // a newer release, when there is one
        /// The release line it is kept on ("3.12"); nil follows the newest release.
        var line: String?
        /// The lines on offer, newest first, once asked for.
        var lines: [String] = []
        var busy = false
    }

    @Published private(set) var languages: [Language] = RunRecipe.languages.map { Language(id: $0.tool, name: $0.name, requires: $0.requires) }
    @Published private(set) var checking = false
    /// What the last operation did, or why it could not.
    @Published private(set) var note: String?
    @Published private(set) var noteIsProblem = false
    @Published private(set) var lastChecked: Date? = UserDefaults.standard.object(forKey: "toolchains.checked") as? Date
    /// Install new releases of the languages Kaimara manages, about once a week.
    @Published var autoUpdate: Bool = UserDefaults.standard.object(forKey: "toolchains.auto") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "toolchains.auto") }
    }

    private let root = WorkspaceModel.toolchains
    private var hasInstaller: Bool { FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("mise/bin/mise").path) }
    var installedCount: Int { languages.filter { $0.version != nil }.count }
    var outdatedCount: Int { languages.filter { $0.latest != nil }.count }

    // MARK: Reading

    /// Reads what is installed (quick, local).
    func refresh() async {
        guard hasInstaller else { set(versions: [:]); return }
        let out = await run("cm ls --json --global")
        guard let data = out.output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]] else { return }
        var versions: [String: String] = [:]
        var lines: [String: String] = [:]
        for (tool, entries) in object {
            guard let entry = entries.last(where: { $0["installed"] as? Bool == true }), let v = entry["version"] as? String else { continue }
            versions[tool] = v
            if let asked = entry["requested_version"] as? String, asked != "latest", VersionLines.version(v, isOn: asked) { lines[tool] = asked }
        }
        set(versions: versions, lines: lines)
    }

    private func set(versions: [String: String], lines: [String: String] = [:]) {
        for i in languages.indices {
            let v = versions[languages[i].id]
            if languages[i].version != v { languages[i].version = v; if v == nil { languages[i].latest = nil } }
            if languages[i].line != lines[languages[i].id] { languages[i].line = lines[languages[i].id] }
        }
    }

    /// Asks which release lines a language has (the network, once per launch).
    func loadLines(_ id: String) async {
        guard hasInstaller, let i = languages.firstIndex(where: { $0.id == id }), languages[i].lines.isEmpty else { return }
        let out = await run("cm ls-remote \(RunRecipe.quote(id))")
        guard out.status == 0 else { return }
        let found = VersionLines.choices(from: out.output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }, tool: id)
        if let i = languages.firstIndex(where: { $0.id == id }) { languages[i].lines = found }
    }

    /// Keeps a language on one release line ("3.12": its fixes still arrive, the next line does not), or with nil on the newest release.
    func keep(_ id: String, on line: String?) async {
        guard let language = languages.first(where: { $0.id == id }), language.version != nil, language.line != line else { return }
        setBusy([id], true)
        say(line.map { "Getting \(language.name) \($0)…" } ?? "Getting the newest \(language.name)…")
        // The release it replaces is cleared away.
        let out = await run("cm use -g \(RunRecipe.quote(id + "@" + (line ?? "latest"))) && { cm prune >/dev/null 2>&1 || true; }")
        setBusy([id], false)
        await refresh()
        if out.status == 0 {
            if let i = languages.firstIndex(where: { $0.id == id }) { languages[i].latest = nil }
            let now = languages.first { $0.id == id }?.version ?? ""
            say(line == nil ? "\(language.name) \(now) is installed and follows new releases." : "\(language.name) \(now) is installed and stays on \(line!).")
        } else {
            say("\(language.name) \(line ?? "") could not be installed: " + lastLine(out.errors.isEmpty ? out.output : out.errors), problem: true)
        }
    }

    /// Asks the network what is newer.
    func checkForUpdates() async {
        guard hasInstaller, !checking else { return }
        checking = true
        defer { checking = false }
        await refresh()
        let out = await run("cm outdated --json")
        guard out.status == 0, let data = out.output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            say("Couldn't check for new releases: " + lastLine(out.errors), problem: true)
            return
        }
        for i in languages.indices { languages[i].latest = object[languages[i].id]?["latest"] as? String }
        lastChecked = Date()
        UserDefaults.standard.set(lastChecked, forKey: "toolchains.checked")
        if outdatedCount == 0, !noteIsProblem { say(installedCount == 0 ? nil : "Everything is up to date.") }
    }

    // MARK: Changing

    func install(_ id: String) async {
        guard let language = languages.first(where: { $0.id == id }) else { return }
        let tools = (language.requires.filter { r in languages.first { $0.id == r }?.version == nil } + [id])
        setBusy(tools, true)
        say("Downloading \(language.name)…")
        let out = await run(nil, script: RunRecipe.installScript(tools: tools, toolchains: root.path))
        setBusy(tools, false)
        await refresh()
        if out.status == 0 { say("\(language.name) \(languages.first { $0.id == id }?.version ?? "") is installed.") }
        else { say("\(language.name) could not be installed: " + lastLine(out.errors.isEmpty ? out.output : out.errors), problem: true) }
    }

    /// Updates one language, or with nil every one that has a newer release.
    func update(_ id: String? = nil) async {
        let targets = languages.filter { $0.latest != nil && (id == nil || $0.id == id) }
        guard !targets.isEmpty else { return }
        setBusy(targets.map(\.id), true)
        say("Updating \(targets.map(\.name).joined(separator: ", "))…")
        // Then the releases they replace are cleared away.
        let out = await run("cm upgrade " + targets.map { RunRecipe.quote($0.id) }.joined(separator: " ") + " && { cm prune >/dev/null 2>&1 || true; }")
        setBusy(targets.map(\.id), false)
        await refresh()
        if out.status == 0 {
            let done = targets.map { t in "\(t.name) \(languages.first { $0.id == t.id }?.version ?? t.latest ?? "")" }
            for t in targets { if let i = languages.firstIndex(where: { $0.id == t.id }) { languages[i].latest = nil } }
            say("Updated " + done.joined(separator: ", ") + ".")
        } else {
            say("The update did not finish: " + lastLine(out.errors.isEmpty ? out.output : out.errors), problem: true)
        }
    }

    func remove(_ id: String) async {
        guard let language = languages.first(where: { $0.id == id }) else { return }
        let dependants = languages.filter { $0.requires.contains(id) && $0.version != nil }
        guard dependants.isEmpty else {
            say("\(dependants.map(\.name).joined(separator: ", ")) \(dependants.count == 1 ? "needs" : "need") \(language.name). Remove \(dependants.count == 1 ? "it" : "them") first.", problem: true)
            return
        }
        setBusy([id], true)
        let out = await run("cm unuse -g \(RunRecipe.quote(id))")
        setBusy([id], false)
        await refresh()
        if out.status == 0 { say("\(language.name) was removed.") }
        else { say("\(language.name) could not be removed: " + lastLine(out.errors), problem: true) }
    }

    /// At launch: about once a week, look for new releases of what Kaimara
    /// installed, and install them when that is switched on. Quiet unless something changes.
    func weeklyCheck() {
        guard hasInstaller else { return }
        if let lastChecked, Date().timeIntervalSince(lastChecked) < 7 * 86_400 { return }
        Task {
            await checkForUpdates()
            if autoUpdate, outdatedCount > 0 { await update() }
        }
    }

    // MARK: Plumbing

    private func say(_ text: String?, problem: Bool = false) { note = text; noteIsProblem = problem }

    private func setBusy(_ ids: [String], _ busy: Bool) {
        for i in languages.indices where ids.contains(languages[i].id) { languages[i].busy = busy }
    }

    private func lastLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "no reason was given"
        // mise decorates its lines; keep the words.
        return line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .replacingOccurrences(of: "mise ERROR ", with: "").trimmingCharacters(in: .whitespaces)
    }

    private func run(_ command: String?, script: String? = nil) async -> (status: Int32, output: String, errors: String) {
        let body = script ?? (RunRecipe.mise(root.path) + (command ?? ""))
        return await Task.detached { () -> (Int32, String, String) in
            let p = Process(); let out = Pipe(), err = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-c", body]
            p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = (env["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            p.environment = env
            guard (try? p.run()) != nil else { return (127, "", "could not start") }
            // Drained together: a long download log on one pipe must not stall the other.
            let group = DispatchGroup()
            var errData = Data()
            group.enter()
            DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
        }.value
    }
}

/// Settings › Languages: what Kaimara installed, with install, update and remove.
struct LanguagesSettings: View {
    @ObservedObject var tools = Toolchains.shared
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Keep them up to date").font(.system(size: 12.5)).foregroundStyle(p.fg)
                Spacer()
                if tools.checking { QuietSpinner() }
                if tools.outdatedCount > 0 {
                    QuietButton(title: "Update All", symbol: "arrow.down.circle") { Task { await tools.update() } }
                }
                QuietButton(title: "Check Now", symbol: "arrow.clockwise") { Task { await tools.checkForUpdates() } }
                    .disabled(tools.checking).opacity(tools.installedCount == 0 ? 0.4 : 1)
                QuietToggleChip(title: tools.autoUpdate ? "Weekly" : "Off", symbol: "clock.arrow.2.circlepath", isOn: $tools.autoUpdate)
            }
            if let note = tools.note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(tools.noteIsProblem ? Color(nsColor: p.lane(4)) : p.dim)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Rectangle().fill(p.hairline).frame(height: 1)
            VStack(spacing: 1) {
                ForEach(tools.languages) { LanguageRow(language: $0, tools: tools) }
            }
        }
        .task { await tools.refresh() }
        .animation(Motion.quick, value: tools.languages)
        .animation(Motion.quick, value: tools.note)
    }
}

private struct LanguageRow: View {
    let language: Toolchains.Language
    let tools: Toolchains
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    private var versionChoices: [QuietMenuButton.Item] {
        let id = language.id, tools = tools
        func choose(_ line: String?) -> () -> Void { { _ = Task { @MainActor in await tools.keep(id, on: line) } } }
        return [(title: "Newest release", checked: language.line == nil, action: choose(nil))]
            + language.lines.map { (title: "Stay on \($0)", checked: language.line == $0, action: choose($0)) }
    }

    var body: some View {
        let p = theme.palette
        HStack(spacing: 8) {
            Text(language.name).font(.system(size: 12.5)).foregroundStyle(language.version == nil ? p.fg.opacity(0.75) : p.fg)
                .frame(width: 96, alignment: .leading)
            if let version = language.version {
                // The version is a menu: follow new releases, or stay on one release line.
                QuietMenuButton(title: version + (language.line == nil ? "" : "  ·  stays on \(language.line!)"), dim: true, items: versionChoices)
                    .disabled(language.busy)
                    .help("Follow new releases, or stay on one release line and get only its fixes")
                    .task(id: language.version) { await tools.loadLines(language.id) }
                    .padding(.leading, -6)
                if let latest = language.latest {
                    Text("→ \(latest)").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(p.tint)
                }
            } else if !language.requires.isEmpty {
                Text("with \(language.requires.map { r in tools.languages.first { $0.id == r }?.name ?? r }.joined(separator: ", "))")
                    .font(.system(size: 11)).foregroundStyle(p.dim.opacity(0.8))
            }
            Spacer()
            if language.busy {
                QuietSpinner()
            } else if language.version == nil {
                QuietButton(title: "Install") { Task { await tools.install(language.id) } }
            } else {
                if language.latest != nil { QuietButton(title: "Update") { Task { await tools.update(language.id) } } }
                QuietButton(symbol: "trash", help: "Remove \(language.name) from Kaimara's folder") { Task { await tools.remove(language.id) } }
                    .opacity(hover ? 1 : 0.35)
            }
        }
        .frame(height: 28)
        // The hover wash reaches past the text so the names line up with the heading above.
        .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(hover ? 0.035 : 0)).padding(.horizontal, -6))
        .onHover { hover = $0 }
    }
}
