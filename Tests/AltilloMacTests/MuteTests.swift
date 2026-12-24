import Foundation
import Testing
@testable import Altillo
import AltilloCore

/// Muting alerts from the bell: how long it lasts, what it silences and what still gets through.
@MainActor
struct MuteTests {
    private static func makeDefaults(_ name: String = #function) -> UserDefaults {
        TestDefaultsJanitor.purgeStale()
        let suite = "me.badia.altillo.tests.mute.\(name.replacingOccurrences(of: "()", with: ""))-\(UUID().uuidString)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        return UserDefaults(suiteName: suite)!
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    @Test func eachDurationEndsWhenItSays() {
        let evening = date(23, 22, 30)
        #expect(MuteDuration.hour.end(from: evening) == date(23, 23, 30))
        #expect(MuteDuration.fourHours.end(from: evening) == date(24, 2, 30))
        #expect(MuteDuration.morning.end(from: evening, calendar: calendar) == date(24, 8))
        #expect(MuteDuration.morning.end(from: date(24, 1), calendar: calendar) == date(24, 8), "past midnight: this morning")
        #expect(MuteDuration.indefinitely.end(from: evening) == .distantFuture)
    }

    @Test func aMuteSurvivesARelaunchAndTheBellRemembersTheDuration() {
        let defaults = Self.makeDefaults()
        let settings = AltilloSettings(defaults: defaults)
        #expect(!settings.isMuted)
        #expect(settings.muteDuration == .hour)

        settings.mute(for: .indefinitely)
        #expect(AltilloSettings(defaults: defaults).mutedUntil == .distantFuture)
        settings.unmute()
        let relaunched = AltilloSettings(defaults: defaults)
        #expect(!relaunched.isMuted)
        #expect(relaunched.muteDuration == .indefinitely)
    }

    @Test func aMuteThatRanOutTurnsAlertsBackOn() {
        let defaults = Self.makeDefaults()
        let settings = AltilloSettings(defaults: defaults)
        let start = Date.now.addingTimeInterval(-2 * 60 * 60)
        settings.mute(for: .hour, now: start)
        #expect(!AltilloSettings(defaults: defaults).isMuted, "it ran out while Altillo was closed")

        settings.unmuteIfElapsed(now: start.addingTimeInterval(59 * 60))
        #expect(settings.isMuted)
        settings.unmuteIfElapsed(now: start.addingTimeInterval(60 * 60))
        #expect(!settings.isMuted)
    }

    @Test func theRestingNotchKeepsStillWhileMuted() {
        let settings = AltilloSettings(defaults: Self.makeDefaults())
        settings.leftEar = .automatic
        settings.rightEar = .shelf
        settings.earsVisibility = .always
        let model = NotchModel(settings: settings)
        #expect(!model.earsArrangement.isEmpty)
        settings.mute(for: .hour)
        #expect(model.earsArrangement.isEmpty)
        #expect(NotchChrome(model: model).face == .rest)
        settings.unmute()
        #expect(!model.earsArrangement.isEmpty)
    }

    @Test func onlyTheUsersOwnTimersRingWhileMuted() {
        let sources: [NotchAlert.Source] = [.calendar, .nowPlaying, .assistant, .usage, .agents, .home, .mail]
        #expect(sources.allSatisfy { !$0.ringsWhileMuted })
        #expect(NotchAlert.Source.timer.ringsWhileMuted)
    }
}
