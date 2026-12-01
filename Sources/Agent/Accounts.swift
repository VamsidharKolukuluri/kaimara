import Foundation
import Providers

/// Signing in with a subscription (instead of an API key), through each
/// vendor's own command-line tool: Claude (Claude Code), ChatGPT (Codex) and
/// Gemini (Gemini CLI). Kaimara never sees a password or token: the tool opens
/// the vendor's sign-in page in the browser (where "Continue with Google"
/// and the like work) and keeps the session itself.
public enum AccountService: String, CaseIterable, Sendable, Identifiable {
    case claude, chatGPT, gemini

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claude: "Claude"
        case .chatGPT: "ChatGPT"
        case .gemini: "Gemini"
        }
    }

    public var detail: String {
        switch self {
        case .claude: "Pro or Max plan, through Claude Code"
        case .chatGPT: "Plus or Pro plan, through Codex"
        case .gemini: "Google account, through Gemini CLI"
        }
    }

    public var executable: String {
        switch self {
        case .claude: "claude"
        case .chatGPT: "codex"
        case .gemini: "gemini"
        }
    }

    /// Whether Kaimara's agent can use it yet (the others are listed as coming).
    public var agentReady: Bool { self == .claude }

    /// The provider entry that uses this account.
    public var providerID: String? { self == .claude ? "claude-code" : nil }

    /// The command that installs the tool.
    public func installCommand(hasBrew: Bool) -> String {
        switch self {
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        case .chatGPT: hasBrew ? "brew install --cask codex" : "npm install -g @openai/codex"
        case .gemini: hasBrew ? "brew install gemini-cli" : "npm install -g @google/gemini-cli"
        }
    }

    /// Arguments that start the browser sign-in.
    public var loginArguments: [String] {
        switch self {
        case .claude: ["auth", "login", "--claudeai"]
        case .chatGPT: ["login"]
        case .gemini: []
        }
    }

    public var logoutArguments: [String]? {
        switch self {
        case .claude: ["auth", "logout"]
        case .chatGPT: ["logout"]
        case .gemini: nil
        }
    }

    public func locate() -> URL? { locateExecutable(executable) }
}

/// Whether a tool is installed and signed in, and as whom.
public struct AccountStatus: Equatable, Sendable {
    public enum State: Equatable, Sendable { case notInstalled, signedOut, signedIn, unknown }
    public var state: State
    public var email: String?
    /// e.g. "Max", "Pro".
    public var plan: String?

    public init(state: State, email: String? = nil, plan: String? = nil) {
        self.state = state; self.email = email; self.plan = plan
    }

    public var summary: String {
        switch state {
        case .notInstalled: return "Not installed"
        case .signedOut: return "Not signed in"
        case .unknown: return "Couldn't check"
        case .signedIn:
            let who = email ?? "Signed in"
            return plan.map { "\(who) · \($0)" } ?? who
        }
    }

    /// Parses `claude auth status --json`.
    public static func parseClaude(_ json: Data) -> AccountStatus {
        guard let o = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return .init(state: .unknown) }
        guard o["loggedIn"] as? Bool == true else { return .init(state: .signedOut) }
        let plan = (o["subscriptionType"] as? String).flatMap { $0.isEmpty ? nil : $0.prefix(1).uppercased() + $0.dropFirst() }
        let method = o["authMethod"] as? String
        return .init(state: .signedIn, email: o["email"] as? String,
                     plan: plan ?? (method == "console" ? "API billing" : nil))
    }

    /// Parses `codex login status` (exit status and text).
    public static func parseCodex(status: Int32, output: String) -> AccountStatus {
        let t = output.lowercased()
        if status == 0 && t.contains("logged in") && !t.contains("not logged in") {
            return .init(state: .signedIn, plan: t.contains("chatgpt") ? "ChatGPT" : (t.contains("api key") ? "API key" : nil))
        }
        return .init(state: .signedOut)
    }

    /// Checks one service (runs its CLI briefly; call off the main thread).
    public static func check(_ service: AccountService) -> AccountStatus {
        guard let exe = service.locate() else { return .init(state: .notInstalled) }
        switch service {
        case .claude:
            guard let r = run(exe, ["auth", "status", "--json"]) else { return .init(state: .unknown) }
            return parseClaude(Data(r.output.utf8))
        case .chatGPT:
            guard let r = run(exe, ["login", "status"]) else { return .init(state: .unknown) }
            return parseCodex(status: r.status, output: r.output)
        case .gemini:
            let home = FileManager.default.homeDirectoryForCurrentUser
            let creds = home.appendingPathComponent(".gemini/oauth_creds.json")
            return .init(state: FileManager.default.fileExists(atPath: creds.path) ? .signedIn : .signedOut, plan: "Google")
        }
    }

    /// Runs a short command with the profile's CLI environment; nil if it couldn't start or took over 15 s.
    static func run(_ exe: URL, _ args: [String]) -> (status: Int32, output: String)? {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env.merge(KaimaraProfile.cliEnvironment) { _, new in new }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        // Read on another thread so a stuck tool can't hold this one past the timeout.
        let box = DataBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + 15) == .timedOut { p.terminate(); return nil }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: box.data, as: UTF8.self))
    }
}

/// Finds the first URL in text (sign-in tools print the page they open).
public func firstURL(in text: String) -> URL? {
    guard let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
    let ns = text as NSString
    for m in d.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        if let u = m.url, u.scheme == "https" { return u }
    }
    return nil
}

private final class DataBox: @unchecked Sendable { var data = Data() }
