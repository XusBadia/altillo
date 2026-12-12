import CoreGraphics
import Foundation

/// What the contextual left ear (`EarContent.automatic`) is about right now: the one thing most worth a glance.
///
/// One place decides the order (PLAN §4, "Orejas"): an agent asking for something beats an event about to start,
/// which beats the house (a door left open, lights on while nobody's home), a timer about to ring, then music
/// playing, a running timer and AI usage; with none of them the ear rests. Only sections the user has on and real data take part: design scenarios and sample content never reach
/// here, and the mirror never does (the camera only ever runs while its section is on screen).
enum NotchActivity: Equatable, Sendable {
    /// An agent is waiting for the user: a permission or an answer (`AgentsLogic.requestSignal`).
    case agentRequest(AgentRequestSignal)
    /// A timed event starting within `NotchActivityLogic.imminentWindow`, or that has just started.
    case imminentEvent(EarEvent)
    /// Something is playing in any app (paused doesn't count: the ear goes back to what it showed before).
    case playback(PlaybackSignal)
    /// The main AI provider's fullest limit, while it runs high (`UsageStore.contextualSignal`).
    case usage(UsageSignal)
    /// A kitchen timer: ringing or in its last minute (above the music), or just running (below it)
    /// (`TimerStore.contextualSignal`, phase 12).
    case timer(TimerSignal)
    /// The house has something to say: a door left open, lights on while nobody's home (`HomeStore`, docs/casa.md).
    case home(HomeSignal)
    case rest

    /// The section tapping the indicator opens.
    var module: NotchModule? {
        switch self {
        case .agentRequest: .agents
        case .imminentEvent: .calendar
        case .playback: .nowPlaying
        case .usage: .usage
        case .timer: .timer
        case .home: .home
        case .rest: nil
        }
    }
}

/// An agent waiting on the user, free of whatever source reports it.
struct AgentRequestSignal: Equatable, Sendable {
    var agentName: String
    var project: String?
}

/// What's playing, as far as the indicator needs it.
struct PlaybackSignal: Equatable, Sendable {
    var title: String
    var artist: String
    var appName: String
}

/// The main provider's fullest limit (session or week) used so far, 0…1.
struct UsageSignal: Equatable, Sendable {
    var providerName: String
    var fraction: Double
}

/// Everything the contextual ear could talk about, each `nil` when its source has nothing real to say.
struct NotchActivityInputs: Equatable, Sendable {
    var agentRequest: AgentRequestSignal?
    var nextEvent: EarEvent?
    var playback: PlaybackSignal?
    var usage: UsageSignal?
    var timer: TimerSignal?
    var home: HomeSignal?
}

// MARK: - Logic (pure, testable)

enum NotchActivityLogic {
    /// An event this close (or one that started under `EarsLogic.nowGrace` ago) outranks the music.
    static let imminentWindow: TimeInterval = 15 * 60

    /// The single activity the contextual ear shows, in priority order, among the sections that are on.
    static func resolve(_ inputs: NotchActivityInputs, enabled modules: Set<NotchModule>, now: Date) -> NotchActivity {
        resolveAll(inputs, enabled: modules, now: now).first ?? .rest
    }

    /// Every activity going on, most important first: the contextual ear shows the first, and an ear that would
    /// otherwise stay empty the next (`EarsArrangementLogic`). Never contains `.rest`.
    static func resolveAll(_ inputs: NotchActivityInputs, enabled modules: Set<NotchModule>, now: Date) -> [NotchActivity] {
        var activities: [NotchActivity] = []
        if modules.contains(.agents), let request = inputs.agentRequest {
            activities.append(.agentRequest(request))
        }
        if modules.contains(.calendar), let event = inputs.nextEvent, isImminent(event, now: now) {
            activities.append(.imminentEvent(event))
        }
        if modules.contains(.home), let home = inputs.home {
            activities.append(.home(home))
        }
        // A timer about to ring (or ringing) outranks the music; one that's just running comes after it.
        let timer = modules.contains(.timer) ? inputs.timer : nil
        if let timer, timer.isImminent || timer.isRinging {
            activities.append(.timer(timer))
        }
        if modules.contains(.nowPlaying), let playback = inputs.playback {
            activities.append(.playback(playback))
        }
        if let timer, !(timer.isImminent || timer.isRinging) {
            activities.append(.timer(timer))
        }
        if modules.contains(.usage), let usage = inputs.usage {
            activities.append(.usage(usage))
        }
        return activities
    }

    static func isImminent(_ event: EarEvent, now: Date) -> Bool {
        guard !event.isAllDay, event.end > now else { return false }
        let remaining = event.start.timeIntervalSince(now)
        return remaining <= imminentWindow && remaining > -EarsLogic.nowGrace
    }

    /// Whether a click (screen coordinates) lands on the left ear of a shape centred on the notch: left of the
    /// camera's clear band, inside the shape.
    static func isOnLeftEar(_ point: CGPoint, shape: CGRect, clearWidth: CGFloat) -> Bool {
        shape.contains(point) && point.x < shape.midX - clearWidth / 2
    }

    /// What VoiceOver reads for the indicator.
    static func accessibilityLabel(for activity: NotchActivity, now: Date) -> String {
        switch activity {
        case let .agentRequest(request):
            if let project = request.project, !project.isEmpty {
                return String(localized: "\(request.agentName) is waiting for you in \(project)")
            }
            return String(localized: "\(request.agentName) is waiting for you")
        case let .imminentEvent(event):
            return eventAccessibilityLabel(title: event.title, label: EarsLogic.label(for: event, now: now))
        case let .playback(playback):
            let title = playback.title.isEmpty ? playback.appName : playback.title
            if playback.artist.isEmpty { return String(localized: "Now playing: \(title)") }
            return String(localized: "Now playing: \(title) by \(playback.artist)")
        case let .usage(usage):
            return String(localized: "\(usage.providerName): \(NotchFormat.percent(usage.fraction)) used")
        case let .timer(timer):
            let name = timer.label.isEmpty ? String(localized: "Timer") : timer.label
            if timer.isRinging { return String(localized: "\(name): time's up") }
            return String(localized: "\(name) rings at \(timer.endsAt.formatted(date: .omitted, time: .shortened))")
        case let .home(home):
            return HomeEarLogic.sentence(home)
        case .rest:
            return String(localized: "Nothing going on")
        }
    }

    /// What VoiceOver reads for an event ear.
    static func eventAccessibilityLabel(title: String, label: EarsLogic.EventLabel) -> String {
        let name = title.isEmpty ? String(localized: "Next event") : title
        switch label {
        case .now: return String(localized: "\(name) is starting now")
        case .countdown(1): return String(localized: "\(name) in 1 minute")
        case let .countdown(minutes): return String(localized: "\(name) in \(minutes) minutes")
        case let .at(date): return String(localized: "\(name) at \(date.formatted(date: .omitted, time: .shortened))")
        }
    }

    /// One full sentence for the tooltip and VoiceOver, even when the visible title is truncated.
    static func earLabel(for item: EarItem) -> String {
        switch item {
        case let .agentRequest(request): accessibilityLabel(for: .agentRequest(request), now: .now)
        case let .agents(counts): AgentsLogic.earAccessibilityLabel(counts)
        case let .event(event, label): eventAccessibilityLabel(title: event.title, label: label)
        case let .playback(playback): accessibilityLabel(for: .playback(playback), now: .now)
        case let .usage(usage, _): accessibilityLabel(for: .usage(usage), now: .now)
        case let .timer(timer): accessibilityLabel(for: .timer(timer), now: .now)
        case let .home(home): HomeEarLogic.sentence(home)
        case let .shelf(count): String(localized: "\(NotchFormat.things(count)) on the shelf")
        case let .quiet(content): content.title
        }
    }

    /// What the indicator does when activated, for VoiceOver's hint.
    static func accessibilityHint(for activity: NotchActivity) -> String? {
        guard let module = activity.module else { return nil }
        return String(localized: "Opens \(module.title)")
    }
}
