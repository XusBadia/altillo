import Foundation
import SwiftUI

/// How long alerts stay muted, chosen from the bell in the open notch or the menu bar menu. While muted the resting
/// notch doesn't move: no peeks and no ears. It still opens when the user reaches for it, and their own timers
/// still ring.
enum MuteDuration: String, CaseIterable, Identifiable, Sendable {
    case hour, fourHours, morning, indefinitely

    var id: Self { self }

    /// The hour "until the morning" ends.
    static let morningHour = 8

    /// When a mute that starts at `now` ends. `.distantFuture`: only when the user turns alerts back on.
    func end(from now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .hour: now.addingTimeInterval(60 * 60)
        case .fourHours: now.addingTimeInterval(4 * 60 * 60)
        case .morning:
            calendar.nextDate(after: now, matching: DateComponents(hour: Self.morningHour), matchingPolicy: .nextTime)
                ?? now.addingTimeInterval(12 * 60 * 60)
        case .indefinitely: .distantFuture
        }
    }

    /// In a menu already titled "Mute Alerts".
    var title: String {
        switch self {
        case .hour: String(localized: "For 1 hour")
        case .fourHours: String(localized: "For 4 hours")
        case .morning: String(localized: "Until 8 in the morning")
        case .indefinitely: String(localized: "Until I turn them back on")
        }
    }

    /// On its own: what one click on the bell does.
    var actionTitle: String {
        switch self {
        case .hour: String(localized: "Mute alerts for 1 hour")
        case .fourHours: String(localized: "Mute alerts for 4 hours")
        case .morning: String(localized: "Mute alerts until 8 in the morning")
        case .indefinitely: String(localized: "Mute alerts until you turn them back on")
        }
    }
}

extension NotchAlert.Source {
    /// A timer is an alarm the user set on purpose: it rings even while alerts are muted.
    var ringsWhileMuted: Bool { self == .timer }
}

extension AltilloSettings {
    var isMuted: Bool { mutedUntil != nil }

    /// Mutes alerts, remembering the choice for the bell's next click.
    func mute(for duration: MuteDuration, now: Date = .now) {
        muteDuration = duration
        mutedUntil = duration.end(from: now)
    }

    func unmute() {
        guard isMuted else { return }
        mutedUntil = nil
    }

    /// Turns alerts back on once their time is up.
    func unmuteIfElapsed(now: Date = .now) {
        if let mutedUntil, mutedUntil <= now { self.mutedUntil = nil }
    }

    /// "Alerts muted until 18:40", or nil while they aren't.
    var muteStatus: String? {
        guard let mutedUntil else { return nil }
        guard mutedUntil != .distantFuture else { return String(localized: "Alerts muted") }
        return String(localized: "Alerts muted until \(mutedUntil.formatted(date: .omitted, time: .shortened))")
    }
}

/// The mute choices, shared by the menu bar menu and the bell's right-click menu.
struct MuteMenuItems: View {
    let settings: AltilloSettings

    var body: some View {
        if let status = settings.muteStatus {
            Section(status) {
                Button("Turn Alerts Back On") { settings.unmute() }
            }
        } else {
            Section("Mute Alerts") {
                ForEach(MuteDuration.allCases) { duration in
                    Button(duration.title) { settings.mute(for: duration) }
                }
            }
        }
    }
}
