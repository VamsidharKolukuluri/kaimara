import AppKit
import EditorCore
import SwiftUI

/// Tells the user when a newer Kaimara is on the site. It only looks and
/// offers the download; nothing is installed or replaced by itself.
///
/// The address of the feed is in the bundle's Info.plist (`KaimaraUpdateFeed`,
/// set when a release is built). A build without one never looks anywhere.
@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()

    @Published private(set) var available: AppRelease?
    @Published private(set) var checking = false
    /// What the last check found, in a sentence.
    @Published private(set) var note: String?
    @Published private(set) var noteIsProblem = false
    @Published var automatic: Bool { didSet { defaults.set(automatic, forKey: "updates.auto") } }

    private let defaults = UserDefaults.standard

    private init() { automatic = UserDefaults.standard.object(forKey: "updates.auto") as? Bool ?? true }

    /// The version this copy says it is.
    static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1" }

    /// Where the feed is. `KAIMARA_UPDATE_FEED` (any URL, a file included) is for the scripted
    /// checks; the bundle's own address must be https.
    static var feed: URL? {
        if let test = ProcessInfo.processInfo.environment["KAIMARA_UPDATE_FEED"] { return URL(string: test) }
        guard let s = Bundle.main.infoDictionary?["KaimaraUpdateFeed"] as? String, let url = URL(string: s), url.scheme == "https" else { return nil }
        return url
    }

    var lastChecked: Date? { defaults.object(forKey: "updates.lastChecked") as? Date }

    /// At launch: once a day at most, and only when switched on. Says nothing unless there is a release.
    func dailyCheck() {
        guard automatic, Self.feed != nil else { return }
        if let lastChecked, Date().timeIntervalSince(lastChecked) < 86_400 { return }
        Task { await check(manual: false) }
    }

    /// Looks at the feed. A manual check also offers a release the user skipped, and reports problems.
    func check(manual: Bool) async {
        guard !checking else { return }
        guard let feed = Self.feed else {
            if manual { say("This build has no update address. New versions are on the Kaimara site.") }
            return
        }
        checking = true
        defer { checking = false }
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw URLError(.badServerResponse) }
            data = body
        } catch {
            if manual { say("Could not reach the update address. Check your connection and try again.", problem: true) }
            return
        }
        defaults.set(Date(), forKey: "updates.lastChecked")
        guard UpdateFeed.parse(data) != nil else {
            if manual { say("The update address answered with something Kaimara could not read.", problem: true) }
            return
        }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        available = UpdateFeed.offer(feed: data, running: Self.current, system: "\(system.majorVersion).\(system.minorVersion)",
                                     skipped: manual ? nil : defaults.string(forKey: "updates.skipped"))
        if available != nil { note = nil } else if manual { say("Kaimara \(Self.current) is the newest version.") }
    }

    /// Opens the download in the browser.
    func download() {
        guard let available else { return }
        NSWorkspace.shared.open(available.download)
    }

    /// Stops mentioning this release; the next one is offered as usual.
    func skip() {
        guard let available else { return }
        defaults.set(available.version, forKey: "updates.skipped")
        self.available = nil
        say("Skipped \(available.version). The next version will be offered.")
    }

    private func say(_ text: String, problem: Bool = false) { note = text; noteIsProblem = problem }

    /// The Settings window (⌘,), from anywhere.
    static func showSettings() {
        guard let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }), let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }
}

/// Settings › Updates.
struct UpdatesSettings: View {
    @ObservedObject private var updates = Updates.shared
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Kaimara \(Updates.current)").font(.system(size: 12.5)).foregroundStyle(p.fg)
                if updates.checking { QuietSpinner().frame(width: 12, height: 12) }
                Spacer()
                QuietButton(title: "Check Now") { Task { await updates.check(manual: true) } }
                    .disabled(updates.checking)
            }
            if let release = updates.available {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle().fill(p.tint).frame(width: 6, height: 6)
                        Text("Kaimara \(release.version) is available").font(.system(size: 12.5, weight: .medium)).foregroundStyle(p.fg)
                        Spacer()
                        QuietButton(title: "Skip") { updates.skip() }
                        QuietButton(title: "Download", symbol: "arrow.down.circle") { updates.download() }
                    }
                    ForEach(release.notes, id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("·").foregroundStyle(p.dim)
                            Text(line).font(.system(size: 11.5)).foregroundStyle(p.dim).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, 14)
                    }
                }
            } else if let note = updates.note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(updates.noteIsProblem ? Color(nsColor: .systemOrange) : p.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Look once a day").font(.system(size: 12.5)).foregroundStyle(p.fg)
                Spacer()
                QuietToggleChip(title: updates.automatic ? "On" : "Off", symbol: "arrow.triangle.2.circlepath", isOn: $updates.automatic)
            }
        }
        .animation(Motion.quick, value: updates.available)
        .animation(Motion.quick, value: updates.note)
    }
}

/// The status bar's quiet word that a newer version exists; a click opens Settings.
struct UpdateChip: View {
    @ObservedObject private var updates = Updates.shared
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        if let release = updates.available {
            Button { Updates.showSettings() } label: {
                HStack(spacing: 5) {
                    Circle().fill(theme.palette.tint).frame(width: 5, height: 5)
                    Text("Kaimara \(release.version) is available")
                }
                .foregroundStyle(hover ? theme.palette.fg : theme.palette.tint)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help("See what's new and download it")
            .transition(.opacity)
        }
    }
}
