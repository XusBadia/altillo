import AltilloCore
import AltilloHome
import CoreGraphics
import Foundation
import Observation
import ServiceManagement

/// User settings, stored in `UserDefaults` and shared by the notch and the Settings window.
@MainActor
@Observable
final class AltilloSettings {
    static let shared = AltilloSettings(loginItem: .system)

    /// Width of the open notch. Narrow by default: it should take as little room as possible.
    var openWidth: Double {
        didSet {
            let clamped = openWidth.clamped(to: Self.widthRange)
            guard clamped == openWidth else { openWidth = clamped; return }
            defaults.set(clamped, forKey: Key.openWidth)
        }
    }

    /// Width overrides for individual displays, keyed by `CGDirectDisplayID`. A disconnected display keeps its
    /// preference for when it comes back; unknown displays use `openWidth`.
    private(set) var displayWidths: [String: Double] {
        didSet { defaults.set(displayWidths, forKey: Key.displayWidths) }
    }

    func openWidth(for displayID: CGDirectDisplayID?) -> Double {
        guard let displayID, let width = displayWidths[String(displayID)] else { return openWidth }
        return width.clamped(to: Self.widthRange)
    }

    func setOpenWidth(_ width: Double, for displayID: CGDirectDisplayID?) {
        let width = width.clamped(to: Self.widthRange)
        guard let displayID else {
            openWidth = width
            return
        }
        displayWidths[String(displayID)] = width
    }

    func useDefaultWidth(for displayID: CGDirectDisplayID) {
        displayWidths.removeValue(forKey: String(displayID))
    }

    /// Modules shown in the notch, in order. The shelf is always first (`NotchModule.isAlwaysOn`).
    var modules: [NotchModule] {
        didSet { defaults.set(modules.map(\.rawValue), forKey: Key.modules) }
    }

    /// Open the notch on a sustained hover instead of requiring a click.
    var opensOnHover: Bool {
        didSet { defaults.set(opensOnHover, forKey: Key.opensOnHover) }
    }

    /// Start Altillo when the user logs in. Mirrors the real `SMAppService` status.
    var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Key.launchAtLogin)
            guard !isSyncingLoginItem else { return }
            do {
                try loginItem.setRegistered(launchAtLogin)
                launchAtLoginProblem = nil
            } catch {
                launchAtLoginProblem = launchAtLogin
                    ? String(localized: "Couldn't turn this on. Try moving Altillo to the Applications folder.")
                    : String(localized: "Couldn't turn this off. Remove it in System Settings › General › Login Items.")
                revertLaunchAtLogin(to: oldValue)
            }
        }
    }

    /// Set when registering or unregistering the login item failed; shown next to the toggle.
    private(set) var launchAtLoginProblem: String?

    /// Show the "drop something up here" hint while the shelf is empty.
    var showHintOnEmptyShelf: Bool {
        didSet { defaults.set(showHintOnEmptyShelf, forKey: Key.showHintOnEmptyShelf) }
    }

    /// Automatically add newly saved macOS screenshots as references on the shelf (R63, opt-in).
    var autoAddScreenshotsToShelf: Bool {
        didSet { defaults.set(autoAddScreenshotsToShelf, forKey: Key.autoAddScreenshotsToShelf) }
    }

    /// How long items stay in the shelf before Altillo clears them.
    var shelfExpiry: ShelfExpiry {
        didSet { defaults.set(shelfExpiry.rawValue, forKey: Key.shelfExpiry) }
    }

    /// A light tap on Force Touch trackpads when something snaps into place.
    var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: Key.hapticsEnabled) }
    }

    /// Global shortcut that opens the notch on the assistant, ready to type.
    var assistantHotKey: AssistantHotKey {
        didSet { defaults.set(assistantHotKey.rawValue, forKey: Key.assistantHotKey) }
    }

    /// Which screen (or screens) the notch lives on.
    var displayMode: DisplayMode {
        didSet { defaults.set(displayMode.rawValue, forKey: Key.displayMode) }
    }

    /// What the notch does while an app is full screen on its screen.
    var fullScreenBehaviour: FullScreenBehaviour {
        didSet { defaults.set(fullScreenBehaviour.rawValue, forKey: Key.fullScreenBehaviour) }
    }

    /// What sits in the left and right ears beside the resting notch.
    var leftEar: EarContent {
        didSet { defaults.set(leftEar.rawValue, forKey: Key.leftEar) }
    }

    var rightEar: EarContent {
        didSet { defaults.set(rightEar.rawValue, forKey: Key.rightEar) }
    }

    /// Ears only while they have something to say (a thing on the shelf, a song playing), or always.
    var earsVisibility: EarsVisibility {
        didSet { defaults.set(earsVisibility.rawValue, forKey: Key.earsVisibility) }
    }

    /// Ask may look things up on the web (sports results, news, anything live). Off by default: with it off,
    /// nothing the user types ever leaves the Mac.
    var assistantWebSearch: Bool {
        didSet { defaults.set(assistantWebSearch, forKey: Key.assistantWebSearch) }
    }

    /// How the calendar section lays out its day.
    var calendarStyle: CalendarStyle {
        didSet { defaults.set(calendarStyle.rawValue, forKey: Key.calendarStyle) }
    }

    /// Calendars the user chose not to see in Altillo (by `EKCalendar.calendarIdentifier`).
    var calendarHiddenIDs: Set<String> {
        didSet { defaults.set(Array(calendarHiddenIDs).sorted(), forKey: Key.calendarHiddenIDs) }
    }

    /// Show all-day events (birthdays, holidays) in the calendar section and ears.
    var calendarShowsAllDay: Bool {
        didSet { defaults.set(calendarShowsAllDay, forKey: Key.calendarShowsAllDay) }
    }

    /// Set when macOS refused the shortcut (another app already uses it); shown next to the picker.
    var assistantHotKeyProblem: String?

    /// Global shortcut that opens the notch on the clipboard, ready to search.
    var clipboardHotKey: ClipboardHotKey {
        didSet { defaults.set(clipboardHotKey.rawValue, forKey: Key.clipboardHotKey) }
    }

    /// Set when macOS refused the clipboard's shortcut; shown next to its picker.
    var clipboardHotKeyProblem: String?

    /// After picking a slip from the shortcut, paste it straight into the app you were in (needs Accessibility, to
    /// press ⌘V there). Off by default: picking only copies.
    var clipboardPastesDirectly: Bool {
        didSet { defaults.set(clipboardPastesDirectly, forKey: Key.clipboardPastesDirectly) }
    }

    /// Peek five minutes before an event starts (only with the calendar section on and access granted).
    var alertsForCalendar: Bool {
        didSet { defaults.set(alertsForCalendar, forKey: Key.alertsForCalendar) }
    }

    /// Peek when a new song starts in Music or Spotify. Off by default: the notch stays invisible until it matters.
    var alertsForNowPlaying: Bool {
        didSet { defaults.set(alertsForNowPlaying, forKey: Key.alertsForNowPlaying) }
    }

    /// Alerts are muted until then (`.distantFuture`: until the user turns them back on), nil while they aren't.
    /// Set it with `mute(for:)` and `unmute()`.
    var mutedUntil: Date? {
        didSet { defaults.set(mutedUntil, forKey: Key.mutedUntil) }
    }

    /// The last mute chosen: what one click on the bell does.
    var muteDuration: MuteDuration {
        didSet { defaults.set(muteDuration.rawValue, forKey: Key.muteDuration) }
    }

    /// A timer ringing plays a soft sound as well as peeking (the bell in the Timer section). On by default.
    var timerSound: Bool {
        didSet { defaults.set(timerSound, forKey: Key.timerSound) }
    }

    // MARK: AI usage (PLAN §5.2)

    /// Providers the user switched off in Settings › Sections › Usage. Stored as an opt-out list so every provider
    /// that is set up on this Mac is read by default, including ones a later version learns to read.
    ///
    /// Altillo reads every provider itself. Builds before 24-09-2026 could also read another usage app and stored
    /// that switch under "usageShowsOpenUsageSource"; nothing reads that key any more and it's left alone.
    var usageDisabledProviders: Set<UsageProviderID> {
        didSet { defaults.set(usageDisabledProviders.map(\.rawValue).sorted(), forKey: Key.usageDisabledProviders) }
    }

    /// Peek when a limit runs high, is used up, runs out early or refills (only with the usage section on).
    var alertsForUsage: Bool {
        didSet { defaults.set(alertsForUsage, forKey: Key.alertsForUsage) }
    }

    /// Percent-used levels that peek, ascending, each 1…99. Default 80 and 95.
    var usageAlertThresholds: [Int] {
        didSet {
            let clean = Self.normaliseThresholds(usageAlertThresholds)
            guard clean == usageAlertThresholds else { usageAlertThresholds = clean; return }
            defaults.set(clean, forKey: Key.usageAlertThresholds)
        }
    }

    /// Also peek when a limit that ran high refills.
    var usageAlertsWhenRefilled: Bool {
        didSet { defaults.set(usageAlertsWhenRefilled, forKey: Key.usageAlertsWhenRefilled) }
    }

    // Mail content never goes into UserDefaults; only explicit filters and alert preferences.
    var alertsForMail: Bool {
        didSet { defaults.set(alertsForMail, forKey: Key.alertsForMail) }
    }
    var mailAllowedSenders: String {
        didSet { defaults.set(mailAllowedSenders, forKey: Key.mailAllowedSenders) }
    }
    var mailAllowedAccounts: String {
        didSet { defaults.set(mailAllowedAccounts, forKey: Key.mailAllowedAccounts) }
    }

    // MARK: Home (docs/casa.md)

    /// The Home Assistant server, nil until the user connects one. Its token lives in the Keychain, never here.
    var homeServer: HomeServerConfig? {
        didSet {
            if let homeServer, let data = try? JSONEncoder().encode(homeServer) {
                defaults.set(data, forKey: Key.homeServer)
            } else {
                defaults.removeObject(forKey: Key.homeServer)
            }
        }
    }

    /// The Home section's pages and tiles (docs/casa-v2.md §2), saved as JSON. `pages[0]` is always Favourites.
    var homeLayout: HomeLayout {
        didSet {
            guard homeLayout != oldValue else { return }
            Self.save(homeLayout, to: defaults)
        }
    }

    /// Whether the first-connect suggestions already ran once (they never run again on their own).
    var homeDidAutoSuggest: Bool {
        didSet { defaults.set(homeDidAutoSuggest, forKey: Key.homeDidAutoSuggest) }
    }

    /// H1 shim: Favourites' entities in order (`HomeEntityID.rawValue`), hidden tiles included. Setting it rebuilds
    /// Favourites in that order, keeping each remaining tile's name, symbol, size and visibility.
    var homeFavourites: [String] {
        get { homeLayout.favouriteEntities.map(\.rawValue) }
        set { homeLayout.setFavourites(newValue.compactMap(HomeEntityID.init(rawValue:))) }
    }

    /// Reads the saved layout; the first time, builds it from H1's `homeFavourites` list and drops that key.
    private static func loadHomeLayout(from defaults: UserDefaults) -> HomeLayout {
        if let data = defaults.data(forKey: Key.homeLayout),
           let layout = try? JSONDecoder().decode(HomeLayout.self, from: data) {
            return layout
        }
        let legacy = (defaults.stringArray(forKey: Key.homeFavourites) ?? []).compactMap(HomeEntityID.init(rawValue:))
        let layout = HomeLayout(favourites: legacy)
        save(layout, to: defaults)
        defaults.removeObject(forKey: Key.homeFavourites)
        return layout
    }

    private static func save(_ layout: HomeLayout, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(layout) { defaults.set(data, forKey: Key.homeLayout) }
    }

    /// What rings: an `event.*` doorbell or a binary sensor (`HomeEntityID.rawValue`).
    var homeDoorbellTrigger: String? {
        didSet { defaults.set(homeDoorbellTrigger, forKey: Key.homeDoorbellTrigger) }
    }

    /// The camera whose picture comes with the ring.
    var homeDoorbellCamera: String? {
        didSet { defaults.set(homeDoorbellCamera, forKey: Key.homeDoorbellCamera) }
    }

    /// Peek when someone rings (only with the Home section on and a doorbell chosen). On by default.
    var alertsForHome: Bool {
        didSet { defaults.set(alertsForHome, forKey: Key.alertsForHome) }
    }

    // MARK: Live agents (PLAN §5.3)

    /// How long a coding agent's permission request waits for your answer in the notch before the agent asks in
    /// the terminal as usual, in seconds (one of `AgentHookCommand.waitChoices`; 2 minutes by default). It's part
    /// of the installed hooks' command line, so changing it asks to update them.
    var agentPermissionWait: Int {
        didSet { defaults.set(agentPermissionWait, forKey: Key.agentPermissionWait) }
    }

    // MARK: First run (phase 15)

    /// The welcome was finished or skipped. Off by default, so people who installed Altillo before the welcome
    /// existed see it once too.
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }

    func isUsageProviderEnabled(_ id: UsageProviderID) -> Bool { !usageDisabledProviders.contains(id) }

    func setUsageProvider(_ id: UsageProviderID, enabled: Bool) {
        if enabled { usageDisabledProviders.remove(id) } else { usageDisabledProviders.insert(id) }
    }

    /// Adds or removes one alert level.
    func setUsageAlertThreshold(_ percent: Int, enabled: Bool) {
        var levels = Set(usageAlertThresholds)
        if enabled { levels.insert(percent) } else { levels.remove(percent) }
        usageAlertThresholds = Array(levels)
    }

    /// What the alert evaluator needs, from the choices above.
    var usageAlertConfiguration: UsageAlertConfiguration {
        UsageAlertConfiguration(thresholds: usageAlertThresholds, limitReached: true,
                                refilled: usageAlertsWhenRefilled)
    }

    static let defaultUsageAlertThresholds = [80, 95]
    /// The levels offered in Settings.
    static let usageAlertThresholdChoices = [50, 80, 90, 95]

    private static func normaliseThresholds(_ values: [Int]) -> [Int] {
        Array(Set(values.filter { (1...99).contains($0) })).sorted()
    }

    static let widthRange: ClosedRange<Double> = 440...760
    static let widthPresets: [(name: String, value: Double)] = [
        (String(localized: "Narrow"), 480),
        (String(localized: "Medium"), 560),
        (String(localized: "Wide"), 680),
    ]
    /// Everything on by default: sections are easier to discover in the notch than in Settings.
    static let defaultModules: [NotchModule] = NotchModule.allCases.filter { !$0.isOptIn }

    private let defaults: UserDefaults
    private let loginItem: LoginItem
    /// Guards `launchAtLogin` writes that only mirror the system, so they never register anything back.
    private var isSyncingLoginItem = false

    private enum Key {
        static let openWidth = "openWidth"
        static let displayWidths = "displayWidths"
        static let modules = "modules"
        static let opensOnHover = "opensOnHover"
        static let launchAtLogin = "launchAtLogin"
        static let showHintOnEmptyShelf = "showHintOnEmptyShelf"
        static let autoAddScreenshotsToShelf = "autoAddScreenshotsToShelf"
        static let shelfExpiry = "shelfExpiry"
        static let knownModules = "knownModules"
        static let hapticsEnabled = "hapticsEnabled"
        static let assistantHotKey = "assistantHotKey"
        static let clipboardHotKey = "clipboardHotKey"
        static let clipboardPastesDirectly = "clipboardPastesDirectly"
        static let alertsForCalendar = "alertsForCalendar"
        static let alertsForNowPlaying = "alertsForNowPlaying"
        static let mutedUntil = "mutedUntil"
        static let muteDuration = "muteDuration"
        static let timerSound = "timerSound"
        static let displayMode = "displayMode"
        static let fullScreenBehaviour = "fullScreenBehaviour"
        static let leftEar = "leftEar"
        static let rightEar = "rightEar"
        static let earsVisibility = "earsVisibility"
        static let assistantWebSearch = "assistantWebSearch"
        static let calendarStyle = "calendarStyle"
        static let calendarHiddenIDs = "calendarHiddenIDs"
        static let calendarShowsAllDay = "calendarShowsAllDay"
        static let usageDisabledProviders = "usageDisabledProviders"
        static let alertsForUsage = "alertsForUsage"
        static let usageAlertThresholds = "usageAlertThresholds"
        static let usageAlertsWhenRefilled = "usageAlertsWhenRefilled"
        static let agentPermissionWait = "agentPermissionWait"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let homeServer = "homeServer"
        static let homeFavourites = "homeFavourites"
        static let homeLayout = "homeLayout"
        static let homeDidAutoSuggest = "homeDidAutoSuggest"
        static let homeDoorbellTrigger = "homeDoorbellTrigger"
        static let homeDoorbellCamera = "homeDoorbellCamera"
        static let alertsForHome = "alertsForHome"
        static let alertsForMail = "alertsForMail"
        static let mailAllowedSenders = "mailAllowedSenders"
        static let mailAllowedAccounts = "mailAllowedAccounts"
    }

    /// Modules every version before the assistant knew about. A stored list without `knownModules` comes from
    /// one of those versions, so anything newer is a module the user has never seen, not one they put away.
    static let legacyModules: [NotchModule] = [.shelf, .usage, .agents, .calendar, .mirror, .nowPlaying]

    init(defaults: UserDefaults = .standard, loginItem: LoginItem = .unmanaged) {
        self.defaults = defaults
        self.loginItem = loginItem
        let width = defaults.double(forKey: Key.openWidth)
        openWidth = width > 0 ? width.clamped(to: Self.widthRange) : 560
        let storedDisplayWidths = defaults.dictionary(forKey: Key.displayWidths) ?? [:]
        displayWidths = storedDisplayWidths.reduce(into: [:]) { result, entry in
            guard let width = entry.value as? NSNumber else { return }
            result[entry.key] = width.doubleValue.clamped(to: Self.widthRange)
        }
        let stored = (defaults.array(forKey: Key.modules) as? [String])?.compactMap(NotchModule.init)
        var modules = Self.normalise(stored ?? Self.defaultModules)
        // Sections added by an update arrive switched on (they're easier to discover in the notch than in
        // Settings), placed where they belong in the default order. Ones the user already knew keep their choice.
        let known = (defaults.array(forKey: Key.knownModules) as? [String])?.compactMap(NotchModule.init)
            ?? (stored == nil ? NotchModule.allCases : Self.legacyModules)
        let arrivals = NotchModule.allCases.filter { !known.contains($0) && !modules.contains($0) && !$0.isOptIn }
        for module in arrivals {
            let defaultIndex = NotchModule.allCases.firstIndex(of: module) ?? modules.endIndex
            modules.insert(module, at: min(defaultIndex, modules.endIndex))
        }
        let resolved = Self.normalise(modules)
        self.modules = resolved
        if !arrivals.isEmpty { defaults.set(resolved.map(\.rawValue), forKey: Key.modules) }
        defaults.set(NotchModule.allCases.map(\.rawValue), forKey: Key.knownModules)
        opensOnHover = defaults.object(forKey: Key.opensOnHover) as? Bool ?? true
        let rememberedLogin = defaults.object(forKey: Key.launchAtLogin) as? Bool ?? false
        // The system is the source of truth: the user may have changed it in System Settings.
        launchAtLogin = loginItem.isManaged ? loginItem.isRegistered() : rememberedLogin
        showHintOnEmptyShelf = defaults.object(forKey: Key.showHintOnEmptyShelf) as? Bool ?? true
        autoAddScreenshotsToShelf = defaults.object(forKey: Key.autoAddScreenshotsToShelf) as? Bool ?? false
        shelfExpiry = (defaults.string(forKey: Key.shelfExpiry).flatMap(ShelfExpiry.init)) ?? .never
        hapticsEnabled = defaults.object(forKey: Key.hapticsEnabled) as? Bool ?? true
        assistantHotKey = defaults.string(forKey: Key.assistantHotKey).flatMap(AssistantHotKey.init) ?? .controlOptionA
        clipboardHotKey = defaults.string(forKey: Key.clipboardHotKey).flatMap(ClipboardHotKey.init) ?? .controlOptionV
        clipboardPastesDirectly = defaults.bool(forKey: Key.clipboardPastesDirectly)
        alertsForCalendar = defaults.object(forKey: Key.alertsForCalendar) as? Bool ?? true
        alertsForNowPlaying = defaults.object(forKey: Key.alertsForNowPlaying) as? Bool ?? false
        mutedUntil = (defaults.object(forKey: Key.mutedUntil) as? Date).flatMap { $0 > .now ? $0 : nil }
        muteDuration = defaults.string(forKey: Key.muteDuration).flatMap(MuteDuration.init) ?? .hour
        timerSound = defaults.object(forKey: Key.timerSound) as? Bool ?? true
        displayMode = defaults.string(forKey: Key.displayMode).flatMap(DisplayMode.init) ?? .notch
        fullScreenBehaviour = defaults.string(forKey: Key.fullScreenBehaviour).flatMap(FullScreenBehaviour.init)
            ?? .dragOnly
        leftEar = defaults.string(forKey: Key.leftEar).flatMap(EarContent.init) ?? .automatic
        rightEar = defaults.string(forKey: Key.rightEar).flatMap(EarContent.init) ?? .shelf
        earsVisibility = defaults.string(forKey: Key.earsVisibility).flatMap(EarsVisibility.init) ?? .withActivity
        assistantWebSearch = defaults.object(forKey: Key.assistantWebSearch) as? Bool ?? false
        calendarStyle = defaults.string(forKey: Key.calendarStyle).flatMap(CalendarStyle.init) ?? .monthAndAgenda
        calendarHiddenIDs = Set(defaults.stringArray(forKey: Key.calendarHiddenIDs) ?? [])
        calendarShowsAllDay = defaults.object(forKey: Key.calendarShowsAllDay) as? Bool ?? true
        usageDisabledProviders = Set((defaults.stringArray(forKey: Key.usageDisabledProviders) ?? [])
            .map(UsageProviderID.init(rawValue:)))
        alertsForUsage = defaults.object(forKey: Key.alertsForUsage) as? Bool ?? true
        usageAlertThresholds = Self.normaliseThresholds(
            (defaults.array(forKey: Key.usageAlertThresholds) as? [Int]) ?? Self.defaultUsageAlertThresholds
        )
        usageAlertsWhenRefilled = defaults.object(forKey: Key.usageAlertsWhenRefilled) as? Bool ?? true
        agentPermissionWait = (defaults.object(forKey: Key.agentPermissionWait) as? Int)
            .flatMap { AgentHookCommand.waitChoices.contains($0) ? $0 : nil } ?? AgentHookCommand.defaultWait
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        homeServer = defaults.data(forKey: Key.homeServer).flatMap { try? JSONDecoder().decode(HomeServerConfig.self, from: $0) }
        homeLayout = Self.loadHomeLayout(from: defaults)
        homeDidAutoSuggest = defaults.bool(forKey: Key.homeDidAutoSuggest)
        homeDoorbellTrigger = defaults.string(forKey: Key.homeDoorbellTrigger)
        homeDoorbellCamera = defaults.string(forKey: Key.homeDoorbellCamera)
        alertsForHome = defaults.object(forKey: Key.alertsForHome) as? Bool ?? true
        alertsForMail = defaults.object(forKey: Key.alertsForMail) as? Bool ?? true
        mailAllowedSenders = defaults.string(forKey: Key.mailAllowedSenders) ?? ""
        mailAllowedAccounts = defaults.string(forKey: Key.mailAllowedAccounts) ?? ""
    }

    /// Applies a starting point (PLAN §4): which sections, in which order, and what the ears show. Everything
    /// else (width, behaviour, alerts) is left as the user had it.
    func apply(_ preset: NotchPreset) {
        modules = Self.normalise(preset.modules)
        leftEar = preset.leftEar
        rightEar = preset.rightEar
    }

    /// The preset the current sections and ears match exactly, if any.
    var matchingPreset: NotchPreset? {
        NotchPreset.allCases.first { preset in
            Self.normalise(preset.modules) == modules && preset.leftEar == leftEar && preset.rightEar == rightEar
        }
    }

    func isEnabled(_ module: NotchModule) -> Bool { modules.contains(module) }

    func setEnabled(_ module: NotchModule, _ enabled: Bool) {
        guard !module.isAlwaysOn else { return }
        if enabled {
            guard !modules.contains(module) else { return }
            modules.append(module)
        } else {
            modules.removeAll { $0 == module }
        }
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var updated = modules
        updated.move(fromOffsets: source, toOffset: destination)
        modules = Self.normalise(updated)
    }

    /// Re-reads the login item status (it can change in System Settings while Altillo runs).
    func refreshLaunchAtLogin() {
        guard loginItem.isManaged else { return }
        let registered = loginItem.isRegistered()
        guard registered != launchAtLogin else { return }
        isSyncingLoginItem = true
        launchAtLogin = registered
        isSyncingLoginItem = false
    }

    private func revertLaunchAtLogin(to value: Bool) {
        isSyncingLoginItem = true
        launchAtLogin = value
        isSyncingLoginItem = false
    }

    /// Always-on modules first, no duplicates, nothing unknown.
    private static func normalise(_ modules: [NotchModule]) -> [NotchModule] {
        var seen = Set<NotchModule>()
        let unique = modules.filter { seen.insert($0).inserted }
        let alwaysOn = NotchModule.allCases.filter(\.isAlwaysOn)
        return alwaysOn + unique.filter { !$0.isAlwaysOn }
    }
}

// MARK: - Shelf expiry

/// How long the shelf keeps what you leave up there. Used by the shelf module.
enum ShelfExpiry: String, CaseIterable, Identifiable, Codable, Sendable {
    case never, day, week

    var id: Self { self }

    /// Label in Settings.
    var title: String {
        switch self {
        case .never: String(localized: "Never")
        case .day: String(localized: "After a day")
        case .week: String(localized: "After a week")
        }
    }

    /// How long an item survives, or `nil` if it stays forever.
    var duration: TimeInterval? {
        switch self {
        case .never: nil
        case .day: 24 * 60 * 60
        case .week: 7 * 24 * 60 * 60
        }
    }
}

// MARK: - Screens

/// Where the notch appears (PLAN §4, "Pantallas").
enum DisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// The screen with a hardware notch; without one, the screen with the menu bar.
    case notch
    /// Always the screen with the menu bar.
    case main
    /// Every screen, each with its own island (or notch).
    case all
    /// Whichever screen the pointer is on.
    case cursor

    var id: Self { self }

    var title: String {
        switch self {
        case .notch: String(localized: "Automatic")
        case .main: String(localized: "The one with the menu bar")
        case .all: String(localized: "All of them")
        case .cursor: String(localized: "The one with the pointer")
        }
    }
}

/// What the notch does over a full-screen app.
enum FullScreenBehaviour: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Behaves as usual.
    case show
    /// Stays out of the way, but still takes files you drag up to it.
    case dragOnly
    /// Out of the way entirely.
    case hide

    var id: Self { self }

    var title: String {
        switch self {
        case .show: String(localized: "Stay as usual")
        case .dragOnly: String(localized: "Only when you drag something")
        case .hide: String(localized: "Hide")
        }
    }
}

// MARK: - Ears

/// What an ear beside the resting notch shows.
enum EarContent: String, CaseIterable, Identifiable, Codable, Sendable {
    case none
    /// Whatever matters most right now (`NotchActivity`): an agent asking, an event about to start, music playing,
    /// AI usage. Tapping it opens that section.
    case automatic
    /// How many things wait on the shelf.
    case shelf
    /// The next event and how long until it starts.
    case nextEvent
    /// A small equaliser while music plays.
    case nowPlaying
    /// The main AI provider's fullest limit, as a small ring and its figure.
    case usage
    /// How many agents are working, and the knocking hand when one waits (phase 4).
    case agents

    var id: Self { self }

    var title: String {
        switch self {
        case .none: String(localized: "Nothing")
        case .automatic: String(localized: "What matters now")
        case .shelf: String(localized: "Things on the shelf")
        case .nextEvent: String(localized: "Next event")
        case .nowPlaying: String(localized: "Music playing")
        case .usage: String(localized: "AI usage")
        case .agents: String(localized: "Agents")
        }
    }

    var symbol: String {
        switch self {
        case .none: "circle.dashed"
        case .automatic: "sparkles"
        case .shelf: "house"
        case .nextEvent: "calendar"
        case .nowPlaying: "waveform"
        case .usage: "gauge.with.needle"
        case .agents: "hand.raised"
        }
    }

    /// Every ear has real data (agents since phase 4). Kept so a future ear can be offered before it's ready.
    var isAvailable: Bool { true }

    /// The section a fixed indicator opens. Automatic resolves its section from the current activity.
    var module: NotchModule? {
        switch self {
        case .none, .automatic: nil
        case .shelf: .shelf
        case .nextEvent: .calendar
        case .nowPlaying: .nowPlaying
        case .usage: .usage
        case .agents: .agents
        }
    }
}

enum EarsVisibility: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Only while an ear has something to say.
    case withActivity
    /// Always, even with nothing to report (empty ears stay dark).
    case always

    var id: Self { self }

    var title: String {
        switch self {
        case .withActivity: String(localized: "Only when there's something")
        case .always: String(localized: "Always")
        }
    }
}

// MARK: - Calendar

/// Layout of the calendar section.
enum CalendarStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    /// What's left of today (or tomorrow) as a list.
    case agenda
    /// The month grid; picking a day lists its events.
    case month
    /// A compact month on the left and the chosen day's events beside it.
    case monthAndAgenda

    var id: Self { self }

    var title: String {
        switch self {
        case .agenda: String(localized: "Agenda")
        case .month: String(localized: "Month")
        case .monthAndAgenda: String(localized: "Month and agenda")
        }
    }
}

// MARK: - Presets

/// Starting points for the notch (PLAN §4): the user picks one and then adjusts.
enum NotchPreset: String, CaseIterable, Identifiable, Sendable {
    /// Just the shelf.
    case minimal
    /// Shelf, Ask, AI usage and agents.
    case developer
    /// Every section.
    case everything

    var id: Self { self }

    var title: String {
        switch self {
        case .minimal: String(localized: "Minimal")
        case .developer: String(localized: "Developer")
        case .everything: String(localized: "Everything")
        }
    }

    var explanation: String {
        switch self {
        case .minimal: String(localized: "Just the shelf. The notch stays out of sight.")
        case .developer: String(localized: "Shelf, Ask, AI usage and your agents.")
        case .everything: String(localized: "Every section, with what matters now beside the notch.")
        }
    }

    var modules: [NotchModule] {
        switch self {
        case .minimal: [.shelf]
        case .developer: [.shelf, .assistant, .usage, .agents]
        case .everything: NotchModule.allCases
        }
    }

    var leftEar: EarContent {
        switch self {
        case .minimal: .none
        case .developer, .everything: .automatic
        }
    }

    var rightEar: EarContent {
        switch self {
        case .minimal, .everything: .shelf
        case .developer: .agents
        }
    }
}

// MARK: - Assistant shortcut

/// The global shortcut that summons the assistant. A short list of combinations that don't clash with macOS's own
/// (⌘Space is Spotlight, ⌃Space switches input source, ⌥⌘Space opens a Finder search).
enum AssistantHotKey: String, CaseIterable, Identifiable, Codable, Sendable {
    case off, controlOptionA, optionSpace, controlOptionSpace

    var id: Self { self }

    /// Label in Settings, with the symbols a Mac user reads.
    var title: String {
        switch self {
        case .off: String(localized: "None")
        case .controlOptionA: "⌃⌥A"
        case .optionSpace: "⌥Space"
        case .controlOptionSpace: "⌃⌥Space"
        }
    }
}

// MARK: - Clipboard shortcut

/// The global shortcut that opens the clipboard history. Combinations apps rarely use (⇧⌘V is "Paste and Match
/// Style" in many, ⌥⌘V is Finder's "Move Item Here").
enum ClipboardHotKey: String, CaseIterable, Identifiable, Codable, Sendable {
    case off, controlOptionV, controlOptionC, controlShiftV

    var id: Self { self }

    var title: String {
        switch self {
        case .off: String(localized: "None")
        case .controlOptionV: "⌃⌥V"
        case .controlOptionC: "⌃⌥C"
        case .controlShiftV: "⌃⇧V"
        }
    }
}

// MARK: - Login item

/// The "open at login" registration, injected so tests never touch the real `SMAppService`.
struct LoginItem: Sendable {
    /// False for the test/preview double: then the stored preference is the source of truth.
    var isManaged: Bool
    var isRegistered: @Sendable () -> Bool
    var setRegistered: @Sendable (Bool) throws -> Void

    /// The real login item of Altillo.app.
    @MainActor static let system = LoginItem(
        isManaged: true,
        isRegistered: { SMAppService.mainApp.status == .enabled },
        setRegistered: { enabled in
            if enabled {
                guard SMAppService.mainApp.status != .enabled else { return }
                try SMAppService.mainApp.register()
            } else {
                guard SMAppService.mainApp.status == .enabled else { return }
                try SMAppService.mainApp.unregister()
            }
        }
    )

    /// Remembers the preference without touching the system. Default for injected instances.
    static let unmanaged = LoginItem(isManaged: false, isRegistered: { false }, setRegistered: { _ in })
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { min(max(self, range.lowerBound), range.upperBound) }
}
