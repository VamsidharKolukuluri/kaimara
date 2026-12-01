import Foundation

/// Which Kaimara profile this is. The everyday app is the main profile; a copy
/// with the bundle id `dev.kaimara.editor.<name>` (or `KAIMARA_PROFILE=<name>`) is
/// a separate one: its own settings, keys, conversations and even CLI
/// sign-ins, so it starts as a fresh install would.
public enum KaimaraProfile {
    public static let mainBundleID = "dev.kaimara.editor"

    /// nil for the main profile.
    public static let name: String? = resolve(bundleID: Bundle.main.bundleIdentifier,
                                              env: ProcessInfo.processInfo.environment["KAIMARA_PROFILE"])

    static func resolve(bundleID: String?, env: String?) -> String? {
        if let e = env?.trimmingCharacters(in: .whitespaces), !e.isEmpty { return e }
        guard let b = bundleID, b.hasPrefix(mainBundleID + "."), b.count > mainBundleID.count + 1 else { return nil }
        return String(b.dropFirst(mainBundleID.count + 1))
    }

    /// ~/Library/Application Support/Kaimara (or "Kaimara (name)").
    public static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(name.map { "Kaimara (\($0))" } ?? "Kaimara", isDirectory: true)
    }

    /// The Keychain service API keys are stored under.
    public static var keychainService: String { "dev.kaimara.api-keys" + (name.map { "." + $0 } ?? "") }

    // MARK: Coming from Cairn

    /// The app was called Cairn until December 2026. On the first launch under
    /// the new name its settings and its folder come along; nothing is deleted
    /// from the old places except the folder, which is moved.
    public static func adoptCairnData() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "kaimara.adoptedCairn") else { return }
        defaults.set(true, forKey: "kaimara.adoptedCairn")
        let suffix = name.map { "." + $0 } ?? ""
        // Settings: every key the old app saved that this one has not set, with "cairn." keys renamed.
        if Bundle.main.bundleIdentifier != nil, let old = defaults.persistentDomain(forName: "dev.cairn.editor" + suffix) {
            for (key, value) in old {
                let new = key.hasPrefix("cairn.") ? "kaimara." + key.dropFirst(6) : key
                if defaults.object(forKey: new) == nil { defaults.set(value, forKey: new) }
            }
        }
        // The folder (languages, conversations, prices): moved when the new one does not exist yet.
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = base.appendingPathComponent(name.map { "Cairn (\($0))" } ?? "Cairn", isDirectory: true)
        if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: supportDirectory.path) {
            try? fm.moveItem(at: old, to: supportDirectory)
        }
    }

    /// The Keychain service the app used as Cairn: a key found only there is read from it and saved under the new one.
    public static var cairnKeychainService: String { "dev.cairn.api-keys" + (name.map { "." + $0 } ?? "") }

    /// Extra environment for account CLIs (claude, codex, gemini): a separate
    /// profile keeps their sign-ins in its own folder; the main one uses the
    /// user's normal sign-ins.
    public static var cliEnvironment: [String: String] {
        guard name != nil else { return [:] }
        let d = supportDirectory.appendingPathComponent("cli", isDirectory: true)
        return [
            "CLAUDE_CONFIG_DIR": d.appendingPathComponent("claude").path,
            "CODEX_HOME": d.appendingPathComponent("codex").path,
        ]
    }
}
