import AltilloCore
import AltilloUsage
import AppKit
import SwiftUI

/// One selected account per provider; replacing it clears the previous identity's readings and history.
struct UsageAccountSettings: View {
    let store: UsageStore?
    @State private var manager = UsageAccountManager.shared
    @AppStorage("usageSignInBrowser") private var browser = "system"
    @State private var pastedCode = ""
    @State private var copiedPrompt = false

    private static let providers: [UsageProviderID] = [.claude, .codex, .gemini, .muse]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Sign-in browser").font(.system(size: 11.5))
                Spacer(minLength: 8)
                Picker("Sign-in browser", selection: $browser) {
                    Text("System default").tag("system")
                    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") != nil {
                        Text(verbatim: "Google Chrome").tag("chrome")
                    }
                }
                .labelsHidden().frame(width: 155).controlSize(.small)
                .disabled(manager.connecting != nil)
            }
            ForEach(Self.providers, id: \.self) { provider in
                row(provider)
            }
            if let prompt = manager.prompt {
                promptBox(prompt)
            }
            Text("Connect in your browser. Altillo keeps its own session in this Mac’s Keychain (or a private `agy` profile for Antigravity); your CLI sessions stay separate. Antigravity refreshes manually only.")
                .settingsHint()
            if let message = manager.errorMessage {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Desvan.Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .onChange(of: manager.connecting) { _, connecting in
            if connecting == nil {
                pastedCode = ""
                copiedPrompt = false
            }
        }
        .task {
            if browser == "chrome", NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") == nil {
                browser = "system"
            }
            await manager.restore()
        }
    }

    private func row(_ provider: UsageProviderID) -> some View {
        let name = displayName(provider)
        let account = manager.accounts[provider]
        let entry = store?.entries.first { $0.id == provider }
        return HStack(spacing: 9) {
            AgentGlyph(provider: provider, name: name, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(Desvan.Typeface.rounded(12.5, weight: .semibold))
                    .foregroundStyle(Desvan.Palette.paper)
                if let account {
                    Text(account.label)
                        .font(.system(size: 11))
                        .foregroundStyle(Desvan.Palette.paperSecondary)
                        .lineLimit(1).truncationMode(.middle)
                        .privacySensitive()
                    if let entry {
                        Text(UsageText.status(for: entry))
                            .font(.system(size: 11))
                            .foregroundStyle(entry.usage?.problem == nil
                                             ? Desvan.Palette.paperSecondary : Desvan.Palette.warning)
                    }
                } else {
                    Text(disconnectedSubtitle(provider))
                        .font(.system(size: 11))
                        .foregroundStyle(Desvan.Palette.paperSecondary)
                }
            }
            Spacer(minLength: 8)
            if manager.connecting == provider {
                ProgressView().controlSize(.small)
                Button("Cancel") { manager.cancel() }.controlSize(.small)
            } else {
                Button(account == nil ? String(localized: "Connect…") : String(localized: "Reconnect…")) {
                    Task { await manager.connect(provider) }
                }
                .controlSize(.small)
                .disabled(manager.connecting != nil)
                if account != nil {
                    Menu {
                        if provider == .gemini, let store {
                            Button("Refresh Now") { store.refreshNow() }
                        }
                        Button("Disconnect") { Task { await manager.disconnect(provider) } }
                        if let url = dashboard(provider) {
                            Link("Open usage dashboard", destination: url)
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "Account options"))
                    .disabled(manager.connecting != nil)
                    if let store {
                        Toggle(name, isOn: Binding(
                            get: { store.settings.isUsageProviderEnabled(provider) },
                            set: { store.settings.setUsageProvider(provider, enabled: $0) }
                        ))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func promptBox(_ prompt: UsageAccountPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch prompt {
            case .pastedCode(let url):
                Text("Finish signing in with Google in your browser, then paste the authorization code here:")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Desvan.Palette.paperSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TextField("Paste authorization code", text: $pastedCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .onSubmit { submitCode() }
                    Button("Continue") { submitCode() }
                        .controlSize(.small)
                        .disabled(pastedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack(spacing: 10) {
                    Button("Open Browser") { UsageAccountOAuth.openSignInURL(url, browser: browser) }
                        .controlSize(.small)
                    Button(copiedPrompt ? "Copied" : "Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        copiedPrompt = true
                    }
                    .controlSize(.small)
                }
            case .deviceCode(let code, let url):
                Text("Confirm this code in your browser to connect Muse Code:")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Desvan.Palette.paperSecondary)
                HStack(spacing: 8) {
                    Text(verbatim: code)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Desvan.Palette.paper)
                        .textSelection(.enabled)
                    Spacer()
                    Button(copiedPrompt ? "Copied" : "Copy Code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        copiedPrompt = true
                    }
                    .controlSize(.small)
                    Button("Open Browser") { UsageAccountOAuth.openSignInURL(url, browser: browser) }
                        .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Desvan.Palette.woodRaised))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Desvan.Palette.hairlineStrong, lineWidth: 0.5))
    }

    private func submitCode() {
        let trimmed = pastedCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        manager.submitPastedCode(trimmed)
    }

    private func displayName(_ provider: UsageProviderID) -> String {
        switch provider {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Antigravity"
        case .muse: "Muse Code"
        default: provider.rawValue.capitalized
        }
    }

    private func disconnectedSubtitle(_ provider: UsageProviderID) -> String {
        switch provider {
        case .gemini:
            AntigravityCLI.locateExecutable() == nil
                ? String(localized: "Requires Antigravity CLI (agy 1.5.22+)")
                : String(localized: "Connect via Antigravity CLI (manual refresh)")
        case .muse:
            String(localized: "Connect with Meta device code")
        default:
            String(localized: "Connect your account")
        }
    }

    private func dashboard(_ provider: UsageProviderID) -> URL? {
        switch provider {
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .codex: URL(string: "https://chatgpt.com/codex/settings/usage")
        case .gemini: AntigravityCLI.installURL
        default: nil
        }
    }
}
