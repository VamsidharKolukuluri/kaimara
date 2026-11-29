import Foundation

/// Which Cairn profile this is. The everyday app is the main profile; a copy
/// with the bundle id `dev.cairn.editor.<name>` (or `CAIRN_PROFILE=<name>`) is
/// a separate one: its own settings, keys, conversations and even CLI
/// sign-ins, so it starts as a fresh install would.
public enum CairnProfile {
    public static let mainBundleID = "dev.cairn.editor"

    /// nil for the main profile.
    public static let name: String? = resolve(bundleID: Bundle.main.bundleIdentifier,
                                              env: ProcessInfo.processInfo.environment["CAIRN_PROFILE"])

    static func resolve(bundleID: String?, env: String?) -> String? {
        if let e = env?.trimmingCharacters(in: .whitespaces), !e.isEmpty { return e }
        guard let b = bundleID, b.hasPrefix(mainBundleID + "."), b.count > mainBundleID.count + 1 else { return nil }
        return String(b.dropFirst(mainBundleID.count + 1))
    }

    /// ~/Library/Application Support/Cairn (or "Cairn (name)").
    public static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(name.map { "Cairn (\($0))" } ?? "Cairn", isDirectory: true)
    }

    /// The Keychain service API keys are stored under.
    public static var keychainService: String { "dev.cairn.api-keys" + (name.map { "." + $0 } ?? "") }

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
