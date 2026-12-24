import SwiftUI

@main
struct AltilloApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            AppMenu(coordinator: appDelegate.coordinator)
        } label: {
            MenuBarLabel(settings: appDelegate.coordinator.model.settings)
        }
        #if DEBUG
        Window("Spike log", id: SpikeLogView.windowID) {
            SpikeLogView(log: .shared)
        }
        .defaultSize(width: 720, height: 480)
        #endif
    }
}

/// The status item: dimmed while alerts are muted, the way paused menu bar apps look.
private struct MenuBarLabel: View {
    let settings: AltilloSettings

    var body: some View {
        Image(nsImage: Self.icon(dimmed: settings.isMuted))
            .accessibilityLabel(Text(verbatim: ["Altillo", settings.muteStatus].compactMap { $0 }.joined(separator: ", ")))
    }

    /// Status items use an image's point size, even when its source is vector art.
    private static func icon(dimmed: Bool) -> NSImage {
        let source = (NSImage(named: "MenuBarIcon")?.copy() as? NSImage) ?? NSImage()
        source.size = NSSize(width: 18, height: 18)
        source.isTemplate = true
        guard dimmed else { return source }
        // The status bar ignores SwiftUI's opacity; a template's own alpha is kept.
        let image = NSImage(size: source.size, flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.4)
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Menu bar menu. During phase 0 it also drives the design-review scenarios.
struct AppMenu: View {
    let coordinator: NotchCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Altillo") { coordinator.model.actions.send(.click) }
            .keyboardShortcut("a", modifiers: [.command, .option])
        MuteMenuItems(settings: coordinator.model.settings)
        Divider()
        Button("Customize the Notch…") { coordinator.beginEditing() }
        Button("Settings…") { SettingsWindowController.shared.show() }
            .keyboardShortcut(",", modifiers: .command)
        Button("Drawer Settings…") { SettingsWindowController.shared.show(tab: .drawer) }
        Button("Welcome to Altillo…") { OnboardingWindowController.shared.show() }
        Button("Check for Updates…") { Updater.shared.checkForUpdates() }
            .disabled(!Updater.shared.canCheckForUpdates)
            .help(
                Updater.shared.isConfigured
                    ? "Check for a newer version of Altillo."
                    : "This build has no update feed configured."
            )
        let drawer = coordinator.model.drawer
        if drawer.enabled, drawer.support.hiding, drawer.hidesDrawerIcons {
            Button(drawer.isPeeking ? "Hide Drawer icons again" : "Show hidden menu bar icons") {
                drawer.setPeeking(!drawer.isPeeking)
            }
        }
        Divider()
        Button(coordinator.model.undoShelfTitle) { coordinator.model.actions.undo() }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!coordinator.model.canUndoShelfChange)
        Button(coordinator.model.redoShelfTitle) { coordinator.model.actions.redo() }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!coordinator.model.canRedoShelfChange)
        Divider()
        #if DEBUG
        Menu("Design review") {
            ForEach(DesignScenario.allCases) { scenario in
                Button(scenario.title) { coordinator.show(scenario) }
            }
            Divider()
            Button("Back to normal") { coordinator.show(nil) }
        }
        Button("Drag spike log…") {
            NSApp.activate()
            openWindow(id: SpikeLogView.windowID)
        }
        #endif
        Divider()
        Button("Empty the shelf") { coordinator.model.actions.clearShelf() }
            .disabled(coordinator.model.shelf.isEmpty)
        Divider()
        Button("Quit Altillo") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
