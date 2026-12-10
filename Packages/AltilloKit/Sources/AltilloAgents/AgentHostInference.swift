import AltilloCore
import Foundation

/// Pure classification of whether a live coding-agent session is hosted by a terminal emulator or a desktop/editor
/// app (such as T3 Code, Codex Desktop, Claude Desktop, Cursor, VS Code, Antigravity or Zed), from either hook
/// metadata or session-file headers (`entrypoint` in Claude transcripts, `originator`/`source` in Codex rollouts).
public enum AgentHostInference {
    /// Bundle identifiers of dedicated terminal emulators.
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
        "com.panic.Prompt3",
        "org.contourterminal.Contour",
    ]

    /// Strips prerelease channel suffixes ("T3 Code (Beta)" → "T3 Code") for concise UI labels.
    public static func cleanAppName(_ raw: String?) -> String? {
        guard var name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        for suffix in [" (Beta)", " (Alpha)", " (Nightly)", " (Canary)", " (Preview)"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Classifies a host discovered from a hook envelope (parent chain + environment).
    public static func classifyHookHost(
        appBundleID: String?,
        appName: String?,
        terminalProgram: String?,
        terminalSessionID: String?,
        tty: String?,
        pid: Int32?,
        entrypoint: String?
    ) -> AgentHost {
        let inferred = claudeHost(entrypoint: entrypoint)
        let bundleID = appBundleID ?? inferred?.appBundleID
        let name = cleanAppName(appName) ?? inferred?.appName

        let kind: AgentHost.Kind
        if let bundleID, terminalBundleIDs.contains(bundleID) {
            kind = .terminal
        } else if let inferred, inferred.kind == .app {
            kind = .app
        } else if bundleID != nil {
            kind = .app
        } else if tty != nil || terminalProgram != nil || inferred?.kind == .terminal {
            kind = .terminal
        } else {
            kind = .unknown
        }

        return AgentHost(
            appBundleID: bundleID,
            appName: name,
            terminalProgram: terminalProgram,
            terminalSessionID: terminalSessionID,
            tty: tty,
            pid: pid,
            kind: kind
        )
    }

    /// Infers the host from Claude Code's `entrypoint` transcript/env value (`t3-code`, `cli`, `sdk-ts`,
    /// `claude-desktop`, `claude-vscode`, …).
    public static func claudeHost(entrypoint: String?) -> AgentHost? {
        guard let raw = entrypoint?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "t3-code", "t3code", "t3 code":
            return AgentHost(appBundleID: "com.t3tools.t3code", appName: "T3 Code", kind: .app)
        case "claude-desktop":
            return AgentHost(appBundleID: "com.anthropic.claudefordesktop", appName: "Claude", kind: .app)
        case "claude-vscode", "vscode":
            return AgentHost(appBundleID: "com.microsoft.VSCode", appName: "VS Code", kind: .app)
        case "cursor":
            return AgentHost(appBundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor", kind: .app)
        case "antigravity":
            return AgentHost(appBundleID: "com.google.antigravity", appName: "Antigravity", kind: .app)
        case "windsurf":
            return AgentHost(appBundleID: "com.exafunction.windsurf", appName: "Windsurf", kind: .app)
        case "zed":
            return AgentHost(appBundleID: "dev.zed.Zed", appName: "Zed", kind: .app)
        case "cli":
            return AgentHost(kind: .terminal)
        case "sdk-cli":
            return nil // headless `claude -p`
        case let value where value.hasPrefix("sdk-") || value.contains("sdk"):
            return AgentHost(kind: .app)
        default:
            return nil
        }
    }

    /// Infers the host from Codex's `session_meta` `originator` and `source` fields (`T3 Code`, `Codex Desktop`,
    /// `codex_cli_rs`, `vscode`, `cli`, …).
    public static func codexHost(originator: String?, source: String?) -> AgentHost? {
        let orig = originator?.trimmingCharacters(in: .whitespacesAndNewlines)
        let src = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let orig, !orig.isEmpty {
            switch orig.lowercased() {
            case "t3 code", "t3-code", "t3code":
                return AgentHost(appBundleID: "com.t3tools.t3code", appName: "T3 Code", kind: .app)
            case "codex desktop", "codex_desktop", "codex app":
                return AgentHost(appBundleID: "com.openai.codex", appName: "Codex", kind: .app)
            case "cursor":
                return AgentHost(appBundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor", kind: .app)
            case "antigravity":
                return AgentHost(appBundleID: "com.google.antigravity", appName: "Antigravity", kind: .app)
            case "windsurf":
                return AgentHost(appBundleID: "com.exafunction.windsurf", appName: "Windsurf", kind: .app)
            case "zed":
                return AgentHost(appBundleID: "dev.zed.Zed", appName: "Zed", kind: .app)
            case "codex_vscode", "vscode", "visual studio code":
                return AgentHost(appBundleID: "com.microsoft.VSCode", appName: "VS Code", kind: .app)
            case "codex_cli_rs", "codex_cli":
                return AgentHost(kind: .terminal)
            case "codex_exec":
                return nil // headless
            default:
                if src == "vscode" || src == "app" || src == "desktop" {
                    let friendly = !orig.contains("_") ? cleanAppName(orig) : nil
                    return AgentHost(appName: friendly, kind: .app)
                }
            }
        }

        switch src {
        case "cli":
            return AgentHost(kind: .terminal)
        case "vscode", "app", "desktop":
            return AgentHost(kind: .app)
        default:
            return nil
        }
    }
}
