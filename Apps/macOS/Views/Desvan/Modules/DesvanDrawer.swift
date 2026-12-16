import AppKit
import SwiftUI

/// A permanent shelf above navigation, shared by every open section.
@MainActor
struct DesvanDrawerView: View {
    let model: NotchModel
    private var store: MenuBarDrawerStore { model.drawer }
    private var isDemo: Bool { model.scenario == .openDrawer }
    private var entries: [MenuBarEntry] { isDemo ? Self.demoEntries : store.drawerEntries }

    @State private var itemWidths: [String: CGFloat] = [:]
    @State private var drag: DragState?
    @GestureState private var isDragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated private static let stripSpace = "drawer.strip"
    private static let itemSpacing: CGFloat = 4

    private struct DragState {
        let entryID: String
        let grabOffset: CGFloat
        var pointerX: CGFloat
    }

    /// Only items with something real to draw: a system symbol or the owner's icon.
    private var items: [StripItem] {
        entries.compactMap { entry in icon(for: entry).map { StripItem(entry: entry, icon: $0) } }
    }

    private struct StripItem: Identifiable {
        let entry: MenuBarEntry
        let icon: NSImage
        var id: String { entry.id }
    }

    private var canReorder: Bool {
        !isDemo && !store.isPerformingMenuBarInteraction
    }

    var body: some View {
        let items = items
        let orderedIDs = items.map(\.id)
        let slots = DrawerOrder.slotFrames(ids: orderedIDs, widths: itemWidths,
                                           defaultWidth: Self.iconTarget, spacing: Self.itemSpacing)
        HStack(spacing: 8) {
            Image(systemName: "archivebox")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Desvan.Palette.paperTertiary)
                .accessibilityHidden(true)
            if !isDemo && !store.hasAccess {
                Button("Allow access to your menu bar icons") { store.requestAccess() }
                    .font(.system(size: 12))
                    .buttonStyle(.plain)
                    .desvanHitTarget()
            } else if !isDemo && items.isEmpty && store.isLoading {
                ProgressView("Finding menu bar icons…")
                    .controlSize(.small)
                    .font(.system(size: 12))
            } else if items.isEmpty {
                Button { model.actions.openDrawerSettings() } label: {
                    Label("Choose icons for Altillo", systemImage: "plus.circle")
                        .font(.system(size: 12))
                        .frame(maxWidth: .infinity, minHeight: DesvanHitTarget.minimum, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: Self.itemSpacing) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            stripButton(item, index: index, count: items.count, slots: slots)
                        }
                    }
                    .coordinateSpace(.named(Self.stripSpace))
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDisabled(drag != nil)
                .reportsHorizontalScroll(id: "drawer.icons", model: model)
            }
            Spacer(minLength: 0)
            if !isDemo, let problem = store.problem {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Desvan.Palette.warning)
                    .help(problem).accessibilityLabel(problem)
            }
            Button { model.actions.openDrawerSettings() } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13.5))
                    .frame(width: Self.iconTarget, height: Self.iconTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose Drawer icons")
            .accessibilityLabel("Choose Drawer icons")
        }
        .foregroundStyle(Desvan.Palette.paperSecondary)
        .padding(.horizontal, 12)
        .frame(height: NotchChrome.drawerHeight)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Desvan.Palette.woodRaised.opacity(0.7))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Desvan.Palette.hairlineStrong, lineWidth: 0.75)
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Drawer")
        // Opening the notch is the lazy refresh point; nothing refreshes while it is closed.
        .onAppear { if !isDemo { store.setVisible(true, for: .notch) } }
        .onDisappear {
            drag = nil
            if !isDemo { store.setVisible(false, for: .notch) }
        }
        .onChange(of: isDragging) { _, dragging in
            guard !dragging else { return }
            Task { @MainActor in
                guard drag != nil else { return }
                withAnimation(Desvan.Motion.pick(Desvan.Motion.settle, reduceMotion: reduceMotion)) {
                    drag = nil
                }
            }
        }
    }

    private func stripButton(
        _ item: StripItem, index: Int, count: Int, slots: [String: ClosedRange<CGFloat>]
    ) -> some View {
        let entry = item.entry
        let isDragged = drag?.entryID == entry.id
        let offsetX = dragOffset(for: entry.id, in: slots)

        return MenuBarPopupAnchorReader(toolTip: entry.hoverName) { anchor in
            Button {
                guard !isDemo else { return }
                store.activate(entry, anchor: anchor)
            } label: {
                // Template (single-colour) symbols take the paper tone; app icons keep their colours.
                MenuBarGlyph(image: item.icon)
                    .foregroundStyle(Desvan.Palette.paper)
                    .padding(.horizontal, 6)
                    .frame(minWidth: Self.iconTarget, minHeight: Self.iconTarget)
                    .background {
                        if isDragged {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Desvan.Palette.plank.opacity(0.95))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Desvan.Palette.bulb.opacity(0.55), lineWidth: 0.75)
                                }
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                if itemWidths[entry.id] != width { itemWidths[entry.id] = width }
            }
            .scaleEffect(isDragged && !reduceMotion ? 1.06 : 1)
            .shadow(color: .black.opacity(isDragged ? 0.35 : 0), radius: 4, y: 2)
            .highPriorityGesture(dragGesture(for: entry))
            .contextMenu {
                if !isDemo {
                    Button("Open menu") {
                        store.activate(entry, anchor: anchor)
                    }
                    if count > 1 {
                        Divider()
                        Button("Move left", systemImage: "arrow.left") { step(entry, by: -1) }
                            .disabled(!canReorder || index == 0)
                        Button("Move right", systemImage: "arrow.right") { step(entry, by: 1) }
                            .disabled(!canReorder || index == count - 1)
                    }
                    Divider()
                    Button("Move to Menu Bar") { store.move(entry, toDrawer: false) }
                }
            }
            .help(entry.hoverName)
            .onAppear { if !isDemo { store.registerAnchor(anchor, for: entry) } }
            .onDisappear { itemWidths[entry.id] = nil }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Open \(entry.title) from \(entry.application.name)")
            .accessibilityHint(count > 1 && !isDemo ? String(localized: "Drag to reorder") : "")
            .accessibilityAction {
                guard !isDemo else { return }
                store.activate(entry, anchor: anchor)
            }
            .accessibilityActions {
                if !isDemo, count > 1 {
                    if index > 0 {
                        Button("Move left") { step(entry, by: -1) }
                    }
                    if index < count - 1 {
                        Button("Move right") { step(entry, by: 1) }
                    }
                }
            }
        }
        .offset(x: offsetX)
        .zIndex(isDragged ? 1 : 0)
        // The dragged icon stays under the pointer while its neighbours spring into place.
        .transaction { transaction in
            if isDragged { transaction.animation = nil }
        }
    }

    private func dragOffset(for entryID: String, in slots: [String: ClosedRange<CGFloat>]) -> CGFloat {
        guard let drag, drag.entryID == entryID, let range = slots[entryID] else { return 0 }
        let slotMidX = (range.lowerBound + range.upperBound) / 2
        return (drag.pointerX - drag.grabOffset) - slotMidX
    }

    private func dragGesture(for entry: MenuBarEntry) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.stripSpace))
            .updating($isDragging) { _, dragging, _ in dragging = true }
            .onChanged { value in
                let currentItems = items
                guard canReorder, currentItems.count > 1 else {
                    drag = nil
                    return
                }
                let orderedIDs = currentItems.map(\.id)
                let slots = DrawerOrder.slotFrames(ids: orderedIDs, widths: itemWidths,
                                                   defaultWidth: Self.iconTarget, spacing: Self.itemSpacing)
                if drag?.entryID != entry.id {
                    guard let range = slots[entry.id] else { return }
                    let slotMidX = (range.lowerBound + range.upperBound) / 2
                    withAnimation(Desvan.Motion.pick(Desvan.Motion.lift, reduceMotion: reduceMotion)) {
                        drag = DragState(entryID: entry.id, grabOffset: value.startLocation.x - slotMidX,
                                         pointerX: value.location.x)
                    }
                } else {
                    drag?.pointerX = value.location.x
                }
                guard let targetID = DrawerOrder.dragTarget(movingID: entry.id, pointerX: value.location.x,
                                                            in: orderedIDs, slots: slots) else { return }
                let targetEntry = targetID.flatMap { id in currentItems.first { $0.id == id }?.entry }
                withAnimation(Desvan.Motion.pick(Desvan.Motion.section, reduceMotion: reduceMotion)) {
                    if store.reorderDrawerEntry(entry, before: targetEntry) {
                        model.actions.haptic(.snap)
                    }
                }
            }
            .onEnded { _ in
                withAnimation(Desvan.Motion.pick(Desvan.Motion.settle, reduceMotion: reduceMotion)) {
                    drag = nil
                }
            }
    }

    private func step(_ entry: MenuBarEntry, by offset: Int) {
        guard canReorder else { return }
        withAnimation(Desvan.Motion.pick(Desvan.Motion.section, reduceMotion: reduceMotion)) {
            if store.moveDrawerEntry(entry, by: offset) {
                model.actions.haptic(.snap)
            }
        }
    }

    /// Each icon is a 30 pt target (above the 28 pt minimum, `DesvanHitTarget`) around its glyph, shown at its native
    /// menu-bar size (up to 24 pt), like the menu bar's own spacing.
    private static let iconTarget: CGFloat = 30

    private func icon(for entry: MenuBarEntry) -> NSImage? {
        if !isDemo { return store.stripIcon(for: entry) }
        let symbol = switch entry.id {
        case "demo-cloud": "icloud"
        case "demo-vpn": "lock.shield"
        case "demo-focus": "moon"
        default: "app.dashed"
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
    }

    private static let demoEntries = [
        MenuBarEntry(id: "demo-cloud", application: MenuBarApplication(pid: 0, bundleID: "demo.cloud", name: "Cloud drive"), title: "Cloud drive", frame: .zero),
        MenuBarEntry(id: "demo-vpn", application: MenuBarApplication(pid: 0, bundleID: "demo.vpn", name: "VPN"), title: "VPN", frame: .zero),
        MenuBarEntry(id: "demo-focus", application: MenuBarApplication(pid: 0, bundleID: "demo.focus", name: "Focus"), title: "Focus", frame: .zero),
    ]
}
