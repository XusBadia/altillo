import AppKit
import EventKit
import Foundation

/// One read of the visible calendars serves both the five-minute alert and the next-event ear.
/// Only CalendarStore asks for access. Time boundaries use cached values, never another EventKit query.
@MainActor
final class CalendarAlertSource {
    private struct Options: Equatable {
        var alerts = false
        var nextEvent = false
        var hidden: Set<String> = []
        var enabled: Bool { alerts || nextEvent }
    }

    private let ears: EarsStore
    private let post: (NotchAlert) -> Void
    private let center: NotificationCenter
    private var options = Options()
    private var granted = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Task<Void, Never>?
    private(set) var refreshTask: Task<Void, Never>?
    /// A moved occurrence has a new identifier and can be announced again.
    private var alertedKeys: Set<String> = []

    var now: () -> Date = { .now }
    var hasAccess: () -> Bool = { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    var fetchEvents: @MainActor (Date, Set<String>, Bool) async -> [CalendarAlertEvent]

    init(ears: EarsStore, center: NotificationCenter = .default, post: @escaping (NotchAlert) -> Void) {
        self.ears = ears
        self.center = center
        self.post = post
        let calendar = UpcomingCalendar()
        fetchEvents = { await calendar.events(at: $0, hiding: $1, forAlerts: $2) }
    }

    func update(alerts: Bool, nextEvent: Bool, hiding hidden: Set<String>) {
        let next = Options(alerts: alerts, nextEvent: nextEvent, hidden: hidden)
        guard next != options || (next.enabled && granted != hasAccess()) else { return }
        if next.enabled != options.enabled {
            if next.enabled { observe() } else { stopObserving() }
        }
        // Never leave an event from a newly hidden calendar on screen while the replacement loads.
        if !next.nextEvent || next.hidden != options.hidden { ears.display(nil, at: now()) }
        options = next
        refresh()
    }

    func stop() {
        update(alerts: false, nextEvent: false, hiding: [])
    }

    private func refresh(debounce: Bool = false) {
        refreshTask?.cancel()
        refreshTask = nil
        timer?.cancel()
        timer = nil
        granted = options.enabled && hasAccess()
        guard granted else {
            ears.display(nil, at: now())
            return
        }

        refreshTask = Task { [weak self, options, now, fetchEvents] in
            if debounce { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let events = await fetchEvents(now(), options.hidden, options.alerts)
            guard !Task.isCancelled, let self else { return }
            self.refreshTask = nil
            let earEvents = options.nextEvent ? events.map(\.earEvent) : []
            self.schedule(earEvents: earEvents, alerts: options.alerts ? events : [])
        }
    }

    /// The ear and the alert may change at the very same instant. Wake once, then find the next boundary.
    private func schedule(earEvents: [EarEvent], alerts: [CalendarAlertEvent]) {
        let moment = now()
        // A read or a sleeping timer can outlive calendar access. Discard its snapshot in that case.
        guard hasAccess() else {
            granted = false
            timer = nil
            ears.display(nil, at: moment)
            return
        }
        let event = EarsLogic.relevantEvent(in: earEvents, now: moment)
        ears.display(event, at: moment)
        var wake = EarsLogic.nextBoundary(for: event, now: moment, upcoming: earEvents)
        while let next = CalendarAlertScheduling.nextAlert(events: alerts, now: moment, alreadyAlerted: alertedKeys) {
            if next.fireDate > moment {
                wake = min(wake ?? next.fireDate, next.fireDate)
                break
            }
            alertedKeys.insert(next.event.identifier)
            post(CalendarAlertBuilder.alert(for: next.event, now: moment))
        }
        guard let wake else { timer = nil; return }
        let delay = max(0.05, wake.timeIntervalSince(moment))
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.schedule(earEvents: earEvents, alerts: alerts)
        }
    }

    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(center, Notification.Name.EKEventStoreChanged), (center, .NSSystemClockDidChange),
                               (center, .NSCalendarDayChanged), (workspace, NSWorkspace.didWakeNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(debounce: name == .EKEventStoreChanged) }
            }
            observers.append((center, token))
        }
    }

    private func stopObserving() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }
}

/// EventKit and its mutable cache stay off the main actor. Only plain event values cross back to the UI.
private actor UpcomingCalendar {
    private lazy var store = EKEventStore()

    func events(at now: Date, hiding hidden: Set<String>, forAlerts: Bool) -> [CalendarAlertEvent] {
        guard !Task.isCancelled else { return [] }
        store.reset()
        let start = now - EarsLogic.nowGrace
        let horizon = now + 48 * 3600
        return CalendarVisibility.events(in: store, from: start, to: horizon, hiding: hidden)
            .compactMap { event in
                guard !event.isAllDay, event.status != .canceled, !Self.isDeclined(event) else { return nil }
                return Self.makeAlertEvent(from: event, forAlerts: forAlerts)
            }
    }

    /// Events you already said no to are noise (same check as `CalendarStore`).
    private static func isDeclined(_ event: EKEvent) -> Bool {
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }

    private static func makeAlertEvent(from ek: EKEvent, forAlerts: Bool) -> CalendarAlertEvent {
        let start = ek.startDate ?? .now
        // Recurring events share one identifier, so the start time makes the key unique per occurrence.
        let identifier = "\(ek.eventIdentifier ?? ek.title ?? "event")@\(start.timeIntervalSinceReferenceDate)"
        let title = (ek.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let location = forAlerts ? ek.location?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let attendeeNames = (forAlerts ? ek.attendees ?? [] : []).lazy
            .filter { !$0.isCurrentUser && $0.participantType == .person }
            .compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return CalendarAlertEvent(
            identifier: identifier,
            title: title.isEmpty ? String(localized: "Untitled") : title,
            start: start,
            end: ek.endDate ?? start,
            isAllDay: ek.isAllDay,
            location: location?.isEmpty == false ? location : nil,
            conferenceURL: forAlerts ? MeetingLink.find(url: ek.url, location: ek.location, notes: ek.notes) : nil,
            attendeeNames: Array(attendeeNames.prefix(2))
        )
    }
}

// MARK: - Plain data

/// What the scheduler needs from an event, free of EventKit so it can be built by hand in tests.
struct CalendarAlertEvent: Sendable, Equatable {
    /// Event identifier + start date: unique per occurrence, so a moved recurring event counts as a new one.
    var identifier: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var location: String?
    var conferenceURL: URL?
    /// Up to two attendees other than the user, for the "with Ana and Luis" detail line.
    var attendeeNames: [String]

    var earEvent: EarEvent { EarEvent(title: title, start: start, end: end, isAllDay: isAllDay) }
}

// MARK: - Scheduling (pure, testable)

enum CalendarAlertScheduling {
    /// PLAN §5.6: the peek fires five minutes before the event starts.
    static let leadTime: TimeInterval = 5 * 60
    /// Longer events (offsites, conferences) are not the kind of thing a 5-minute peek is for.
    static let maxDuration: TimeInterval = 12 * 60 * 60

    /// The next event worth a peek, and when to show it — five minutes before it starts, or right away if that
    /// moment has already passed (e.g. Altillo just launched, or a change notification arrived late).
    static func nextAlert(
        events: [CalendarAlertEvent], now: Date, alreadyAlerted: Set<String>
    ) -> (fireDate: Date, event: CalendarAlertEvent)? {
        let candidate = events.lazy
            .filter { !$0.isAllDay }
            .filter { $0.start > now }
            .filter { $0.end.timeIntervalSince($0.start) <= maxDuration }
            .filter { !alreadyAlerted.contains($0.identifier) }
            .min { $0.start < $1.start }
        guard let candidate else { return nil }
        let fireDate = candidate.start.addingTimeInterval(-leadTime)
        return (max(fireDate, now), candidate)
    }
}

// MARK: - Building the alert (pure, testable)

enum CalendarAlertBuilder {
    static func alert(for event: CalendarAlertEvent, now: Date) -> NotchAlert {
        NotchAlert(
            source: .calendar,
            symbol: event.conferenceURL != nil ? "video" : "calendar",
            title: event.title,
            detail: detail(for: event),
            trailing: trailing(for: event, now: now),
            isUrgent: true,
            module: .calendar,
            duration: .seconds(8)
        )
    }

    /// The location if there is one, otherwise up to two attendees ("with Ana and Luis").
    static func detail(for event: CalendarAlertEvent) -> String? {
        if let location = event.location { return location }
        guard !event.attendeeNames.isEmpty else { return nil }
        let joined = ListFormatter.localizedString(byJoining: event.attendeeNames)
        return String(localized: "with \(joined)")
    }

    /// "now" once the event has started (or is about to, within a minute), otherwise "in N min".
    static func trailing(for event: CalendarAlertEvent, now: Date) -> String {
        let minutes = Int(event.start.timeIntervalSince(now) / 60)
        return minutes > 0 ? String(localized: "in \(minutes) min") : String(localized: "now")
    }
}
