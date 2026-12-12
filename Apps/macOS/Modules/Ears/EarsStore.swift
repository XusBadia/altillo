import Foundation
import Observation

/// What the ears beside the resting notch have to say (PLAN §4, "Orejas").
///
/// Only the sources the chosen ears need ever run, and all of them are event-driven (PLAN §1.5):
/// - **Shelf**: read straight from the model, nothing to watch.
/// - **Next event**: CalendarAlertSource shares its read and timer with the ear. Neither requests access.
/// - **Music**: `NowPlayingStore`'s background listening, shared with the contextual ear and the new-song alert so
///   playback is only ever listened to once: the system's Now Playing stream for any app (Safari, Podcasts, VLC…),
///   or Music's and Spotify's own broadcasts when the store has fallen back to AppleScript. No polling either way.
/// - **AI usage**: `UsageStore`'s latest numbers (its own 5-minute rhythm), nothing extra.
/// - **Agents**: `AgentHub`'s sessions (hook events and session files), nothing extra.
/// - **What matters now** (`.automatic`): `NotchActivityLogic` over the sources above, only for sections that are on.
///
/// Ears set to nothing cost nothing.
@MainActor
@Observable
final class EarsStore {
    /// The event the next-event ear talks about, if there is one worth mentioning.
    private(set) var nextEvent: EarEvent?
    /// "Now" as of the last boundary. Bumped by the timer so the next-event text re-renders exactly when it changes.
    private(set) var clock = Date.now

    /// Avoid waking the notch for calendar syncs that didn't change the event or its label.
    func display(_ event: EarEvent?, at moment: Date) {
        if event != nextEvent {
            nextEvent = event
            clock = moment
        } else if let event, EarsLogic.label(for: event, now: moment) != nextEventLabel {
            clock = moment
        }
    }

    /// Whether an ear showing `content` has something to say right now.
    func hasActivity(_ content: EarContent, in model: NotchModel) -> Bool {
        switch content {
        case .none: false
        case .agents: model.settings.isEnabled(.agents) && model.agentHub.counts.active > 0
        case .usage: model.usage.primary != nil
        case .shelf: !model.shelf.isEmpty
        case .nextEvent: nextEvent != nil
        case .nowPlaying: model.nowPlaying.isPlaying
        case .automatic: model.contextualActivity != .rest
        }
    }

    /// What the next-event ear reads right now ("10:30", "in 12 min", "now").
    var nextEventLabel: EarsLogic.EventLabel? {
        guard let nextEvent else { return nil }
        return EarsLogic.label(for: nextEvent, now: clock)
    }
}

// MARK: - Plain data

/// What the next-event ear needs from an event, free of EventKit so tests can build it by hand.
struct EarEvent: Equatable, Sendable {
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
}

// MARK: - Logic (pure, testable)

enum EarsLogic {
    /// Under an hour away, the ear counts down ("in 12 min") instead of giving the time.
    static let countdownWindow: TimeInterval = 60 * 60
    /// For the first minutes of an event the ear says "now" (late for a call?); then it moves on to the next one.
    static let nowGrace: TimeInterval = 5 * 60

    enum EventLabel: Equatable, Sendable {
        /// More than an hour away: its start time.
        case at(Date)
        /// Under an hour away: whole minutes left, rounded up (so "in 1 min" until it starts).
        case countdown(minutes: Int)
        /// It has just started.
        case now
    }

    /// The calendar is read for a next-event ear, or for the contextual one while the calendar section is on.
    static func watchesCalendar(left: EarContent, right: EarContent, modules: [NotchModule]) -> Bool {
        left == .nextEvent || right == .nextEvent
            || ((left == .automatic || right == .automatic) && modules.contains(.calendar))
    }

    /// The players are listened to for a music ear, or for the contextual one while Now playing is on.
    static func watchesPlayback(left: EarContent, right: EarContent, modules: [NotchModule]) -> Bool {
        left == .nowPlaying || right == .nowPlaying || modules.contains(.nowPlaying)
    }

    /// The event worth an ear: the soonest timed one that starts later today (or within the hour, across midnight),
    /// or one that started less than `nowGrace` ago. All-day events are not something to be on time for.
    static func relevantEvent(in events: [EarEvent], now: Date, calendar: Calendar = .current) -> EarEvent? {
        guard !events.isEmpty else { return nil }
        let endOfToday = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        return events.lazy
            .filter { !$0.isAllDay && $0.end > now }
            .filter { $0.start > now - nowGrace }
            .filter { $0.start < endOfToday || $0.start.timeIntervalSince(now) < countdownWindow }
            .min { $0.start < $1.start }
    }

    static func label(for event: EarEvent, now: Date) -> EventLabel {
        let remaining = event.start.timeIntervalSince(now)
        if remaining <= 0 { return .now }
        if remaining >= countdownWindow { return .at(event.start) }
        return .countdown(minutes: Int((remaining / 60).rounded(.up)))
    }

    /// The next moment the ear must change: when the countdown starts, each time its minute ticks over, and when
    /// "now" gives way to the next event. An early event tomorrow can enter the countdown before midnight.
    static func nextBoundary(for event: EarEvent?, now: Date, upcoming: [EarEvent] = [],
                             calendar: Calendar = .current) -> Date? {
        guard let event else {
            guard !upcoming.isEmpty,
                  let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return nil }
            return upcoming.lazy.filter { !$0.isAllDay && $0.start >= midnight && $0.start < midnight + countdownWindow }
                .map { $0.start - countdownWindow }.min()
        }
        let remaining = event.start.timeIntervalSince(now)
        if remaining <= 0 { return min(event.end, event.start + nowGrace) }
        if remaining >= countdownWindow { return event.start - countdownWindow }
        // Whole minutes are rounded up, so the text changes each time `remaining` crosses a multiple of 60 s.
        let intoMinute = remaining.truncatingRemainder(dividingBy: 60)
        return now + (intoMinute == 0 ? 60 : intoMinute)
    }

    /// The ear's text. Short on purpose: an ear is 50 pt wide.
    static func text(for label: EventLabel) -> String {
        switch label {
        case let .at(date): date.formatted(date: .omitted, time: .shortened)
        case let .countdown(minutes): String(localized: "in \(minutes) min")
        case .now: String(localized: "now")
        }
    }

    /// The tightest version, for when "in 12 min" doesn't fit beside the glyph.
    static func compactText(for label: EventLabel) -> String {
        switch label {
        case let .at(date): date.formatted(date: .omitted, time: .shortened)
        case let .countdown(minutes): String(localized: "\(minutes) min")
        case .now: String(localized: "now")
        }
    }

    /// A player's "Player State": `true` playing, `false` paused or stopped, `nil` for anything unrecognised (which
    /// leaves the ear as it was).
    static func isPlaying(playerState: String?) -> Bool? {
        switch playerState {
        case "Playing": true
        case "Paused", "Stopped": false
        default: nil
        }
    }
}
