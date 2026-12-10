import AltilloCore
import Foundation
import Testing
@testable import AltilloAgents

@Suite("Host inference: apps vs terminal")
struct AgentHostInferenceTests {
    @Test func claudeEntrypointsDistinguishAppsFromTerminal() {
        let t3 = AgentHostInference.claudeHost(entrypoint: "t3-code")
        #expect(t3?.appBundleID == "com.t3tools.t3code")
        #expect(t3?.appName == "T3 Code")
        #expect(t3?.kind == .app)
        #expect(t3?.canFocus == true)

        let desktop = AgentHostInference.claudeHost(entrypoint: "claude-desktop")
        #expect(desktop?.appBundleID == "com.anthropic.claudefordesktop")
        #expect(desktop?.kind == .app)

        let cli = AgentHostInference.claudeHost(entrypoint: "cli")
        #expect(cli?.kind == .terminal)
        #expect(cli?.appBundleID == nil)
        #expect(cli?.canFocus == false)

        let sdk = AgentHostInference.claudeHost(entrypoint: "sdk-ts")
        #expect(sdk?.kind == .app)
        #expect(sdk?.appName == nil)

        #expect(AgentHostInference.claudeHost(entrypoint: "sdk-cli") == nil)
    }

    @Test func codexOriginatorsDistinguishAppsFromTerminal() {
        let t3 = AgentHostInference.codexHost(originator: "T3 Code", source: "vscode")
        #expect(t3?.appBundleID == "com.t3tools.t3code")
        #expect(t3?.appName == "T3 Code")
        #expect(t3?.kind == .app)

        let desktop = AgentHostInference.codexHost(originator: "Codex Desktop", source: "vscode")
        #expect(desktop?.appBundleID == "com.openai.codex")
        #expect(desktop?.appName == "Codex")
        #expect(desktop?.kind == .app)

        let cli = AgentHostInference.codexHost(originator: "codex_cli_rs", source: "cli")
        #expect(cli?.kind == .terminal)

        let customApp = AgentHostInference.codexHost(originator: "Acme Studio (Beta)", source: "vscode")
        #expect(customApp?.appName == "Acme Studio")
        #expect(customApp?.kind == .app)

        #expect(AgentHostInference.codexHost(originator: "codex_exec", source: "exec") == nil)
    }

    @Test func classifiesHookHostsAndCleansBetaSuffixes() {
        let t3Hook = AgentHostInference.classifyHookHost(
            appBundleID: "com.t3tools.t3code", appName: "T3 Code (Beta)",
            terminalProgram: nil, terminalSessionID: nil, tty: nil, pid: 4200, entrypoint: "t3-code"
        )
        #expect(t3Hook.kind == .app)
        #expect(t3Hook.appName == "T3 Code")
        #expect(t3Hook.appBundleID == "com.t3tools.t3code")

        let ghostty = AgentHostInference.classifyHookHost(
            appBundleID: "com.mitchellh.ghostty", appName: "Ghostty",
            terminalProgram: "ghostty", terminalSessionID: nil, tty: "/dev/ttys003", pid: 5100, entrypoint: "cli"
        )
        #expect(ghostty.kind == .terminal)
        #expect(ghostty.appName == "Ghostty")

        let ttyOnly = AgentHostInference.classifyHookHost(
            appBundleID: nil, appName: nil, terminalProgram: "tmux", terminalSessionID: "%1",
            tty: "/dev/ttys004", pid: 5200, entrypoint: "cli"
        )
        #expect(ttyOnly.kind == .terminal)
    }

    @Test func sessionFilesPopulateHostOnSnapshotsAndStateMachine() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let claudeLine = Data("""
        {"type":"assistant","cwd":"/Users/me/repo","entrypoint":"t3-code","timestamp":"2026-12-10T10:00:00Z",
         "message":{"id":"m1","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Done?"}]}}
        """.utf8)
        let claudeSnap = try #require(ClaudeTranscript.snapshot(tail: [claudeLine], sessionID: "s1", modified: now))
        #expect(claudeSnap.host?.appBundleID == "com.t3tools.t3code")
        #expect(claudeSnap.host?.appName == "T3 Code")
        #expect(claudeSnap.host?.kind == .app)

        let session = AgentStateMachine.apply(claudeSnap, to: nil)
        #expect(session.host?.appBundleID == "com.t3tools.t3code")
        #expect(session.host?.kind == .app)

        let codexMetaLine = Data("""
        {"type":"session_meta","payload":{"id":"c1","cwd":"/Users/me/repo","originator":"T3 Code","source":"vscode","thread_source":"user"}}
        """.utf8)
        let meta = try #require(CodexRollout.meta(firstLine: codexMetaLine))
        let codexEnd = Data(#"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Ready"}}"#.utf8)
        let codexSnap = try #require(CodexRollout.snapshot(tail: [codexEnd], meta: meta, sessionID: "c1", modified: now))
        #expect(codexSnap.host?.appBundleID == "com.t3tools.t3code")
        #expect(codexSnap.host?.appName == "T3 Code")
        #expect(codexSnap.host?.kind == .app)
    }
}
