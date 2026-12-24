import AltilloCore
import AltilloDesign
import AppKit
import Observation
import SwiftUI

/// Wires input, drag detection and the state machine to the model and the panel.
@MainActor
final class NotchCoordinator {
    let model = NotchModel()

    private var machine = NotchStateMachine(opensOnHover: AltilloSettings.shared.opensOnHover)
    private let shelfStore: ShelfStore
    private let shelfUndoManager = UndoManager()
    /// The live notch: the one that opens, peeks and takes drops. Only ever one, on the screen the user works with.
    private var window: NotchWindowController?
    /// "All of them": the notch at rest on every other screen, keyed by display.
    private var restingNotches: [CGDirectDisplayID: RestingNotchController] = [:]
    /// The connected screens, refreshed on every screen change so the pointer's hot path never asks AppKit.
    private var screens: [ScreenDescriptor] = []
    /// Displays whose current space is a full-screen app (only tracked when the setting makes the notch step aside).
    private var fullScreenDisplays: Set<CGDirectDisplayID> = []
    private var displayMode: DisplayMode = .notch
    private var appliedScreenSettings: (mode: DisplayMode, fullScreen: FullScreenBehaviour)?
    private let input = InputMonitor()
    private lazy var menuBarClock = MenuBarClockInteraction { [weak self] in self?.model.drawer.setClockInUse($0) }
    private let sharingController = SharingController()
    private lazy var dragDetector = DragDetector(callbacks: .init(
        began: { [weak self] in
            // A new drag starts far away until it reports where it is (a stale value would flash the notch over a
            // full-screen app for a frame).
            self?.model.dragProximity = 0
            self?.send(.dragBegan)
        },
        moved: { [weak self] point in self?.dragMoved(to: point) },
        ended: { [weak self] in self?.dragEnded() }
    ))
    private var observers: [NSObjectProtocol] = []
    private var pendingTimers: [TimerKind: Task<Void, Never>] = [:]
    /// Turns alerts back on when the mute runs out. Apart from `pendingTimers`: a design scenario mustn't cancel it.
    private var muteExpiry: Task<Void, Never>?
    /// Only an identifier, so copied sender/subject can be revoked when the transient Mail envelope goes away.
    private var mailAlertMessageID: String?
    private var droppedDuringCurrentDrag = false
    /// A successful addition takes the next generic opening to the shelf, even if another section was last used.
    private var hasRecentShelfAddition = false
    /// The section the contextual ear stood for when the user reached for it (the hover's dwell or a click on it),
    /// honoured only by the open that same gesture causes.
    private var indicatorTarget: NotchModule?
    private var isHovering = false
    private var isStarted = false
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var swipe = SwipeTracker()
    private let hotKey = GlobalHotKey()
    private let screenshotWatcher = ScreenshotWatcher()
    /// Request ID the user has already opened via `⌃⌥Y` / `⌃⌥N` (R33): a second press decides on this ID only.
    private var hotkeyFocusedRequestID: String?
    /// The app in front when the clipboard's shortcut opened the notch: where a picked slip is pasted.
    private var pasteTarget: NSRunningApplication?
    private lazy var calendarAlerts = CalendarAlertSource(ears: model.ears) { [weak self] in self?.post($0) }
    private lazy var nowPlayingAlerts = NowPlayingAlertSource { [weak self] in self?.post($0) }
    private lazy var homeAlerts = HomeAlertSource(store: model.home) { [weak self] in self?.post($0) }
    /// The user's shelf, kept aside while a design scenario shows demo items.
    private var stashedShelf: (
        items: [ShelfItem], selection: Set<ShelfItem.ID>, isReceivingDrop: Bool, problem: String?
    )?

    private enum TimerKind { case hoverIntent, hoverSustained, closeGrace, alert, shelfExpiry, fullScreenSettle }

    init(shelfStore: ShelfStore = .standard) {
        self.shelfStore = shelfStore
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let restoration = shelfStore.restore(expiry: model.settings.shelfExpiry)
        model.shelf = restoration.items
        if case .recoveredFromCorruptSnapshot = restoration {
            DiagnosticLog.shared.record(DiagnosticLog.Category.shelf, "The damaged state was set aside; the shelf starts empty")
        } else if case .failed = restoration {
            model.shelfProblem = String(localized: "I couldn't restore the shelf. I've kept its data so nothing gets overwritten.")
        }
        shelfUndoManager.removeAllActions()
        updateUndoState()
        observeShelfExpiry()
        scheduleShelfExpiry()

        model.actions = NotchActions(
            send: { [weak self] event in
                guard let self else { return }
                self.send(event)
                // An explicit open (the menu's "Open Altillo", ⌘⌥A) takes keyboard focus, like a click on the notch:
                // Tab, the arrows and Esc work straight away, and VoiceOver lands inside.
                if event == .click, self.model.state == .open { self.window?.panel.makeKey() }
            },
            remove: { [weak self] in self?.remove($0) },
            removeDeparted: { [weak self] in self?.remove($0, undoable: false) },
            clearShelf: { [weak self] in self?.remove(Set(self?.model.shelf.map(\.id) ?? [])) },
            undo: { [weak self] in self?.undoShelfChange() },
            redo: { [weak self] in self?.redoShelfChange() },
            open: { item in
                if let url = item.fileURL { NSWorkspace.shared.open(url) }
                else if case let .link(url) = item.kind { NSWorkspace.shared.open(url) }
            },
            revealInFinder: { items in NSWorkspace.shared.activateFileViewerSelecting(items.compactMap(\.fileURL)) },
            quickLook: { items in QuickLookPresenter.show(items.compactMap(\.fileURL)) },
            share: { [weak self] items in self?.showSharePicker(for: items) },
            airDrop: { [weak self] items in self?.sendViaAirDrop(items, cleanupOwnedCopies: false) },
            openSettings: { SettingsWindowController.shared.show() },
            openDrawerSettings: { SettingsWindowController.shared.show(tab: .drawer) },
            addToShelf: { [weak self] items in self?.add(items) },
            takeKeyboardFocus: { [weak self] in
                guard let self, self.model.state == .open else { return }
                self.window?.panel.makeKey()
            },
            openFromIndicator: { [weak self] module in self?.openFromIndicator(module) },
            beginEditing: { [weak self] in self?.beginEditing() },
            endEditing: { [weak self] in self?.endEditing() },
            haptic: { Haptics.perform($0) },
            openHomeSettings: { SettingsWindowController.shared.show(tab: .home) }
        )
        model.assistant.context = AssistantContext(
            shelfItems: { [weak self] in self?.stashedShelf?.items ?? self?.model.shelf ?? [] },
            addToShelf: { [weak self] items in self?.add(items) },
            postAlert: { [weak self] alert in self?.post(alert) },
            isVisible: { [weak self] in self?.model.state == .open && self?.model.module == .assistant }
        )

        model.drawer.menuBarInteractionChanged = { [weak self] active in
            guard let self, let panel = self.window?.panel else { return }
            // The app's panel opens from the Drawer button with the notch still open. Status-item panels sit at
            // the status bar's level, below the notch's: step down to it meanwhile (still above the menu bar),
            // so the panel, ordered in later, draws on top.
            panel.level = active ? .statusBar : .mainMenu + 3
            // A close scheduled before the click must not fold the notch under the panel.
            if active { self.cancel(.closeGrace) }
            // Pointer moves were ignored meanwhile; catch up with where it is now.
            if !active { self.mouseMoved(to: NSEvent.mouseLocation) }
        }
        model.drawer.foldNotchForClick = { [weak self] in
            guard let self else { return }
            self.cancel(.hoverIntent)
            self.cancel(.hoverSustained)
            self.isHovering = false
            self.send(.escape)
        }
        model.drawer.notchVisibleFrame = { [weak self] in
            guard let self, let window = self.window, window.isShown, self.model.state == .open else { return nil }
            return window.visibleShapeScreenRect
        }
        appliedScreenSettings = (model.settings.displayMode, model.settings.fullScreenBehaviour)
        arrangeScreens()
        model.drawer.start()
        input.mouseMoved = { [weak self] in self?.mouseMoved(to: $0) }
        input.mouseDown = { [weak self] point, isLocal, isRight in
            self?.mouseDown(at: point, isLocal: isLocal, isRight: isRight)
        }
        input.start()
        dragDetector.start()
        observeDropTargetGeometry()
        installKeyMonitor()
        installScrollMonitor()
        model.mail.onMessage = { [weak self] message in
            guard let self, self.model.settings.alertsForMail else { return }
            let alert = NotchAlert(source: .mail, symbol: "envelope.fill", title: message.subject,
                                  detail: message.sender, trailing: String(localized: "New mail"),
                                  module: .mail, duration: .seconds(6))
            self.post(alert)
            if self.model.alert?.id == alert.id { self.mailAlertMessageID = message.messageID }
        }
        model.mail.onRevocation = { [weak self] messageID in self?.revokeMailAlert(messageID) }
        observeMailFilters()
        observeSettings()
        observeMute()
        observeAgentHotKeys()
        // AI usage: last numbers from disk at once, then its own 5-minute rhythm (paused while the Mac sleeps).
        model.usage.postAlert = { [weak self] alert in self?.post(alert) }
        model.usage.start()
        // Live agents: hook events over the socket plus the agents' own session files (phase 4).
        model.agentHub.postAlert = { [weak self] alert in self?.post(alert) }
        // A slip picked after the clipboard's shortcut, with "paste into the app in front" on.
        model.clipboard.onPasteRequest = { [weak self] in self?.pasteIntoFrontApp() }
        // Muted, nobody would see a request waiting in the notch: the agent asks in the terminal straight away.
        model.agentHub.holdsHooks = { [weak model] in
            guard let settings = model?.settings else { return true }
            return settings.isEnabled(.agents) && !settings.isMuted
        }
        model.agentHub.start()
        // Kitchen timers (phase 12): running ones come back from disk and ring with the notch closed.
        model.timers.postAlert = { [weak self] alert in self?.post(alert) }
        model.timers.start()
        // Keep Awake only observes lifecycle events here; an assertion starts solely after an explicit button tap.
        model.keepAwake.start()
        // `-openModule usage` (with `-openAltillo YES`) opens on that section: reviews of live data without a click.
        if let name = UserDefaults.standard.string(forKey: "openModule"), let module = NotchModule(rawValue: name),
           model.settings.modules.contains(module) {
            model.jump(to: module)
            if UserDefaults.standard.bool(forKey: "openAltillo") { indicatorTarget = module }
        }

        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        // Settings › Sections › "Customize in the Notch…".
        observers.append(center.addObserver(forName: .altilloCustomizeNotch, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginEditing() }
        })
        // Displays connected, disconnected, rearranged or resized; the lid closed with an external display.
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.arrangeScreens() } })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated {
            self?.arrangeScreens()
            self?.expireShelf()
            self?.model.settings.unmuteIfElapsed()
        } })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.arrangeScreens() } })
        observers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.arrangeScreens() } })
        // Going to sleep (or to another user's session) with the notch open, peeking or armed for a drag: it comes
        // back at rest, never stuck open or stuck taking clicks.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetToIdle() }
            })
        }
        // A full-screen app arrives or leaves with a space change; a game or a presentation that hides the menu bar
        // on its own arrives with its app.
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fullScreenMayHaveChanged() }
            })
        }
        observers.append(center.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated {
            self?.expireShelf()
            self?.applyMute()
        } })
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        persistShelf()
        cancelAllTimers()
        muteExpiry?.cancel()
        muteExpiry = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        hotKey.unregister()
        screenshotWatcher.stop()
        calendarAlerts.stop()
        nowPlayingAlerts.update(enabled: false)
        homeAlerts.update(enabled: false)
        model.home.setModuleEnabled(false)
        model.nowPlaying.watchInBackground(false)
        model.usage.stop()
        model.agentHub.stop()
        model.timers.stop()
        model.keepAwake.stop()
        model.mail.stop()
        input.stop()
        menuBarClock.stop()
        dragDetector.stop()
        model.drawer.stop()
        observers.forEach {
            NotificationCenter.default.removeObserver($0)
            NSWorkspace.shared.notificationCenter.removeObserver($0)
        }
        observers.removeAll()
    }

    /// Freezes the notch in a design-review scenario (nil returns to normal behaviour).
    func show(_ scenario: DesignScenario?) {
        cancelAllTimers()
        if let scenario {
            if model.scenario == nil {
                stashedShelf = (model.shelf, model.selection, model.isReceivingDrop, model.shelfProblem)
            }
            model.jump(to: scenario.module)
            model.shelf = scenario.showsDemoShelf ? model.demo.shelfItems : []
            model.selection = []
            model.isReceivingDrop = scenario == .openShelfLoading
            model.shelfProblem = scenario == .openShelfError
                ? String(localized: "I couldn't put away what you dropped. You can try again.")
                : nil
            model.alert = switch scenario {
            case .peekAlert: .demoMeeting
            case .peekDoorbell: .demoDoorbell
            default: nil
            }
            machine = NotchStateMachine(state: scenario.state)
        } else {
            model.alert = nil
            restoreStashedShelf()
            machine = NotchStateMachine(opensOnHover: model.settings.opensOnHover)
        }
        model.scenario = scenario
        if scenario == .peekDoorbell { model.shownHome.ringDemoDoorbell() }
        apply()
    }

    private func restoreStashedShelf() {
        guard let stashed = stashedShelf else { return }
        model.shelf = stashed.items
        model.selection = stashed.selection
        model.isReceivingDrop = stashed.isReceivingDrop
        model.shelfProblem = stashed.problem
        stashedShelf = nil
        scheduleShelfExpiry()
    }

    // MARK: - Screens

    /// Puts the notch on the screens the display mode asks for. Idempotent: it runs on every screen change, wake,
    /// session switch and display-mode change, reuses the panels it has and never leaves two live notches.
    private func arrangeScreens() {
        displayMode = model.settings.displayMode
        screens = ScreenService.descriptors
        trackMenuBarClock(at: NSEvent.mouseLocation)
        guard let plan = ScreenService.plan(
            for: displayMode, screens: screens, pointer: NSEvent.mouseLocation,
            currentLive: window?.screenID, canMove: canMoveLive
        ) else {
            // No screen at all (the lid closed without an external display): nothing to show until one is back.
            window?.setShown(false)
            restingNotches.values.forEach { $0.setShown(false) }
            return
        }
        placeLive(on: plan.live)

        // Resting notches for every screen in "All of them" (the live one's stays hidden under it).
        let restingIDs = plan.screens.count > 1 ? Set(plan.screens.map(\.id)) : []
        for (id, resting) in restingNotches where !restingIDs.contains(id) {
            resting.close()
            restingNotches[id] = nil
        }
        for screen in plan.screens where restingIDs.contains(screen.id) {
            if let resting = restingNotches[screen.id] {
                resting.update(screen: screen)
            } else {
                restingNotches[screen.id] = RestingNotchController(screen: screen)
            }
        }
        let kind = plan.live.hasNotch ? "notch" : "island"
        DiagnosticLog.shared.record("screens", "\(screens.count) screen(s), mode \(displayMode.rawValue), live on "
            + "\(plan.live.id) (\(kind)), \(restingNotches.count) resting")
        refreshFullScreen()
        apply()
    }

    /// The live notch may change screens only while nobody is using it: at rest, or waiting for a drag to come close.
    private var canMoveLive: Bool {
        model.scenario == nil && (machine.state == .idle || machine.state == .dragArmed)
    }

    /// Moves the live notch (creating it the first time) and gives the views that screen's notch or island.
    private func placeLive(on screen: ScreenDescriptor) {
        guard let window else {
            let controller = NotchWindowController(screen: screen, model: model)
            controller.dropTarget.zoneAt = { [weak self, weak controller] point in
                guard let self, let controller else { return nil }
                return self.dropZone(at: point, in: controller.dropTarget)
            }
            controller.dropTarget.onZoneChanged = { [weak self] zone in self?.model.dropZone = zone }
            controller.dropTarget.onAirDrop = { [weak self] items in self?.sendViaAirDrop(items) }
            controller.dropTarget.onAsk = { [weak self] items in self?.askAbout(items) }
            // Accepted before slow file promises (Photos, Mail) resolve, so the notch stays open while they arrive.
            controller.dropTarget.onDropAccepted = { [weak self] in self?.dropAccepted() }
            controller.panel.onCloseRequest = { [weak self] in self?.send(.escape) }
            controller.dropTarget.onDrop = { [weak self] items in self?.receive(items) }
            window = controller
            syncModelGeometry(with: screen)
            return
        }
        let changedScreen = window.screenID != screen.id
        guard window.update(screen: screen) else { return }
        syncModelGeometry(with: screen)
        guard changedScreen else { return }
        // The pointer is somewhere else now: hovering starts over on this screen.
        cancel(.hoverIntent)
        cancel(.hoverSustained)
        isHovering = false
        // Only a screen that went away moves a notch in use; it comes back at rest rather than open elsewhere.
        if machine.state != .idle, machine.state != .dragArmed { resetToIdle() }
        updatePanelVisibility()
    }

    /// The chrome follows the live screen's notch (or island) at once: the move is a jump, not a morph.
    private func syncModelGeometry(with screen: ScreenDescriptor) {
        let size = screen.geometry.notchRect.size
        guard model.notchSize != size || model.hasNotch != screen.hasNotch || model.activeDisplayID != screen.id else {
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.activeDisplayID = screen.id
            model.hasNotch = screen.hasNotch
            model.notchSize = size
        }
    }

    /// "The one with the pointer" and "All of them": the live notch goes to the pointer's screen, only while it's at
    /// rest (or armed for a drag), so it never jumps away from under the user. Driven by the mouse events Altillo
    /// already gets; nothing polls.
    private func followPointer(to point: CGPoint) {
        guard displayMode == .cursor || displayMode == .all, let window, canMoveLive,
              !NotchGeometry.containsPointer(point, in: window.geometry.screenFrame),
              let target = ScreenService.screen(at: point, in: screens), target.id != window.screenID
        else { return }
        placeLive(on: target)
        if displayMode == .cursor { refreshFullScreen() }
        updatePanelVisibility()
    }

    /// Alerts and the Ask shortcut aren't tied to the pointer: in "All of them" they show on the home screen (the
    /// notch, else the menu bar), in "The one with the pointer" wherever the pointer is.
    private func moveLiveForAttention() {
        guard canMoveLive, machine.state == .idle,
              let target = ScreenService.attentionScreen(for: displayMode, screens: screens, pointer: NSEvent.mouseLocation),
              target.id != window?.screenID
        else { return }
        placeLive(on: target)
        updatePanelVisibility()
    }

    // MARK: - Full screen

    /// Looks again now and once the full-screen animation has settled (it takes about half a second).
    private func fullScreenMayHaveChanged() {
        guard isStarted else { return }
        refreshFullScreen()
        guard model.settings.fullScreenBehaviour.quietensOverFullScreen else { return }
        schedule(.fullScreenSettle, after: .milliseconds(700)) { [weak self] in self?.refreshFullScreen() }
    }

    private func refreshFullScreen() {
        let behaviour = model.settings.fullScreenBehaviour
        // "Stay as usual" never needs to know, so it never asks the window server.
        let displays = behaviour.quietensOverFullScreen ? FullScreenDetector.fullScreenDisplays(among: screens) : []
        if displays != fullScreenDisplays {
            fullScreenDisplays = displays
            DiagnosticLog.shared.record("screens", "Full-screen app on \(displays.count) display(s): \(displays.sorted())")
            // A peek (an alert, a hover hint) over a screen that just went full screen leaves with it.
            if isQuietOverFullScreen, machine.state == .peek {
                cancel(.hoverIntent)
                cancel(.hoverSustained)
                isHovering = false
                send(.escape)
            }
        }
        updatePanelVisibility()
    }

    /// The live notch is over a full-screen app and the setting asks it to keep quiet: no ears, no hover, no alerts.
    private var isQuietOverFullScreen: Bool {
        guard model.scenario == nil, let window else { return false }
        return fullScreenDisplays.contains(window.screenID) && model.settings.fullScreenBehaviour.quietensOverFullScreen
    }

    /// Orders each panel in or out for the current state. Cheap: only acts when something changes.
    private func updatePanelVisibility() {
        guard let window else { return }
        let behaviour = model.settings.fullScreenBehaviour
        let liveHidden = model.scenario == nil && fullScreenDisplays.contains(window.screenID)
            && behaviour.hidesNotch(in: machine.state, dragIsClose: model.dragProximity > 0)
        if window.isShown == liveHidden, !fullScreenDisplays.isEmpty {
            DiagnosticLog.shared.record("screens", "\(liveHidden ? "Out of sight" : "Back") over a full-screen app, \(machine.state)")
        }
        window.setShown(!liveHidden)
        for (id, resting) in restingNotches {
            let hidden = id == window.screenID || (fullScreenDisplays.contains(id) && behaviour.quietensOverFullScreen)
            resting.setShown(!hidden)
        }
    }

    /// Back to rest: after sleep, a session switch, or when the screen under a notch in use goes away. Never leaves
    /// the notch open, peeking or taking clicks.
    private func resetToIdle() {
        guard isStarted, model.scenario == nil else { return }
        cancel(.hoverIntent)
        cancel(.hoverSustained)
        cancel(.closeGrace)
        cancel(.alert)
        isHovering = false
        indicatorTarget = nil
        model.dragProximity = 0
        guard machine.state != .idle else { return }
        machine = NotchStateMachine(opensOnHover: model.settings.opensOnHover)
        apply()
    }

    // MARK: - Events

    private func send(_ event: NotchEvent) {
        guard model.scenario == nil || event == .escape else { return }
        if event == .escape, model.scenario != nil {
            show(nil)
            return
        }
        if event == .dragBegan { droppedDuringCurrentDrag = false }
        if machine.handle(event) { apply() }
    }

    private func apply(preferredModule: NotchModule? = nil) {
        machine.opensOnHover = model.settings.opensOnHover
        // A module that was turned off in Settings must not stay open. A design scenario shows its own section even
        // when it's off (Home is opt-in).
        if !model.settings.modules.contains(model.module), model.scenario?.module != model.module { model.module = .shelf }
        let state = machine.state
        let previous = model.state
        if state != previous { DiagnosticLog.shared.record("notch", "\(previous) → \(state)") }
        let indicator = indicatorTarget
        if state != .idle, state != .peek { indicatorTarget = nil }
        withAnimation(state == .idle ? .closeNotch : .openNotch) {
            if state == .open, previous == .idle || previous == .peek, model.scenario == nil, !model.isEditing {
                let alertModule = previous == .peek ? model.alert?.module : nil
                let target = EarsArrangementLogic.openingModule(
                    current: model.module,
                    preferred: preferredModule ?? alertModule ?? indicator,
                    hasRecentShelfAddition: hasRecentShelfAddition,
                    hasShelfItems: !model.shelf.isEmpty,
                    enabled: Set(model.settings.modules),
                    ears: model.earsArrangement,
                    activities: model.contextualActivities
                )
                model.jump(to: target)
                if target == .shelf || model.shelf.isEmpty { hasRecentShelfAddition = false }
                if previous == .peek { model.alert = nil }
            }
            if state == .idle || state == .dragArmed || state == .dropTarget {
                model.alert = nil
                model.isEditing = false
            }
            model.state = state
        }
        if state == .idle {
            cancel(.alert)
            // Closed without the pointer leaving (Esc, the shortcut, a click outside): re-measure it against the
            // resting hover area, or a pointer that already left would never open the notch again on its way back.
            if previous != .idle, let window {
                // Only the resting area counts: the open shape it came from is already gone.
                isHovering = NotchGeometry.containsPointer(NSEvent.mouseLocation, in: window.geometry.hoverRect())
            }
        }
        if let panel = window?.panel {
            window?.updateMouseEventHandling(state: state, pointer: NSEvent.mouseLocation)
            panel.allowsKey = state == .open
            if state != .open { panel.relinquishKey() }
        }
        if state == .idle || state == .open { model.dropZone = nil }
        if state != .open { cancel(.closeGrace) }
        // Closed any way at all (the pointer leaving, Esc, a click outside): a later pick only copies.
        if state != .open {
            pasteTarget = nil
            model.clipboard.pastesNextCopy = false
        }
        updatePanelVisibility()
    }

    private func mouseMoved(to point: CGPoint) {
        trackMenuBarClock(at: point)
        // While an app's panel is open from the Drawer, the open notch stays put. Once it's closed (Esc, say), the
        // panel no longer holds it: hover brings it back as usual.
        guard !(model.drawer.isPerformingMenuBarInteraction && model.state == .open) else { return }
        guard model.scenario == nil else { return }
        followPointer(to: point)
        guard let window else { return }
        let visibleArea = window.visibleShapeScreenRect
        let area = model.state == .idle ? window.geometry.hoverRect().union(visibleArea) : visibleArea
        // Over a full-screen app the resting notch doesn't open on hover (a notch the user opened still stays).
        let inside = NotchGeometry.containsPointer(point, in: area) && !(isQuietOverFullScreen && model.state == .idle)
        guard inside != isHovering else { return }
        isHovering = inside

        if inside {
            cancel(.closeGrace)
            schedule(.hoverIntent, after: NotchLayout.Timing.hoverIntent) { [weak self] in
                // Where the pointer rests once the dwell is over, not where it came in.
                self?.aimAtIndicator(NSEvent.mouseLocation)
                self?.send(.hoverIntent)
                self?.schedule(.hoverSustained, after: NotchLayout.Timing.hoverSustained) { self?.send(.hoverSustained) }
            }
        } else {
            cancel(.hoverIntent)
            cancel(.hoverSustained)
            indicatorTarget = nil
            send(.pointerLeft)
            if model.state == .open {
                schedule(.closeGrace, after: NotchLayout.Timing.closeGrace) { [weak self] in
                    // Typing, or waiting for an answer: stay until Esc or a click outside.
                    guard let self, !self.model.holdsOpen else { return }
                    self.send(.closeGraceElapsed)
                }
            }
        }
    }

    private func mouseDown(at point: CGPoint, isLocal: Bool, isRight: Bool) {
        let modifiers = NSEvent.modifierFlags.intersection([.shift, .control, .option, .command])
        trackMenuBarClock(at: point, primaryClick: !isRight && modifiers.isEmpty && !MenuBarItemClicker.isClicking)
        if model.drawer.isPerformingMenuBarInteraction, model.state == .open {
            // An app's open panel takes clicks meant for the Drawer; Altillo's own clicks reach its buttons.
            if !isLocal, !isRight { model.drawer.handleClickWhileMenuOpen(at: point) }
            return
        }
        // Design scenarios stay frozen (e.g. while taking a ⇧⌘4 screenshot); leave them with Esc or the menu.
        guard let window, model.scenario == nil else { return }
        // A notch kept out of sight over a full-screen app has no shape to click.
        let onShape = window.isShown && NotchGeometry.containsPointer(point, in: window.visibleShapeScreenRect)
        // The Save panel (including Go to Folder) belongs to Note's presenter. Its clicks are outside the notch,
        // but closing that presenter would dismiss the export before macOS can return a result.
        if !onShape, model.state == .open, model.module == .note, model.note.isExporting { return }
        // Right-click on the closed notch (or a peek): edit it in place. On the open notch, right-clicks belong to
        // the views (a shelf thing's menu); the open notch has its own way into edit mode.
        if isRight {
            if onShape, model.state == .idle || model.state == .peek { beginEditing() }
            else if !onShape, model.state == .open { send(.escape) }
            return
        }
        if onShape, model.state == .idle || model.state == .peek {
            aimAtIndicator(point)
            send(.click)
            // An explicit click means the user wants to interact: take keyboard focus (hover-opening never does).
            window.panel.makeKey()
        } else if !onShape, model.state != .idle, model.state != .dragArmed, model.state != .dropTarget {
            send(.escape)
        }
    }

    private func trackMenuBarClock(at point: CGPoint, primaryClick: Bool = false) {
        guard model.drawer.support.hiding else { return }
        menuBarClock.update(pointer: point, screens: screens, isConcealing: model.drawer.isConcealing,
                            primaryClick: primaryClick) { model.drawer.notificationClockFrame }
    }

    private func dragMoved(to point: CGPoint) {
        // A drag waiting to come close follows the pointer to its screen, so it's that screen's notch that opens.
        if model.state == .dragArmed { followPointer(to: point) }
        guard let window else { return }
        // Near the notch, or anywhere over the open notch (plus a margin): the open shelf reaches far below the
        // notch itself, so measuring only from the notch would close it under the pointer.
        let distance = window.geometry.distance(to: point)
        model.dragProximity = 1 - min(max(distance / 300, 0), 1)
        let nearNotch = distance < NotchLayout.dropActivationDistance
        let overOpenNotch = model.state == .dropTarget
            && window.visibleShapeScreenRect.insetBy(dx: -NotchLayout.dropKeepOpenMargin, dy: -NotchLayout.dropKeepOpenMargin)
                .contains(point)
        // "Hide" over a full-screen app: not even a drag brings the notch.
        let takesDrops = !isQuietOverFullScreen || model.settings.fullScreenBehaviour.takesDropsOverFullScreen
        send(.dragMoved(near: takesDrops && (nearNotch || overOpenNotch)))
        // This must run on every move, including moves that keep the state unchanged. The keep-open margin
        // can leave the notch expanded while the pointer is already over a Finder destination behind it.
        window.updateMouseEventHandling(state: model.state, pointer: point)
        // "Only when you drag something": the notch shows up as the drag comes close.
        updatePanelVisibility()
    }

    /// Zone under a point of the drop target view. Zone frames come from SwiftUI in the hosting view's
    /// top-left coordinates; anywhere else on the open notch counts as the shelf, outside it nothing accepts.
    private func dropZone(at point: NSPoint, in view: NSView) -> DropZone? {
        guard model.state == .dropTarget else { return nil }
        let topLeft = CGPoint(x: point.x, y: view.bounds.height - point.y)
        if model.dropZoneFrames[.airDrop]?.contains(topLeft) == true { return .airDrop }
        if model.offersAskDrop, model.dropZoneFrames[.ask]?.contains(topLeft) == true { return .ask }
        if model.dropZoneFrames[.shelf]?.contains(topLeft) == true { return .shelf }
        return nil
    }

    /// Dropped on "Ask about it": Ask reads it for the next question, and the field takes the keyboard.
    private func askAbout(_ items: [ShelfItem]) {
        model.isReceivingDrop = false
        guard !items.isEmpty else { return }
        if model.module != .assistant, model.settings.modules.contains(.assistant) { model.jump(to: .assistant) }
        model.assistant.attach(items)
        model.assistant.requestFocus()
    }

    private func sendViaAirDrop(_ items: [ShelfItem], cleanupOwnedCopies: Bool = true) {
        model.isReceivingDrop = false
        send(.escape)
        guard sharingController.sendViaAirDrop(items, cleanupOwnedCopies: cleanupOwnedCopies) else {
            DiagnosticLog.shared.record(DiagnosticLog.Category.drop, "AirDrop unavailable for \(items.count) item(s)")
            NSSound.beep()
            return
        }
        DiagnosticLog.shared.record(DiagnosticLog.Category.drop, "AirDrop: sending \(items.count) item(s)")
        NSApp.activate()
    }

    private func showSharePicker(for items: [ShelfItem]) {
        guard let anchor = window?.panel.contentView,
              sharingController.showSharePicker(for: items, relativeTo: anchor)
        else {
            NSSound.beep()
            return
        }
        NSApp.activate()
    }

    /// Altillo accepted a drop: end the drag right away instead of waiting for a mouse-up the global monitor
    /// may never see, and track the hover so the notch closes normally once the pointer leaves.
    private func dropAccepted() {
        droppedDuringCurrentDrag = true
        model.isReceivingDrop = true
        model.shelfProblem = nil
        dragDetector.finishCurrentDrag()
        send(.dragEnded(dropped: true))
        if let window {
            isHovering = NotchGeometry.containsPointer(NSEvent.mouseLocation, in: window.visibleShapeScreenRect)
        }
    }

    private func dragEnded() {
        // File promises are delivered after mouse-up; give the drop target a beat to report the drop.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            send(.dragEnded(dropped: droppedDuringCurrentDrag))
            droppedDuringCurrentDrag = false
        }
    }

    // MARK: - Keyboard

    /// ⌫ (and ⌘⌫, fn⌫) remove the selection. Handled in AppKit: SwiftUI's `onKeyPress` never sees the Mac's
    /// backspace key in a hosting view (it arrives as the `deleteBackward:` text command).
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let windowNumber = event.windowNumber
            let modifiers = event.modifierFlags
            let handled = MainActor.assumeIsolated {
                self?.handleKey(keyCode, modifiers: modifiers, inWindow: windowNumber) ?? false
            }
            return handled ? nil : event
        }
    }

    private func handleKey(_ keyCode: UInt16, modifiers: NSEvent.ModifierFlags, inWindow windowNumber: Int) -> Bool {
        guard windowNumber == window?.panel.windowNumber, model.state == .open else { return false }
        // Edit mode handles its own keys (⌘Z undoes edits, arrows and Space move sections); Esc still closes.
        if model.isEditing { return false }
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        // ⌘1…⌘9 jump to a section, ⌃Tab / ⌃⇧Tab walk through them (like tabs everywhere else on the Mac).
        if flags == .command, let index = Self.digitKeyCodes.firstIndex(of: keyCode) {
            let modules = model.settings.modules
            guard modules.indices.contains(index) else { return true }
            selectModule(modules[index])
            return true
        }
        if keyCode == 48, flags.contains(.control) { // Tab
            stepModule(flags.contains(.shift) ? -1 : 1, wraps: true)
            return true
        }
        // A text field is editing: ⌫, ⌘Z and Esc belong to it (Esc still closes the notch).
        if window?.panel.firstResponder is NSTextView {
            if keyCode == 53 { send(.escape); return true }
            return false
        }
        if model.module == .clipboard, keyCode == 6, flags == .command, model.clipboard.undoable != nil {
            model.clipboard.undo()
            return true
        }
        guard model.module == .shelf else { return false }
        if keyCode == 6, modifiers.contains(.command) { // Z
            modifiers.contains(.shift) ? redoShelfChange() : undoShelfChange()
            return true
        }
        let deleteKeys: Set<UInt16> = [51, 117] // backspace, forward delete
        guard deleteKeys.contains(keyCode), !model.selection.isEmpty else {
            return false
        }
        remove(model.selection)
        return true
    }

    /// Key codes of 1…9 on the top row.
    private static let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    // MARK: - Sections

    private func selectModule(_ module: NotchModule) {
        guard module != model.module else { return }
        withAnimation(Desvan.Motion.pick(Desvan.Motion.section,
                                         reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
            model.select(module)
        }
    }

    /// Moves one section left or right. At either end it stays put (with a tap: there's nothing further) unless
    /// `wraps`, which the keyboard uses.
    @discardableResult
    private func stepModule(_ offset: Int, wraps: Bool = false) -> Bool {
        if let target = model.neighbour(offset) {
            selectModule(target)
            return true
        }
        guard wraps, let target = offset > 0 ? model.settings.modules.first : model.settings.modules.last else {
            return false
        }
        selectModule(target)
        return true
    }

    /// Two-finger horizontal swipes on the open notch change section, one per gesture. Vertical scrolls, and
    /// horizontal ones that start over content scrolling sideways itself (`horizontalScrollRegions`: the usage cards,
    /// the shelf's row, the drawer's icons), pass through untouched.
    private func installScrollMonitor() {
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleScroll(event) ?? false }
            return handled ? nil : event
        }
    }

    private func handleScroll(_ event: NSEvent) -> Bool {
        guard let window, event.windowNumber == window.panel.windowNumber, model.state == .open,
              model.scenario == nil else { return false }
        // Only real trackpad gestures (with phases); a mouse wheel scrolls content as usual. Not while editing.
        guard event.hasPreciseScrollingDeltas, !model.isEditing else { return false }
        if event.phase == .began {
            // Over content that scrolls sideways the whole gesture belongs to it, even at its edge: it never
            // changes section. Regions are in the hosting view's top-left coordinates, like the drop zones.
            let local = window.panel.contentView?.convert(event.locationInWindow, from: nil) ?? .zero
            let topLeft = CGPoint(x: local.x, y: (window.panel.contentView?.bounds.height ?? 0) - local.y)
            swipe.begin(ignored: SwipeTracker.contentScrolls(at: topLeft, in: model.horizontalScrollRegions.values))
        }
        // With natural scrolling the delta follows the fingers; otherwise it's inverted.
        let fingersDX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        switch swipe.track(dx: fingersDX, dy: event.scrollingDeltaY, phase: event.phase, momentum: event.momentumPhase) {
        case .pass:
            return false
        case .swallow:
            return true
        case let .step(direction):
            // Fingers moving left bring the next section in from the right, like pages.
            if stepModule(direction) {
                Haptics.perform(.snap)
            } else {
                model.bumpEdge(direction)
            }
            return true
        }
    }

    // MARK: - Contextual ear

    /// Remembers which section the contextual ear under `point` stands for, if the pointer is on it.
    private func aimAtIndicator(_ point: CGPoint) {
        indicatorTarget = indicatorModule(at: point)
    }

    /// The section behind either indicator at `point` (screen coordinates), including a fixed Calendar/Shelf/etc.
    /// indicator and an explicitly selected contextual indicator.
    private func indicatorModule(at point: CGPoint) -> NotchModule? {
        guard model.scenario == nil, model.alert == nil,
              model.state == .idle || model.state == .peek,
              let window, window.isShown
        else { return nil }
        let chrome = NotchChrome(model: model)
        guard chrome.face == .ears || chrome.face == .peek(.hint) else { return nil }
        // The island's hint is one centred row; elsewhere the indicators flank the camera's clear band.
        let clearWidth = chrome.face == .ears || chrome.hasNotch ? chrome.clearWidth : 0
        let shape = window.visibleShapeScreenRect
        guard shape.contains(point) else { return nil }
        // Lopsided ears move the shape's centre off the notch's; the camera's band stays over the notch.
        let notchMidX = shape.midX - (chrome.face == .ears ? chrome.centerOffset : 0)
        let side: EarSide
        if point.x < notchMidX - clearWidth / 2 { side = .left }
        else if point.x > notchMidX + clearWidth / 2 { side = .right }
        else { return nil }
        let module: NotchModule?
        if chrome.face == .ears {
            // Whatever that ear is showing right now, including an activity filling an otherwise empty ear.
            module = model.earsArrangement.item(on: side)?.module
        } else {
            let content = side == .left ? model.settings.leftEar : model.settings.rightEar
            module = content == .automatic ? model.contextualActivity.module : content.module
        }
        guard let module, model.settings.modules.contains(module) else { return nil }
        return module
    }

    /// VoiceOver's action on the contextual ear: open straight on its section, like a click on it.
    private func openFromIndicator(_ module: NotchModule) {
        guard model.scenario == nil, model.settings.modules.contains(module),
              model.state == .idle || model.state == .peek else { return }
        indicatorTarget = module
        send(.click)
        window?.panel.makeKey()
    }

    // MARK: - Alerts

    /// Shows an alert as a peek if the notch is idle (or already showing another alert, which it replaces).
    /// Never interrupts an open notch, a drag or a frozen design scenario.
    func post(_ alert: NotchAlert) {
        guard isStarted, model.scenario == nil else { return }
        guard !model.settings.isMuted || alert.source.ringsWhileMuted else { return }
        guard machine.state == .idle || (machine.state == .peek && model.alert != nil) else { return }
        moveLiveForAttention()
        // Over a full-screen app the notch keeps quiet unless the user asked for it as usual.
        guard !isQuietOverFullScreen else { return }
        mailAlertMessageID = nil
        withAnimation(.openNotch) { model.alert = alert }
        announce(alert)
        if machine.state == .idle { send(.alert) }
        schedule(.alert, after: alert.duration) { [weak self] in self?.expireAlert() }
    }

    /// VoiceOver users hear what the peek shows (it never takes focus).
    private func announce(_ alert: NotchAlert) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        let text = [alert.title, alert.detail, alert.trailing].compactMap { $0 }.joined(separator: ", ")
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    private func expireAlert() {
        guard model.alert != nil else { return }
        send(.alertExpired)
        // Still under the pointer: it stays until the pointer leaves (and then closes like any peek).
    }

    /// Follows the bell, the menu bar menu and the mute running out.
    private func observeMute() {
        withObservationTracking {
            _ = model.settings.mutedUntil
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observeMute()
            }
        }
        applyMute()
    }

    private func applyMute() {
        muteExpiry?.cancel()
        muteExpiry = nil
        model.settings.unmuteIfElapsed()
        guard let end = model.settings.mutedUntil else { return }
        model.agentHub.holdingMayHaveChanged()
        // Muted from the menu bar with a peek on screen: it leaves now.
        if let alert = model.alert, !alert.source.ringsWhileMuted { expireAlert() }
        guard end != .distantFuture else { return }
        muteExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(end.timeIntervalSinceNow, 0) + 0.1))
            guard !Task.isCancelled else { return }
            self?.model.settings.unmuteIfElapsed()
        }
    }

    private func revokeMailAlert(_ messageID: String?) {
        guard MailAlertRetention.revoke(alert: &model.alert, trackedMessageID: &mailAlertMessageID,
                                        revokedMessageID: messageID) else { return }
        cancel(.alert)
        // Ordinary alert expiry preserves a hovered peek. Privacy revocation must close it immediately.
        if machine.state == .peek {
            cancel(.hoverIntent)
            cancel(.hoverSustained)
            indicatorTarget = nil
            machine = NotchStateMachine(opensOnHover: model.settings.opensOnHover)
            apply()
        }
    }

    // MARK: - Edit mode

    /// Right-click on the notch (or the menu's "Customize the Notch…"): open it in edit mode, ready to rearrange.
    func beginEditing() {
        guard model.scenario == nil, model.state != .dragArmed, model.state != .dropTarget else { return }
        indicatorTarget = nil
        model.alert = nil
        cancel(.alert)
        cancel(.closeGrace)
        if model.state != .open {
            machine = NotchStateMachine(state: .open, opensOnHover: model.settings.opensOnHover)
        }
        withAnimation(.openNotch) { model.isEditing = true }
        apply()
        window?.panel.makeKey()
    }

    func endEditing() {
        guard model.isEditing else { return }
        withAnimation(.openNotch) { model.isEditing = false }
    }

    // MARK: - Assistant

    /// The global shortcut: opens the notch on the assistant, ready to type. Pressed again while it's showing,
    /// it closes the notch.
    func summonAssistant() {
        guard model.scenario == nil, model.settings.modules.contains(.assistant) else {
            NSSound.beep()
            return
        }
        if model.state == .open, model.module == .assistant {
            send(.escape)
            return
        }
        guard model.state == .idle || model.state == .peek || model.state == .open else { return }
        moveLiveForAttention()
        indicatorTarget = nil
        model.alert = nil
        cancel(.alert)
        model.jump(to: .assistant)
        machine = NotchStateMachine(state: .open, opensOnHover: model.settings.opensOnHover)
        apply(preferredModule: .assistant)
        window?.panel.makeKey()
        model.assistant.requestFocus()
    }

    /// The clipboard's global shortcut: opens the notch on the clipboard with the cursor in its search, or closes it
    /// when it's already there. With "paste into the app in front" on, the slip picked next is pasted there too.
    func summonClipboard() {
        guard model.scenario == nil, model.settings.modules.contains(.clipboard) else {
            NSSound.beep()
            return
        }
        if model.state == .open, model.module == .clipboard {
            model.clipboard.pastesNextCopy = false
            send(.escape)
            return
        }
        guard model.state == .idle || model.state == .peek || model.state == .open else { return }
        let front = NSWorkspace.shared.frontmostApplication
        pasteTarget = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
        moveLiveForAttention()
        indicatorTarget = nil
        model.alert = nil
        cancel(.alert)
        model.jump(to: .clipboard)
        machine = NotchStateMachine(state: .open, opensOnHover: model.settings.opensOnHover)
        apply(preferredModule: .clipboard)
        window?.panel.makeKey()
        model.clipboard.pastesNextCopy = model.settings.clipboardPastesDirectly && pasteTarget != nil
        model.clipboard.requestSearchFocus()
    }

    // MARK: - Agent global shortcuts (R33) & auto screenshots (R63)

    private func observeAgentHotKeys() {
        withObservationTracking {
            _ = model.agentSessions
            _ = model.state
            _ = model.module
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observeAgentHotKeys()
            }
        }
        syncAgentHotKeys()
    }

    private func activeAnswerableAgentRequest() -> (session: AgentSession, request: AgentPermissionRequest)? {
        guard model.scenario == nil, model.settings.modules.contains(.agents) else { return nil }
        let now = Date()
        for session in AgentsLogic.ordered(model.agentSessions) {
            guard session.source != .sessionFile,
                  session.phase == .waitingPermission,
                  let request = session.pendingRequest,
                  !AgentsLogic.isExpired(request, now: now) else { continue }
            return (session, request)
        }
        return nil
    }

    private func syncAgentHotKeys() {
        guard let active = activeAnswerableAgentRequest() else {
            hotkeyFocusedRequestID = nil
            hotKey.unregister(.agentAllow)
            hotKey.unregister(.agentDeny)
            return
        }
        if model.state != .open || model.module != .agents || hotkeyFocusedRequestID != active.request.id {
            if model.state != .open || model.module != .agents {
                hotkeyFocusedRequestID = nil
            }
        }
        _ = hotKey.register(.agentAllow, combo: GlobalHotKey.agentAllowCombo) { [weak self] in
            self?.handleAgentHotKey(allow: true)
        }
        _ = hotKey.register(.agentDeny, combo: GlobalHotKey.agentDenyCombo) { [weak self] in
            self?.handleAgentHotKey(allow: false)
        }
    }

    /// Two-step safe shortcut: first press opens the notch on Agents so the user sees the project and exact command;
    /// second press bound to that exact request ID decides (dangerous requests still require holding Allow in UI).
    private func handleAgentHotKey(allow: Bool) {
        guard let active = activeAnswerableAgentRequest() else {
            hotkeyFocusedRequestID = nil
            return
        }
        let isFocused = model.state == .open && model.module == .agents && hotkeyFocusedRequestID == active.request.id
        if !isFocused {
            moveLiveForAttention()
            indicatorTarget = nil
            model.alert = nil
            cancel(.alert)
            model.jump(to: .agents)
            machine = NotchStateMachine(state: .open, opensOnHover: model.settings.opensOnHover)
            apply(preferredModule: .agents)
            window?.panel.makeKey()
            hotkeyFocusedRequestID = active.request.id
            return
        }
        if allow {
            if active.request.isDangerous || !(active.request.prompt?.options.isEmpty ?? true) {
                NSSound.beep()
                return
            }
            model.agentHub.decide(active.request.id, .allow)
        } else {
            model.agentHub.decide(active.request.id, .deny)
        }
        hotkeyFocusedRequestID = nil
        if model.settings.hapticsEnabled {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
    }

    private func ingestScreenshot(_ url: URL) {
        guard model.scenario == nil, model.settings.autoAddScreenshotsToShelf else { return }
        guard let (item, _) = try? FileIngest.standard.ingest(fileAt: url) else { return }
        // Avoid duplicating a reference already on the shelf.
        if model.shelf.contains(where: { $0.fileURL?.standardizedFileURL == item.fileURL?.standardizedFileURL }) {
            return
        }
        add([item])
    }

    /// Closes the notch, brings back the app that was in front and presses ⌘V there. Only with Accessibility
    /// (macOS asks for it to send keys to another app); without it the slip is copied and that's all.
    private func pasteIntoFrontApp() {
        let target = pasteTarget
        pasteTarget = nil
        send(.escape)
        guard let target, ClipboardPaste.canPaste else {
            DiagnosticLog.shared.record("clipboard", "paste skipped: \(target == nil ? "no app in front" : "no Accessibility")")
            return
        }
        // The notch never takes the app in front's place, so it's still there; if the user switched apps meanwhile,
        // the keystroke would land somewhere else: only copy then.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            DiagnosticLog.shared.record("clipboard", "paste skipped: another app is in front now")
            return
        }
        Task { @MainActor in
            // Let the panel give the keyboard back before the keystroke lands.
            try? await Task.sleep(for: .milliseconds(60))
            ClipboardPaste.pressCommandV()
        }
    }

    // MARK: - Settings

    /// SwiftUI reports the expanded silhouette after the state changes. Recheck routing even if the user
    /// holds the pointer still while the target grows underneath it.
    private func observeDropTargetGeometry() {
        withObservationTracking {
            _ = (model.visibleShapeSize, model.visibleShapeOffset)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observeDropTargetGeometry()
            }
        }
        if model.state == .dropTarget {
            window?.updateMouseEventHandling(state: model.state, pointer: NSEvent.mouseLocation)
        }
    }

    /// Typing in either Mail field should only reapply the filters, without updating every module and shortcut.
    private func observeMailFilters() {
        let filters = withObservationTracking {
            (model.settings.mailAllowedSenders, model.settings.mailAllowedAccounts)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observeMailFilters()
            }
        }
        model.mail.configure(senders: filters.0, accounts: filters.1)
    }

    /// Observation callbacks fire once, so re-arm after every change.
    private func observeSettings() {
        // Only these reads are tracked; applying happens outside, so whatever `applySettings` touches (the log,
        // the shortcut's problem) never becomes a dependency.
        withObservationTracking {
            let settings = model.settings
            _ = (settings.assistantHotKey, settings.modules, settings.alertsForCalendar, settings.alertsForNowPlaying)
            _ = settings.clipboardHotKey
            _ = (settings.leftEar, settings.rightEar, settings.calendarHiddenIDs)
            _ = (settings.displayMode, settings.fullScreenBehaviour)
            _ = settings.usageDisabledProviders
            _ = settings.alertsForHome
            _ = model.calendar.access
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observeSettings()
            }
        }
        applySettings()
    }

    private func applySettings() {
        let settings = model.settings
        model.agentHub.holdingMayHaveChanged()
        let accepted = hotKey.register(settings.assistantHotKey, enabled: settings.modules.contains(.assistant)) {
            [weak self] in self?.summonAssistant()
        }
        settings.assistantHotKeyProblem = accepted
            ? nil
            : String(localized: "Another app already uses this shortcut. Pick a different one.")
        let clipboardCombo = settings.modules.contains(.clipboard) ? settings.clipboardHotKey.combo : nil
        let clipboardAccepted = hotKey.register(.clipboard, combo: clipboardCombo) { [weak self] in
            self?.summonClipboard()
        }
        settings.clipboardHotKeyProblem = clipboardAccepted
            ? nil
            : String(localized: "Another app already uses this shortcut. Pick a different one.")
        screenshotWatcher.update(enabled: settings.autoAddScreenshotsToShelf) { [weak self] url in
            self?.ingestScreenshot(url)
        }
        syncAgentHotKeys()
        calendarAlerts.update(
            alerts: settings.alertsForCalendar && settings.modules.contains(.calendar),
            nextEvent: EarsLogic.watchesCalendar(left: settings.leftEar, right: settings.rightEar, modules: settings.modules),
            hiding: settings.calendarHiddenIDs
        )
        nowPlayingAlerts.update(enabled: settings.alertsForNowPlaying && settings.modules.contains(.nowPlaying))
        model.nowPlaying.watchInBackground(
            EarsLogic.watchesPlayback(left: settings.leftEar, right: settings.rightEar, modules: settings.modules)
        )
        // Usage refreshes while its section is on, or while something publishes the numbers (the iPhone).
        model.usage.setSectionEnabled(settings.modules.contains(.usage))
        model.usage.providersMayHaveChanged()
        // Putting the section away is an explicit stop and must immediately release the power assertion.
        model.keepAwake.setModuleEnabled(settings.modules.contains(.keepAwake))
        model.mail.update(enabled: settings.modules.contains(.mail))
        if !settings.modules.contains(.mail), model.alert?.source == .mail { expireAlert() }
        // Home stays connected while its section is on, closed notch included: the ear and the doorbell need it.
        model.home.setModuleEnabled(settings.modules.contains(.home))
        // Which ears say "What matters now" decides whether the house's ear timer is worth running.
        model.home.scheduleEar()
        homeAlerts.update(enabled: settings.alertsForHome && settings.modules.contains(.home))
        if appliedScreenSettings?.mode != settings.displayMode
            || appliedScreenSettings?.fullScreen != settings.fullScreenBehaviour {
            appliedScreenSettings = (settings.displayMode, settings.fullScreenBehaviour)
            arrangeScreens()
        }
    }

    // MARK: - Shelf

    /// Things put on the shelf from inside Altillo: same landing as a drop, and the notch shows them.
    private func add(_ items: [ShelfItem]) {
        guard !items.isEmpty else { return }
        if model.scenario != nil, stashedShelf != nil {
            stashedShelf?.items.append(contentsOf: items)
            hasRecentShelfAddition = true
            persistShelf()
            return
        }
        withAnimation(.openNotch) {
            model.shelf.append(contentsOf: items)
        }
        hasRecentShelfAddition = true
        persistShelf()
        scheduleShelfExpiry()
        Haptics.perform(.land)
    }

    private func receive(_ items: [ShelfItem]) {
        droppedDuringCurrentDrag = true
        if model.scenario != nil, stashedShelf != nil {
            // A slow file promise can finish while a frozen design scenario is on screen. Its loading/error state
            // and result belong to the real shelf, never to the demo that temporarily occupies `model.shelf`.
            stashedShelf?.isReceivingDrop = false
            guard !items.isEmpty else {
                stashedShelf?.problem = String(localized: "I couldn't put away what you dropped. You can try again.")
                return
            }
            stashedShelf?.problem = nil
            stashedShelf?.items.append(contentsOf: items)
            hasRecentShelfAddition = true
            persistShelf()
            return
        }
        model.isReceivingDrop = false
        guard !items.isEmpty else {
            model.shelfProblem = String(localized: "I couldn't put away what you dropped. You can try again.")
            return
        }
        model.shelfProblem = nil
        withAnimation(.openNotch) {
            model.shelf.append(contentsOf: items)
            model.jump(to: .shelf)
        }
        hasRecentShelfAddition = true
        persistShelf()
        scheduleShelfExpiry()
        if model.state != .open, model.state != .dropTarget {
            // Drops that finish after the drag ended (slow promises) still show the result.
            machine = NotchStateMachine(state: .open)
            apply()
        }
    }

    func remove(_ ids: Set<ShelfItem.ID>, undoable: Bool = true) {
        guard model.scenario == nil else { return }
        let removed = model.shelf.enumerated().compactMap { index, item in
            ids.contains(item.id) ? RemovedShelfItem(item: item, index: index) : nil
        }
        guard !removed.isEmpty else { return }
        withAnimation(.closeNotch) {
            model.shelf.removeAll { ids.contains($0.id) }
            model.selection.subtract(ids)
        }
        var retired: [ShelfStore.RetiredFile] = []
        if persistShelf() {
            retired = shelfStore.removeOwnedFiles(for: removed.map(\.item), preserving: model.shelf)
        }
        if undoable {
            shelfUndoManager.registerUndo(withTarget: self) { coordinator in
                coordinator.restoreRemoval(removed, retired: retired)
            }
            shelfUndoManager.setActionName(String(localized: "Take Down"))
        }
        updateUndoState()
        scheduleShelfExpiry()
    }

    private struct RemovedShelfItem {
        var item: ShelfItem
        let index: Int
    }

    private func restoreRemoval(_ removed: [RemovedShelfItem], retired: [ShelfStore.RetiredFile]) {
        let restoredURLs = shelfStore.restoreOwnedFiles(retired)
        let retiredIDs = Set(retired.map(\.itemID))
        var restoredItems: [RemovedShelfItem] = []
        for var entry in removed {
            if retiredIDs.contains(entry.item.id) {
                guard let url = restoredURLs[entry.item.id] else { continue }
                entry.item.kind = .file(url, isOwnedCopy: true)
            }
            restoredItems.append(entry)
        }
        guard !restoredItems.isEmpty else {
            updateUndoState()
            return
        }
        for entry in restoredItems.sorted(by: { $0.index < $1.index }) {
            model.shelf.insert(entry.item, at: min(entry.index, model.shelf.count))
        }
        model.selection = Set(restoredItems.map(\.item.id))
        persistShelf()
        let ids = Set(restoredItems.map(\.item.id))
        shelfUndoManager.registerUndo(withTarget: self) { coordinator in
            coordinator.remove(ids, undoable: true)
        }
        shelfUndoManager.setActionName(String(localized: "Take Down"))
        updateUndoState()
        scheduleShelfExpiry()
    }

    func undoShelfChange() {
        guard shelfUndoManager.canUndo else { return }
        shelfUndoManager.undo()
        updateUndoState()
    }

    func redoShelfChange() {
        guard shelfUndoManager.canRedo else { return }
        shelfUndoManager.redo()
        updateUndoState()
    }

    private func updateUndoState() {
        model.canUndoShelfChange = shelfUndoManager.canUndo
        model.canRedoShelfChange = shelfUndoManager.canRedo
        model.undoShelfTitle = shelfUndoManager.undoMenuItemTitle
        model.redoShelfTitle = shelfUndoManager.redoMenuItemTitle
    }

    @discardableResult
    private func persistShelf() -> Bool {
        // A design scenario temporarily replaces the presentation with demo files. The stashed shelf remains the
        // source of truth, including slow file promises that finish while the scenario is visible.
        let items = stashedShelf?.items ?? model.shelf
        do {
            try shelfStore.save(items)
            model.shelfProblem = nil
            return true
        } catch {
            model.shelfProblem = String(localized: "I couldn't save the shelf's changes. Your earlier data is still safe.")
            DiagnosticLog.shared.record(DiagnosticLog.Category.shelf, "FAILED saving the shelf: \(error.localizedDescription)")
            return false
        }
    }

    private func expireShelf() {
        guard model.scenario == nil else { return }
        let expired = shelfStore.expiredItems(in: model.shelf, expiry: model.settings.shelfExpiry)
        if !expired.isEmpty {
            DiagnosticLog.shared.record(DiagnosticLog.Category.shelf, "\(expired.count) item(s) expired")
            remove(Set(expired.map(\.id)), undoable: false)
        } else {
            scheduleShelfExpiry()
        }
    }

    private func scheduleShelfExpiry() {
        cancel(.shelfExpiry)
        guard model.scenario == nil, let duration = model.settings.shelfExpiry.duration,
              let next = model.shelf.map({ $0.addedAt.addingTimeInterval(duration) }).min()
        else { return }
        let interval = next.timeIntervalSinceNow
        guard interval.isFinite else { return }
        if interval <= 0 {
            expireShelf()
            return
        }
        let milliseconds = max(1, Int64(min(interval * 1_000, Double(Int64.max))))
        schedule(.shelfExpiry, after: .milliseconds(milliseconds)) { [weak self] in self?.expireShelf() }
    }

    /// Observation callbacks fire once, so arm the next one after every settings change.
    private func observeShelfExpiry() {
        withObservationTracking {
            _ = model.settings.shelfExpiry
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.expireShelf()
                self.observeShelfExpiry()
            }
        }
    }

    // MARK: - Timers

    private func schedule(_ kind: TimerKind, after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        pendingTimers[kind]?.cancel()
        pendingTimers[kind] = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    private func cancel(_ kind: TimerKind) {
        pendingTimers.removeValue(forKey: kind)?.cancel()
    }

    private func cancelAllTimers() {
        pendingTimers.values.forEach { $0.cancel() }
        pendingTimers.removeAll()
    }
}

extension Animation {
    @MainActor static var openNotch: Animation {
        Tokens.Motion.open(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @MainActor static var closeNotch: Animation {
        Tokens.Motion.close(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
}

/// Presentation revocation is independent of envelope storage and must never dismiss another alert source.
enum MailAlertRetention {
    static func revoke(alert: inout NotchAlert?, trackedMessageID: inout String?, revokedMessageID: String?) -> Bool {
        guard alert?.source == .mail,
              revokedMessageID == nil || trackedMessageID == revokedMessageID else {
            if revokedMessageID == nil || trackedMessageID == revokedMessageID { trackedMessageID = nil }
            return false
        }
        alert = nil
        trackedMessageID = nil
        return true
    }
}
