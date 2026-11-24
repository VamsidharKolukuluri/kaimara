import Agent
import EditorCore
import Providers
import SwiftUI
import Themes

/// One short page: appearance, editor feel, and provider keys.
struct SettingsView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore
    @State private var keyDrafts: [String: String] = [:]
    @State private var saved: String?

    private let secrets = KeychainSecretStore()

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Light theme", selection: $theme.lightID) {
                    ForEach(ThemeLibrary.bundled.filter { $0.appearance == .light }) { Text($0.name).tag($0.id) }
                }
                Picker("Dark theme", selection: $theme.darkID) {
                    ForEach(ThemeLibrary.bundled.filter { $0.appearance == .dark }) { Text($0.name).tag($0.id) }
                }
                Toggle("Neon glow (Synthwave '84)", isOn: $theme.glow)
            }
            Section("Editor") {
                Picker("Caret", selection: $app.caretStyleRaw) {
                    Text("Smooth").tag("smooth")
                    Text("Classic").tag("classic")
                    Text("Solid").tag("solid")
                }
                .pickerStyle(.segmented)
                Text("Reduce Motion in System Settings turns off caret fades and glides.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent providers") {
                ForEach(ProviderConfig.defaults.filter { $0.kind == .anthropic || $0.kind == .gemini || ($0.kind == .openAICompatible && $0.usesAPIKey) }) { cfg in
                    HStack {
                        Text(cfg.name).frame(width: 110, alignment: .leading)
                        SecureField(secrets.secret(for: cfg.keychainAccount) == nil ? "API key" : "•••••• (saved)",
                                    text: Binding(get: { keyDrafts[cfg.id] ?? "" }, set: { keyDrafts[cfg.id] = $0 }))
                        Button("Save") {
                            let v = keyDrafts[cfg.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
                            try? secrets.setSecret(v?.isEmpty == true ? nil : v, for: cfg.keychainAccount)
                            keyDrafts[cfg.id] = ""
                            saved = cfg.name
                        }
                    }
                }
                Text("Keys are stored in your login Keychain, never in files. Ollama, LM Studio and the Claude Code CLI need no key.")
                    .font(.caption).foregroundStyle(.secondary)
                if let saved { Text("Saved key for \(saved).").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 520)
    }
}
