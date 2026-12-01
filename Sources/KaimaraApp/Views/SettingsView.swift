import Agent
import EditorCore
import Providers
import SwiftUI
import Themes

/// One short page, in Kaimara's own controls: how the agent reaches a model
/// (signing in with a plan, or API keys), then appearance and the editor.
struct SettingsView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore
    @ObservedObject private var accounts = AccountsModel.shared
    @ObservedObject private var plan = PlanStore.shared
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        let p = theme.palette
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let profile = KaimaraProfile.name {
                    Text("Profile “\(profile)”: separate settings, keys and sign-ins.")
                        .font(.system(size: 11)).foregroundStyle(p.dim)
                }
                // A version on offer is the first thing in the window; otherwise Updates sits further down.
                if updates.available != nil { updatesSection }
                section("Sign in with your plan",
                        note: "Use a subscription you already have. Sign-in happens in your browser (Google, email or SSO); the vendor's own tool keeps the session, Kaimara never sees a password.") {
                    VStack(spacing: 2) {
                        ForEach(AccountService.allCases) { AccountRow(service: $0) }
                    }
                }
                section("API keys", note: "Billed by the provider per use. Keys are kept in your login Keychain, never in files. Ollama and LM Studio run on this Mac and need no key.") {
                    VStack(spacing: 6) {
                        ForEach(ProviderConfig.defaults.filter { $0.group == .apiKey }) { APIKeyRow(config: $0) }
                    }
                }
                section("Languages", note: "Run uses what your Mac already has. These are the languages Kaimara can download itself when one is missing: they go into Kaimara's own folder (Application Support › Kaimara › toolchains), need no administrator password and change nothing else. C, C++ and Swift come with Apple's Command Line Tools.") {
                    LanguagesSettings()
                }
                section("Plan", note: "Kaimara Pro is not for sale yet; this switch lets you see both. Free shows one line (a tip, later a sponsor) while the agent works. It is chosen without looking at your code or prompts, and nothing is sent anywhere for it. Pro shows no such line and opens the full usage meter.") {
                    row("This Mac is on") {
                        QuietSegments(options: [.init(PlanStore.Plan.free, title: "Free"), .init(.pro, title: "Pro")], selection: $plan.plan)
                    }
                }
                if updates.available == nil { updatesSection }
                section("Appearance") {
                    VStack(alignment: .leading, spacing: 10) {
                        row("Light theme") {
                            QuietMenuButton(title: name(theme.lightID), items: ThemeLibrary.bundled.filter { $0.appearance == .light }.map { t in
                                (t.name, t.id == theme.lightID, { theme.lightID = t.id })
                            })
                        }
                        row("Dark theme") {
                            QuietMenuButton(title: name(theme.darkID), items: ThemeLibrary.bundled.filter { $0.appearance == .dark }.map { t in
                                (t.name, t.id == theme.darkID, { theme.darkID = t.id })
                            })
                        }
                        row("Neon glow") { QuietToggleChip(title: theme.glow ? "On" : "Off", symbol: "sparkles", isOn: $theme.glow) }
                    }
                }
                section("Editor", note: "Reduce Motion in System Settings turns off caret fades and glides.") {
                    row("Caret") {
                        QuietSegments(options: [.init("smooth", title: "Smooth"), .init("classic", title: "Classic"), .init("solid", title: "Solid")],
                                      selection: $app.caretStyleRaw)
                    }
                }
            }
            .padding(24)
        }
        .frame(width: 560, height: 680)
        .background(p.panelBG)
        .onAppear { accounts.refresh() }
    }

    private var updatesSection: some View {
        section("Updates", note: "Kaimara looks at one small file on its own site to see whether a newer version exists. Nothing about you or your work is sent, and nothing is installed by itself: you choose when to download.") {
            UpdatesSettings()
        }
    }

    private func name(_ id: String) -> String { ThemeLibrary.bundled.first { $0.id == id }?.name ?? id }

    private func section<Content: View>(_ title: String, note: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(p.dim)
            content()
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(p.fg.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.hairline, lineWidth: 1))
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(p.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row<Trailing: View>(_ label: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(label).font(.system(size: 12.5)).foregroundStyle(theme.palette.fg)
            Spacer()
            trailing()
        }
    }
}

/// An API key: whether one is saved, a field to paste a new one, remove.
struct APIKeyRow: View {
    let config: ProviderConfig
    @EnvironmentObject var theme: ThemeStore
    @State private var draft = ""
    @State private var saved = false
    @State private var justSaved = false
    @FocusState private var focused: Bool
    private let secrets = KeychainSecretStore()

    var body: some View {
        let p = theme.palette
        HStack(spacing: 8) {
            Text(config.name).font(.system(size: 12.5)).foregroundStyle(p.fg).frame(width: 110, alignment: .leading)
            SecureField("", text: $draft, prompt: Text(saved ? "•••••••• saved" : "Paste key").foregroundStyle(p.dim.opacity(0.8)))
                .textFieldStyle(.plain).font(.system(size: 12)).focused($focused)
                .padding(.horizontal, 8).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(focused ? 0.075 : 0.05)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(focused ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
                .onSubmit(save)
            if !draft.isEmpty {
                QuietButton(title: "Save") { save() }
            } else if saved {
                if justSaved {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color(nsColor: p.lane(3)))
                }
                QuietButton(symbol: "trash", help: "Remove the key") {
                    try? secrets.setSecret(nil, for: config.keychainAccount)
                    saved = false
                }
            }
        }
        .onAppear { saved = !(secrets.secret(for: config.keychainAccount) ?? "").isEmpty }
    }

    private func save() {
        let v = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        try? secrets.setSecret(v, for: config.keychainAccount)
        draft = ""
        saved = true
        justSaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { justSaved = false }
    }
}
