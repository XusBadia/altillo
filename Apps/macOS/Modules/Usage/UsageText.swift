import AltilloCore
import AltilloUsage
import Foundation

/// Every sentence the usage section says, in one place and free of views so tests can read them: when a
/// limit refills, what went wrong (one clear sentence each, PLAN §4) and the status Settings shows per provider.
enum UsageText {
    // MARK: Windows

    /// "the session", "the week", "the Sonnet week": what a sentence says a limit is.
    static func phrase(for window: UsageWindow) -> String {
        switch window.kind {
        case .session: String(localized: "the session")
        case .weekly: String(localized: "the week")
        case .monthly: String(localized: "the month")
        case .modelWeekly, .other: window.label
        }
    }

    /// "Session", "Week", "Sonnet week": a limit's name at the start of a sentence or a row.
    static func name(for window: UsageWindow) -> String {
        switch window.kind {
        case .session: String(localized: "Session")
        case .weekly: String(localized: "Week")
        case .monthly: String(localized: "Month")
        case .modelWeekly, .other: window.label
        }
    }

    /// The window's length, short: "5 h", "7 d". Nil when unknown.
    static func length(of window: UsageWindow) -> String? {
        guard let duration = window.duration, duration > 0 else { return nil }
        let hours = Int((duration / 3600).rounded())
        if hours < 24 { return String(localized: "\(hours) h") }
        return String(localized: "\(Int((duration / 86_400).rounded())) d")
    }

    /// A moment, as short as it can be said: "16:10" today, "Fri 09:00" later this week, "3 Oct" beyond.
    static func moment(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if date.timeIntervalSince(now) < 6 * 86_400 {
            return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// "refills in 1 h 12 min", or, before the window has started (Claude's session before the first message),
    /// "starts with your next message". A longer limit without a date says so.
    static func refillsIn(_ window: UsageWindow, now: Date = .now) -> String {
        guard let resetsAt = window.resetsAt else {
            return window.kind == .session
                ? String(localized: "starts with your next message")
                : String(localized: "no refill date")
        }
        if resetsAt <= now { return String(localized: "refilling now") }
        return String(localized: "refills in \(NotchFormat.countdown(to: resetsAt, now: now))")
    }

    /// "refills 16:10", for the alert's figure.
    static func refillsAt(_ window: UsageWindow, now: Date = .now) -> String? {
        guard let resetsAt = window.resetsAt, resetsAt > now else { return nil }
        return String(localized: "refills \(moment(resetsAt, now: now))")
    }

    enum Tone: Equatable, Sendable { case calm, good, warning, critical }

    // MARK: Problems

    /// The command-line tool whose sign-in Altillo reads, to tell the user what to open.
    static func toolName(for id: UsageProviderID, displayName: String) -> String {
        switch id {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok CLI"
        case .gemini: "Antigravity"
        case .cursor: "Grok Build"
        case .muse: "Muse Code"
        case .ollama: "Ollama"
        default: displayName
        }
    }

    static func isOwnAccount(_ id: UsageProviderID) -> Bool {
        id == .claude || id == .codex || id == .gemini || id == .muse
    }

    /// One clear sentence about what went wrong, for the card and the tooltip.
    static func sentence(for problem: UsageProblem, provider id: UsageProviderID, displayName: String,
                         now: Date = .now) -> String {
        let tool = toolName(for: id, displayName: displayName)
        switch problem {
        case .notSignedIn:
            if isOwnAccount(id) { return String(localized: "Connect this account in Altillo Settings › Usage.") }
            return String(localized: "Sign in to \(tool) on this Mac and it shows up here.")
        case .sessionExpired:
            if isOwnAccount(id) { return String(localized: "Reconnect this account in Altillo Settings › Usage.") }
            return String(localized: "The sign-in expired. Open \(tool) once and it's back.")
        case let .rateLimited(retryAfter):
            if let retryAfter, retryAfter > now {
                return String(localized: "\(displayName) asked to slow down. Trying again at \(moment(retryAfter, now: now)).")
            }
            return String(localized: "\(displayName) asked to slow down. Trying again in a few minutes.")
        case .unreachable:
            return String(localized: "Couldn't reach \(displayName). Showing the last numbers.")
        case .unexpectedResponse:
            return String(localized: "\(displayName) answered in a way Altillo doesn't understand yet.")
        case .accessDenied:
            return String(localized: "Altillo wasn't allowed to read the \(tool) sign-in. Allow it when macOS asks.")
        }
    }

    /// A few words for tight places (the status line under the ring, Settings' row).
    static func shortStatus(for problem: UsageProblem) -> String {
        switch problem {
        case .notSignedIn: String(localized: "Not signed in")
        case .sessionExpired: String(localized: "Sign-in expired")
        case .rateLimited: String(localized: "Rate limited")
        case .unreachable: String(localized: "Unreachable")
        case .unexpectedResponse: String(localized: "Can't read it")
        case .accessDenied: String(localized: "Not allowed")
        }
    }

    /// Whether "Try again" can help (a rate limit has its own time; signing in happens elsewhere).
    static func canRetry(_ problem: UsageProblem) -> Bool {
        switch problem {
        case .rateLimited, .notSignedIn: false
        case .sessionExpired, .unreachable, .unexpectedResponse, .accessDenied: true
        }
    }

    // MARK: Settings

    /// What Settings says under a provider's name: "Connected · Max 20x", "Sign-in expired: open Claude Code once"…
    static func status(for entry: UsageStore.Entry, isEnabled: Bool = true, now: Date = .now) -> String {
        guard isEnabled else { return String(localized: "Monitoring off") }
        guard entry.isAvailable else {
            return String(localized: "Not set up on this Mac")
        }
        guard let usage = entry.usage else { return String(localized: "Checking…") }
        if let problem = usage.problem {
            switch problem {
            case .sessionExpired:
                if isOwnAccount(entry.id) { return String(localized: "Reconnect in Altillo") }
                return String(localized: "Sign-in expired: open \(toolName(for: entry.id, displayName: entry.displayName)) once")
            case .notSignedIn:
                return String(localized: "Not signed in on this Mac")
            default:
                return shortStatus(for: problem)
            }
        }
        let connected = String(localized: "Connected")
        if let plan = usage.plan, !plan.isEmpty { return "\(connected) · \(plan)" }
        return connected
    }
}

// MARK: - Setup hints

extension UsageText {
    /// How to set a provider up, in the user's language. The collectors (AltilloUsage) only carry an English hint;
    /// it's the fallback for any provider not listed here. Markdown backticks render as code in Settings.
    static func setupHint(for id: UsageProviderID, fallback: String) -> String {
        switch id.rawValue {
        case "claude": String(localized: "Connect Claude in Altillo")
        case "codex": String(localized: "Connect Codex in Altillo")
        case "cursor": String(localized: "Sign in to Grok Build on this Mac")
        case "copilot": String(localized: "Sign in to GitHub Copilot in your editor, or run `gh auth login`")
        case "gemini": String(localized: "Install Antigravity CLI (`agy` 1.5.22+) and connect in Altillo")
        case "grok": String(localized: "Sign in to the Grok CLI on this Mac (run `grok login`)")
        case "zai": String(localized: "Add a Z.ai API key to `~/.config/zai/key.json`")
        case "devin": String(localized: "Sign in to Devin on this Mac (run `devin auth login` or open the app)")
        case "opencode": String(localized: "Sign in to OpenCode Go in OpenCode on this Mac")
        case "muse": String(localized: "Connect Muse Code in Altillo")
        case "ollama": String(localized: "Add an Ollama API key to `~/.config/ollama/key.json`")
        default: fallback
        }
    }
}
