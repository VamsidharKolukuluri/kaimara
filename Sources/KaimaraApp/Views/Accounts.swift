import Agent
import AppKit
import Providers
import SwiftUI

/// Sign-in state of the subscription accounts (Claude, ChatGPT, Gemini),
/// checked through their CLIs in the background.
@MainActor
final class AccountsModel: ObservableObject {
    static let shared = AccountsModel()
    @Published private(set) var status: [AccountService: AccountStatus] = [:]
    @Published private(set) var checking: Set<AccountService> = []
    let hasBrew = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/brew")
        || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/brew")

    func refresh(_ only: AccountService? = nil) {
        for s in only.map({ [$0] }) ?? AccountService.allCases where !checking.contains(s) {
            checking.insert(s)
            Task.detached(priority: .utility) {
                let st = AccountStatus.check(s)
                await MainActor.run {
                    self.status[s] = st
                    self.checking.remove(s)
                }
            }
        }
    }

    func status(_ s: AccountService) -> AccountStatus? { status[s] }

    /// Signs out (runs the tool's logout), then re-checks.
    func signOut(_ s: AccountService) {
        guard let args = s.logoutArguments, let exe = s.locate() else { return }
        checking.insert(s)
        Task.detached {
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            p.environment = PTYCommand.environment()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            await MainActor.run { self.checking.remove(s); self.refresh(s) }
        }
    }
}

// MARK: Sign-in session

/// One run of a tool's sign-in (or install) in a pseudo-terminal: its output
/// is shown, the sign-in page can be reopened, and a code from the page can
/// be pasted back to it.
@MainActor
final class SignInSession: ObservableObject {
    enum Mode { case install, signIn }
    enum Phase: Equatable { case running, succeeded, failed(String) }
    let service: AccountService
    let mode: Mode
    @Published private(set) var phase: Phase = .running
    @Published private(set) var output = ""
    @Published private(set) var url: URL?
    private var process: PTYProcess?
    private var raw: [UInt8] = []

    init(service: AccountService, mode: Mode) {
        self.service = service
        self.mode = mode
    }

    func start() {
        phase = .running
        output = ""; raw = []; url = nil
        let exe: String, args: [String]
        switch mode {
        case .install:
            exe = "/bin/zsh"
            args = ["-lc", service.installCommand(hasBrew: AccountsModel.shared.hasBrew)]
        case .signIn:
            guard let e = service.locate() else { phase = .failed("\(service.executable) isn't installed."); return }
            exe = e.path
            args = service.loginArguments
        }
        let p = PTYProcess { [weak self] bytes in
            Task { @MainActor in self?.received(bytes) }
        }
        process = p
        do {
            try p.start(executable: exe, arguments: args, environment: PTYCommand.environment(),
                        directory: FileManager.default.homeDirectoryForCurrentUser, cols: 100, rows: 30)
        } catch {
            phase = .failed("\(error)"); return
        }
        Task { [weak self] in
            let code = await p.wait()
            await MainActor.run { self?.finished(code) }
        }
    }

    private func received(_ bytes: [UInt8]) {
        raw += bytes
        output = TerminalText.plain(raw)
        if url == nil, let u = firstURL(in: output) { url = u }
    }

    private func finished(_ code: Int32) {
        let accounts = AccountsModel.shared
        if mode == .install {
            phase = code == 0 && service.locate() != nil ? .succeeded : .failed("The install didn't finish (exit status \(code)). The details are below.")
            accounts.refresh(service)
            return
        }
        Task.detached { [service] in
            let st = AccountStatus.check(service)
            await MainActor.run {
                accounts.refresh(service)
                if st.state == .signedIn { self.phase = .succeeded }
                else { self.phase = .failed(code == 0 ? "Not signed in yet." : "Sign-in didn't finish (exit status \(code)).") }
            }
        }
    }

    /// Sends a code (or any answer) to the tool, as if typed and Return pressed.
    func send(_ text: String) {
        process?.write(Array((text.trimmingCharacters(in: .whitespacesAndNewlines) + "\r").utf8))
    }

    func cancel() { process?.stop() }
}

/// Shows sign-in and install in a small window of its own, so it works from
/// Settings, the agent panel or the welcome screen alike.
@MainActor
enum SignInWindow {
    private static var window: NSWindow?

    static func show(_ service: AccountService, mode: SignInSession.Mode) {
        window?.close()
        let session = SignInSession(service: service, mode: mode)
        let view = SignInView(session: session) { window?.close(); window = nil }
            .environmentObject(ThemeStore.shared)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view)
        w.center()
        w.level = .floating
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        session.start()
    }
}

struct SignInView: View {
    @ObservedObject var session: SignInSession
    let close: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @ObservedObject private var accounts = AccountsModel.shared
    @State private var code = ""
    @State private var showDetails = false

    var body: some View {
        let p = theme.palette
        let s = session.service
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                AccountMark(service: s).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.mode == .install ? "Install \(toolName)" : "Sign in to \(s.title)")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(p.fg)
                    Text(s.detail).font(.system(size: 11.5)).foregroundStyle(p.dim)
                }
            }
            .padding(.top, 14)

            switch session.phase {
            case .running:
                running
            case .succeeded:
                Label(successText, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13)).foregroundStyle(Color(nsColor: p.lane(3)))
            case .failed(let why):
                Label(why, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12.5)).foregroundStyle(Color(nsColor: p.lane(4)))
                    .fixedSize(horizontal: false, vertical: true)
            }

            details
            Spacer(minLength: 0)
            HStack {
                Spacer()
                switch session.phase {
                case .running:
                    QuietButton(title: "Cancel") { session.cancel(); close() }
                case .succeeded:
                    if session.mode == .install, s.locate() != nil {
                        QuietButton(title: "Sign in now", symbol: "person.crop.circle") { SignInWindow.show(s, mode: .signIn) }
                    }
                    QuietButton(title: "Done") { close() }
                case .failed:
                    QuietButton(title: "Close") { close() }
                    QuietButton(title: "Try again", symbol: "arrow.clockwise") { session.start() }
                }
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 16)
        .frame(width: 460, height: 360, alignment: .topLeading)
        .background(p.panelBG)
    }

    private var toolName: String {
        switch session.service {
        case .claude: "Claude Code"
        case .chatGPT: "Codex"
        case .gemini: "Gemini CLI"
        }
    }

    private var successText: String {
        if session.mode == .install { return "\(toolName) is installed." }
        let st = accounts.status(session.service)
        return "Signed in" + (st?.email.map { " as \($0)" } ?? "") + (st?.plan.map { " · \($0)" } ?? "") + "."
    }

    @ViewBuilder private var running: some View {
        let p = theme.palette
        if session.mode == .install {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Installing… this can take a minute.").font(.system(size: 12.5)).foregroundStyle(p.fg)
            }
            Text(session.service.installCommand(hasBrew: accounts.hasBrew))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Your browser opens \(session.service.title)'s sign-in page. Sign in there (with Google, email or SSO), then approve Kaimara's access.")
                        .font(.system(size: 12.5)).foregroundStyle(p.fg).fixedSize(horizontal: false, vertical: true)
                }
                if let url = session.url {
                    QuietButton(title: "Open the sign-in page again", symbol: "safari") { NSWorkspace.shared.open(url) }
                }
                Text("If the page shows a code, paste it here:").font(.system(size: 11.5)).foregroundStyle(p.dim)
                HStack(spacing: 6) {
                    QuietField(prompt: "Code", symbol: "key", text: $code) { submit() }
                    QuietButton(title: "Submit") { submit() }.disabled(code.isEmpty)
                }
            }
        }
    }

    private func submit() {
        guard !code.isEmpty else { return }
        session.send(code)
        code = ""
    }

    private var details: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(Motion.quick) { showDetails.toggle() } } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(showDetails ? 90 : 0))
                    Text("Details").font(.system(size: 11))
                }
                .foregroundStyle(p.dim).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showDetails {
                ScrollView {
                    Text(session.output.isEmpty ? "(no output yet)" : session.output)
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.dim)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 90)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(0.04)))
            }
        }
    }
}

/// A small round mark for each account (no vendor logos).
struct AccountMark: View {
    let service: AccountService
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        Circle().fill(p.tint.opacity(0.14))
            .overlay(Text(String(service.title.prefix(1))).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.tint))
    }
}

/// One account in Settings or onboarding: status and the next action.
struct AccountRow: View {
    let service: AccountService
    @ObservedObject private var accounts = AccountsModel.shared
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let st = accounts.status(service)
        HStack(spacing: 10) {
            AccountMark(service: service).frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(service.title).font(.system(size: 13, weight: .medium)).foregroundStyle(p.fg)
                    if !service.agentReady {
                        Text("coming next").font(.system(size: 10)).foregroundStyle(p.dim)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(p.fg.opacity(0.07)))
                    }
                }
                Text(accounts.checking.contains(service) && st == nil ? "Checking…" : (st.map { line($0) } ?? service.detail))
                    .font(.system(size: 11.5)).foregroundStyle(st?.state == .signedIn ? Color(nsColor: p.lane(3)) : p.dim)
                    .lineLimit(1)
            }
            Spacer()
            if accounts.checking.contains(service) { ProgressView().controlSize(.mini) }
            actions(st)
        }
        .padding(.vertical, 4)
        .opacity(service.agentReady ? 1 : 0.7)
    }

    private func line(_ st: AccountStatus) -> String {
        switch st.state {
        case .signedIn: st.summary
        case .notInstalled: "\(service.detail). Not installed."
        case .signedOut: "\(service.detail). Not signed in."
        case .unknown: "Couldn't check the sign-in."
        }
    }

    @ViewBuilder private func actions(_ st: AccountStatus?) -> some View {
        switch st?.state {
        case .signedIn?:
            if service.logoutArguments != nil {
                QuietButton(title: "Sign Out") { accounts.signOut(service) }
            }
        case .notInstalled?:
            QuietButton(title: "Install…", symbol: "arrow.down.circle") { SignInWindow.show(service, mode: .install) }
                .disabled(!service.agentReady)
        case .signedOut?, .unknown?:
            QuietButton(title: "Sign In…", symbol: "person.crop.circle") { SignInWindow.show(service, mode: .signIn) }
                .disabled(!service.agentReady)
        case nil:
            EmptyView()
        }
    }
}

/// Opens the Settings window (Accounts and API keys are at the top).
@MainActor
func openSettings() {
    NSApp.activate(ignoringOtherApps: true)
    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
}

/// Shown in an empty agent panel when the chosen model isn't ready yet:
/// sign in, add a key, or (on the demo) pick a real model.
struct ConnectCard: View {
    @ObservedObject var agent: AgentModel
    @ObservedObject private var accounts = AccountsModel.shared
    @EnvironmentObject var theme: ThemeStore

    enum Need { case chooseModel, account(AccountService), apiKey(String), none }

    static func need(_ cfg: ProviderConfig, accounts: AccountsModel) -> Need {
        if cfg.kind == .demo { return .chooseModel }
        if let a = cfg.account {
            let st = accounts.status(a)?.state
            return st == .signedIn || st == nil ? .none : .account(a)
        }
        if cfg.group == .apiKey, (KeychainSecretStore().secret(for: cfg.keychainAccount) ?? "").isEmpty { return .apiKey(cfg.name) }
        return .none
    }

    var body: some View {
        let p = theme.palette
        let need = Self.need(agent.config, accounts: accounts)
        VStack(alignment: .leading, spacing: 12) {
            switch need {
            case .chooseModel:
                Text("Connect a model").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.fg)
                Text("You're on the offline demo. Sign in with a plan you already have, or use an API key.")
                    .font(.system(size: 12)).foregroundStyle(p.dim).fixedSize(horizontal: false, vertical: true)
                AccountRow(service: .claude)
                if accounts.status(.claude)?.state == .signedIn {
                    QuietButton(title: "Use Claude", symbol: "checkmark") { agent.selectedID = "claude-code" }
                }
                HStack(spacing: 6) {
                    QuietButton(title: "Use an API key…", symbol: "key") { openSettings() }
                    Text("Anthropic, OpenAI, Gemini, DeepSeek, OpenRouter").font(.system(size: 10.5)).foregroundStyle(p.dim)
                }
            case .account(let a):
                Text("Sign in to use \(a.title)").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.fg)
                AccountRow(service: a)
            case .apiKey(let name):
                Text("Add your \(name) key").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.fg)
                Text("Keys are kept in your Keychain, never in files.").font(.system(size: 12)).foregroundStyle(p.dim)
                QuietButton(title: "Open Settings…", symbol: "key") { openSettings() }
            case .none:
                EmptyView()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(p.fg.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.hairline, lineWidth: 1))
        .onAppear { if accounts.status.isEmpty { accounts.refresh() } }
    }
}
