import AltilloCore
import AppKit
import Foundation
import Observation

/// The clipboard section («Portapapeles»): the last things the user copied (texts, images, and files by reference)
/// while the section is on.
///
/// macOS has no pasteboard-changed notification, so it looks at `NSPasteboard.changeCount` (one integer, no
/// contents, never the privacy alert) every 0.75 s with a generous timer tolerance, **only while the Clipboard
/// section is enabled**; turning it off stops the timer and forgets everything. Contents are read only after the
/// types say it's text, an image or file references that aren't marked private and don't come from a password
/// manager (`ClipboardPrivacy`); a copied file's contents are never read, only where it is. Everything lives in
/// memory; surviving a relaunch is an opt-in (`keepsHistory`), saved by `ClipboardArchive` (images beside it, by
/// `ClipboardImages`). Nothing ever leaves the Mac.
@MainActor
@Observable
final class ClipboardStore {
    /// How often the pasteboard's change count is looked at, and how late the system may run the check to batch
    /// it with other wake-ups.
    static let interval: TimeInterval = 0.75
    static let tolerance: TimeInterval = 0.3

    private(set) var history = ClipboardHistory()
    /// The section is on and the pasteboard is being watched.
    private(set) var isWatching = false
    /// The user told macOS never to let Altillo read the clipboard (System Settings › Privacy & Security ›
    /// Paste from Other Apps).
    private(set) var isAccessDenied = false
    /// The slip just copied back, for the "Copied" moment. Cleared after a beat.
    private(set) var justCopied: ClipboardItem.ID?
    /// The last clear or deletion, which "Undo" puts back (while it's offered).
    private(set) var undoable: Undoable?

    struct Undoable {
        enum Kind: Equatable { case clear, delete }
        let kind: Kind
        var removed: ClipboardHistory
        let restoreImages: (@MainActor () -> Void)?
    }

    // The section's own UI state, kept here so the notch knows when it must stay open.
    var query = "" {
        didSet { if query != oldValue { selection = nil } }
    }
    var isSearchFocused = false
    /// The slip picked with ↑↓ (Return copies it).
    var selection: ClipboardItem.ID?

    /// Bumped to put the cursor in the search field (the global shortcut opens the section ready to type).
    private(set) var searchFocusRequest = 0
    /// The last request the view acted on, so one made before the view was there is honoured on appear.
    @ObservationIgnored private var handledSearchFocusRequest = 0

    func requestSearchFocus() { searchFocusRequest += 1 }

    /// True once per request; the view then moves the cursor to the search field (when there is one).
    func takeSearchFocusRequest() -> Bool {
        guard searchFocusRequest != handledSearchFocusRequest else { return false }
        handledSearchFocusRequest = searchFocusRequest
        return true
    }

    /// Opened from the global shortcut with "paste into the app in front" on: the next slip copied is pasted there
    /// too (`onPasteRequest`). Cleared once used, and when the section goes away.
    var pastesNextCopy = false
    /// Presses ⌘V in the app that was in front (the coordinator's job: it knows that app and closes the notch).
    @ObservationIgnored var onPasteRequest: (() -> Void)?

    /// Typing in the search field, or a search on screen: don't close under the user.
    var holdsOpen: Bool { isSearchFocused || !query.isEmpty }

    /// Only one kind of slip on screen (texts, images or files), or all of them.
    var kindFilter: ClipboardContent.Kind? {
        didSet { if kindFilter != oldValue { selection = nil } }
    }

    var isFiltering: Bool { kindFilter != nil || !query.isEmpty }

    func resetFilters() {
        query = ""
        kindFilter = nil
        selection = nil
    }

    /// Slips for the current search and filter, in the order the section shows them.
    var visibleItems: [ClipboardItem] { history.matching(query, kind: kindFilter) }

    /// Keep the history after quitting (off by default). Stored in the store's own defaults key.
    var keepsHistory: Bool {
        didSet {
            guard keepsHistory != oldValue else { return }
            defaults.set(keepsHistory, forKey: Self.keepsHistoryKey)
            if keepsHistory {
                persist()
            } else {
                // The images only on disk come back into memory before the folder goes.
                for image in history.items.compactMap(\.image) { _ = images.data(for: image) }
                archive.delete()
                syncImages()
            }
        }
    }

    /// Keep copied images too (on by default). Off, new images are let by; the ones already here stay.
    var keepsImages: Bool {
        didSet {
            guard keepsImages != oldValue else { return }
            defaults.set(keepsImages, forKey: Self.keepsImagesKey)
        }
    }

    /// Read the words in copied images so search finds them (on by default; Vision, on this Mac). Off, what was
    /// read is forgotten.
    var readsTextInImages: Bool {
        didSet {
            guard readsTextInImages != oldValue else { return }
            defaults.set(readsTextInImages, forKey: Self.readsTextInImagesKey)
            if readsTextInImages {
                readTextInImages()
            } else {
                reading?.cancel()
                reading = nil
                history.forgetRecognizedText()
                undoable?.removed.forgetRecognizedText()
                changed()
            }
        }
    }

    /// Apps whose copies are never kept (the user's own list, on top of the password managers Altillo already
    /// skips), by bundle id, in the order they were added.
    var excludedApps: [String] {
        didSet {
            guard excludedApps != oldValue else { return }
            defaults.set(excludedApps, forKey: Self.excludedAppsKey)
        }
    }

    func exclude(_ bundleID: String) {
        guard !isExcluded(bundleID) else { return }
        excludedApps.append(bundleID)
    }

    func include(_ bundleID: String) {
        excludedApps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    func isExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return excludedApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    static let excludedAppsKey = "clipboardExcludedApps"
    static let keepsHistoryKey = "clipboardKeepsHistory"
    static let keepsImagesKey = "clipboardKeepsImages"
    static let readsTextInImagesKey = "clipboardReadsTextInImages"

    /// The PNGs behind the image slips.
    let images: ClipboardImages

    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let archive: ClipboardArchive
    @ObservationIgnored private let frontmostBundleID: @MainActor () -> String?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastChangeCount = 0
    @ObservationIgnored private var ownChangeCount: Int?
    @ObservationIgnored private var copiedReset: Task<Void, Never>?
    @ObservationIgnored private(set) var undoExpiry: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var reading: Task<Void, Never>?
    @ObservationIgnored var recognizeText: @Sendable (Data) async -> String = ClipboardImages.recognizeText
    /// The app that was in front until a moment ago, and when it stopped being.
    @ObservationIgnored private var leftApp: (bundleID: String?, at: Date)?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var tiffProvider: ClipboardTIFFProvider?
    @ObservationIgnored private weak var settings: AltilloSettings?

    /// Tests pass a private pasteboard, their own defaults and a scratch archive: the user's are never touched.
    init(
        pasteboard: NSPasteboard = .general,
        defaults: UserDefaults = .standard,
        archive: ClipboardArchive = .standard,
        frontmostBundleID: @escaping @MainActor () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
    ) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.archive = archive
        self.frontmostBundleID = frontmostBundleID
        images = ClipboardImages(folder: archive.url.deletingLastPathComponent().appending(path: "Images", directoryHint: .isDirectory))
        keepsHistory = defaults.bool(forKey: Self.keepsHistoryKey)
        keepsImages = defaults.object(forKey: Self.keepsImagesKey) as? Bool ?? true
        readsTextInImages = defaults.object(forKey: Self.readsTextInImagesKey) as? Bool ?? true
        excludedApps = defaults.stringArray(forKey: Self.excludedAppsKey) ?? []
        // Quick Look and drag-out files left by a crash.
        images.dropScratch()
        if Self.showsDemo { history = ClipboardHistory(items: ClipboardItem.samples()) }
    }

    // MARK: - Lifecycle

    /// Follows the Clipboard section: watching while it's enabled, nothing at all while it's off.
    func follow(_ settings: AltilloSettings) {
        self.settings = settings
        observeSettings()
    }

    private func observeSettings() {
        guard let settings else { return }
        let enabled = withObservationTracking {
            settings.isEnabled(.clipboard)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSettings() }
        }
        enabled ? start() : stop()
    }

    /// Starts watching. What's on the pasteboard already isn't read: only what's copied from now on.
    func start() {
        guard !isWatching else { return }
        isWatching = true
        if keepsHistory, history.isEmpty, let saved = archive.load() {
            // An image whose PNG went missing can't be copied back: its slip goes too.
            history = ClipboardHistory(items: saved.items.filter { $0.image.map(images.has) ?? true })
        }
        syncImages()
        readTextInImages()
        lastChangeCount = pasteboard.changeCount
        refreshAccess()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = Self.tolerance
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        var front = frontmostBundleID()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                self?.leftApp = (front, .now)
                front = app?.bundleIdentifier
            }
        }
        DiagnosticLog.shared.record("clipboard", "watching (every \(Self.interval) s)")
    }

    /// Stops watching and forgets what's in memory (a saved history stays on disk if the user keeps one).
    func stop() {
        guard isWatching else { return }
        let saved = history
        session += 1
        reading?.cancel()
        reading = nil
        isWatching = false
        timer?.invalidate()
        timer = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        leftApp = nil
        if keepsHistory { saveNow() }
        if !Self.showsDemo { history = ClipboardHistory() }
        // An expired Undo must never sync the empty in-memory history over the saved image folder.
        undoExpiry?.cancel()
        undoExpiry = nil
        undoable = nil
        // Nothing in memory; on disk only what a kept history still points to.
        if Self.showsDemo { images.retainInMemory([]) } else { images.retain(memory: [], disk: diskImages(for: saved)) }
        images.dropScratch()
        resetFilters()
        pastesNextCopy = false
        DiagnosticLog.shared.record("clipboard", "stopped watching")
    }

    // MARK: - Watching

    /// One tick: compares the change count and, only when it moved, looks at what arrived.
    func check() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        // Our own copy-back: already in the history, already on top.
        if count == ownChangeCount { return }
        let types = pasteboard.types?.map(\.rawValue) ?? []
        let frontmost = frontmostBundleID()
        // An app the user excluded: nothing is read, as with a password manager. Also when it was in front a moment
        // ago (copied, then switched away before this tick came round).
        if isExcluded(frontmost) || isExcluded(recentlyLeftApp()) {
            DiagnosticLog.shared.record("clipboard", "skipped: an excluded app")
            return
        }
        var decision = ClipboardPrivacy.decide(types: types, frontmostBundleID: frontmost)
        switch decision {
        case .skipPrivate:
            DiagnosticLog.shared.record("clipboard", "skipped: private (marked, or from a password manager)")
            return
        case .skipNotText:
            return
        case .recordImage where !keepsImages:
            return
        case .record, .recordFiles, .recordImage:
            break
        }
        refreshAccess()
        guard !isAccessDenied else { return }
        let source = types.contains(ClipboardPrivacy.sourceType)
            ? pasteboard.string(forType: .init(ClipboardPrivacy.sourceType)) : nil
        // An app may copy on a password manager's (or an excluded app's) behalf and say so.
        guard !ClipboardPrivacy.isPasswordManager(source), !isExcluded(source) else { return }
        let bundleID = source ?? frontmost
        // Some browsers' "Copy Image" put the image's address beside it as plain text: that's an image.
        if decision == .record, keepsImages, types.contains(where: ClipboardPrivacy.imageTypes.contains),
           ClipboardPrivacy.isJustAnAddress(pasteboard.string(forType: .string)) {
            decision = .recordImage
        }
        if decision == .recordImage {
            ingestImage(sourceBundleID: bundleID)
            return
        }
        guard let content = read(decision) else { return }
        let richText = decision == .record ? readRichText(types) : nil
        history.record(content, richText: richText, at: .now, sourceBundleID: bundleID,
                       sourceName: Self.appName(for: bundleID))
        changed()
    }

    /// Images still being turned into slips (decoded, converted and hashed off the main thread).
    @ObservationIgnored private(set) var pendingImages = 0
    /// Bumped by `stop()`: an image still being prepared from before is dropped, not recorded after the fact.
    @ObservationIgnored private var session = 0

    /// Takes the image's bytes now and prepares the slip off the main thread (a 5K TIFF takes a moment to become
    /// a PNG); it lands where it belongs by time even if something else was copied meanwhile.
    private func ingestImage(sourceBundleID: String?) {
        guard let raw = ClipboardImages.rawImage(from: pasteboard) else { return }
        let copiedAt = Date.now
        let sourceName = Self.appName(for: sourceBundleID)
        let session = session
        pendingImages += 1
        Task { [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) {
                ClipboardImages.prepare(raw.data, isPNG: raw.isPNG)
            }.value
            guard let self else { return }
            self.pendingImages -= 1
            guard session == self.session else { return }
            guard let (image, png) = prepared else {
                DiagnosticLog.shared.record("clipboard", "skipped an image: unreadable or over \(ClipboardImages.maxBytes / 1_048_576) MB")
                return
            }
            self.images.add(png, for: image)
            self.history.record(.image(image), at: copiedAt, sourceBundleID: sourceBundleID, sourceName: sourceName)
            self.changed()
            self.readTextInImages()
        }
    }

    /// What's on the pasteboard, as a slip: the text, or where the copied files are (never what's in them).
    private func read(_ decision: ClipboardPrivacy.Decision) -> ClipboardContent? {
        switch decision {
        case .record:
            let text = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL)
            return ClipboardPrivacy.keepable(text).map(ClipboardContent.text)
        case .recordFiles:
            let urls = (pasteboard.readObjects(forClasses: [NSURL.self],
                                               options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            guard !urls.isEmpty, urls.count <= ClipboardPrivacy.maxFiles else { return nil }
            // Copied again: the bookmarks the slip has are reused, so a repeat copy costs no disk work.
            let files = ClipboardContent.files(urls.map { ClipboardFile(url: $0, bookmarked: false) })
            if let existing = history.items.first(where: { $0.content.isSameCopy(as: files) }) { return existing.content }
            return .files(urls.enumerated().map { index, url in
                ClipboardFile(url: url, bookmarked: index < ClipboardPrivacy.maxBookmarkedFiles)
            })
        case .recordImage, .skipPrivate, .skipNotText:
            return nil
        }
    }

    /// The formatting beside a copied text (RTF, HTML), when the app offered some that fits.
    private func readRichText(_ types: [String]) -> ClipboardRichText? {
        let rtf = types.contains(NSPasteboard.PasteboardType.rtf.rawValue) ? pasteboard.data(forType: .rtf) : nil
        let html = types.contains(NSPasteboard.PasteboardType.html.rawValue) ? pasteboard.data(forType: .html) : nil
        return ClipboardRichText(rtf: rtf, html: html)
    }

    /// Reads the words in the images not read yet, one at a time, off the main thread. Each result lands on every
    /// slip showing that image (and is saved with a kept history).
    private func readTextInImages() {
        guard readsTextInImages, reading == nil, history.items.contains(where: { $0.image != nil }) else { return }
        reading = Task { [weak self, images, recognizeText] in
            // A damaged or temporarily inaccessible PNG must not block all the other images.
            var skipped: Set<String> = []
            while let image = self?.history.items.lazy.compactMap(\.image).first(where: {
                $0.recognizedText == nil && !skipped.contains($0.hash)
            }) {
                guard !Task.isCancelled else { return }
                guard let png = await images.loadData(for: image) else {
                    skipped.insert(image.hash)
                    continue
                }
                guard !Task.isCancelled else { return }
                let text = await recognizeText(png)
                guard !Task.isCancelled, let self else { return }
                history.setRecognizedText(text, forImage: image.hash)
                changed()
            }
            if !Task.isCancelled { self?.reading = nil }
        }
    }

    /// What's on disk follows what's kept: the history's images while it's kept after quitting, nothing otherwise.
    private func diskImages(for history: ClipboardHistory) -> Set<String>? {
        keepsHistory ? history.imageHashes : nil
    }

    /// Drops every PNG the history (and Undo) no longer points to, from memory and disk alike. Design reviews
    /// (`-demoClipboard`) never touch the disk.
    private func syncImages() {
        let memory = history.imageHashes.union(undoable?.removed.imageHashes ?? [])
        if Self.showsDemo {
            images.retainInMemory(memory)
        } else {
            images.retain(memory: memory, disk: diskImages(for: history))
        }
    }

    /// The app left within the last tick and a bit: a copy made there may only be seen now.
    private func recentlyLeftApp() -> String? {
        guard let leftApp, Date.now.timeIntervalSince(leftApp.at) < Self.interval + Self.tolerance + 0.2 else { return nil }
        return leftApp.bundleID
    }

    private func refreshAccess() {
        let denied = pasteboard.accessBehavior == .alwaysDeny
        if denied != isAccessDenied { isAccessDenied = denied }
    }

    // MARK: - Actions

    /// Puts a slip back on the clipboard, with a short "Copied" moment. Says it came from Altillo. A text goes back
    /// with its formatting unless `plain`. False when there's nothing left to copy (the files or the image are gone).
    @discardableResult
    func copy(_ item: ClipboardItem, plain: Bool = false) -> Bool {
        switch item.content {
        case let .text(text):
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            if !plain, let rich = item.richText {
                if let rtf = rich.rtf { pasteboard.setData(rtf, forType: .rtf) }
                if let html = rich.html { pasteboard.setData(html, forType: .html) }
            }
        case let .files(files):
            let urls = files.compactMap { $0.resolvedURL() }
            guard !urls.isEmpty else { return false }
            pasteboard.clearContents()
            pasteboard.writeObjects(urls as [NSURL])
            // Like Finder: the names as text too, so pasting into a text field gives them.
            pasteboard.setString(urls.map(\.lastPathComponent).joined(separator: "\n"), forType: .string)
        case let .image(image):
            guard let png = images.data(for: image) else { return false }
            pasteboard.clearContents()
            // PNG now; TIFF only if an app asks for it (converting a big image up front would stall the click).
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setData(png, forType: .png)
            let provider = ClipboardTIFFProvider(png: png)
            pasteboardItem.setDataProvider(provider, forTypes: [.tiff])
            tiffProvider = provider
            pasteboard.writeObjects([pasteboardItem])
        }
        if let id = Bundle.main.bundleIdentifier {
            pasteboard.setString(id, forType: .init(ClipboardPrivacy.sourceType))
        }
        ownChangeCount = pasteboard.changeCount
        lastChangeCount = pasteboard.changeCount
        history.touch(item.id)
        selection = item.id
        justCopied = item.id
        copiedReset?.cancel()
        copiedReset = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            self?.justCopied = nil
        }
        changed()
        if pastesNextCopy {
            pastesNextCopy = false
            onPasteRequest?()
        }
        return true
    }

    func delete(_ item: ClipboardItem) {
        guard let removed = history.remove(item.id) else { return }
        if selection == item.id { selection = nil }
        offerUndo(.delete, removed: [removed])
        changed()
    }

    @discardableResult
    func togglePin(_ item: ClipboardItem) -> Bool {
        let done = history.togglePin(item.id)
        if done { changed() }
        return done
    }

    func clear() {
        let removed = history.recent
        guard !removed.isEmpty else { return }
        history.clear()
        selection = nil
        offerUndo(.clear, removed: removed)
        changed()
    }

    func undo() {
        guard let undoable else { return }
        undoable.restoreImages?()
        history.restore(undoable.removed.items)
        self.undoable = nil
        undoExpiry?.cancel()
        undoExpiry = nil
        changed()
        // An image thrown away while it was being read comes back unread.
        readTextInImages()
    }

    private func offerUndo(_ kind: Undoable.Kind, removed: [ClipboardItem]) {
        let restoreImages = keepsHistory ? images.prepareUndo(for: removed.compactMap(\.image)) : nil
        undoable = Undoable(kind: kind, removed: ClipboardHistory(items: removed), restoreImages: restoreImages)
        undoExpiry?.cancel()
        undoExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.undoable = nil
            self?.undoExpiry = nil
            self?.syncImages()
        }
    }

    // MARK: - Keyboard

    /// ↑ / ↓ through the slips on screen (`offset` -1 / +1), starting from the top.
    @discardableResult
    func moveSelection(_ offset: Int) -> Bool {
        let items = visibleItems
        guard !items.isEmpty else { selection = nil; return false }
        guard let current = selection, let index = items.firstIndex(where: { $0.id == current }) else {
            selection = offset > 0 ? items.first?.id : items.last?.id
            return true
        }
        selection = items[min(max(index + offset, 0), items.count - 1)].id
        return true
    }

    /// Return in a search copies the first match unless the user selected a specific slip.
    var itemForReturn: ClipboardItem? {
        guard selection != nil || (isSearchFocused && query.contains(where: { !$0.isWhitespace })) else { return nil }
        let items = visibleItems
        if let selection { return items.first { $0.id == selection } }
        return items.first
    }

    // MARK: - Saving

    private func changed() {
        syncImages()
        guard keepsHistory else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func persist() {
        saveNow()
        syncImages()
    }

    private func saveNow() {
        saveTask?.cancel()
        guard keepsHistory, !Self.showsDemo else { return }
        do {
            try archive.save(history)
        } catch {
            DiagnosticLog.shared.record("clipboard", "couldn't save the history: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    static func appName(for bundleID: String?) -> String? {
        guard let bundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// `-demoClipboard YES`: sample slips for design reviews and screenshots, so the user's clipboard never
    /// has to be read (or written) to review the look.
    static let showsDemo = UserDefaults.standard.bool(forKey: "demoClipboard")
}

/// Hands out an image slip's TIFF only when an app pastes asking for TIFF.
final class ClipboardTIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let png: Data

    init(png: Data) {
        self.png = png
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation else { return }
        item.setData(tiff, forType: .tiff)
    }
}

extension ClipboardItem {
    /// Design-review slips (`-demoClipboard YES`).
    static func samples(now: Date = .now) -> [ClipboardItem] {
        [
            ClipboardItem(text: "Meet at the café on Carrer de Verdi at 6, table by the window.",
                          copiedAt: now.addingTimeInterval(-40), sourceBundleID: "com.apple.MobileSMS",
                          sourceName: "Messages"),
            ClipboardItem(text: "https://github.com/xusbadia/altillo/pull/128",
                          copiedAt: now.addingTimeInterval(-4 * 60), sourceBundleID: "com.apple.Safari",
                          sourceName: "Safari"),
            ClipboardItem(text: "xcodebuild -project Altillo.xcodeproj -scheme Altillo \\\n  -derivedDataPath build/dd test",
                          copiedAt: now.addingTimeInterval(-22 * 60), sourceBundleID: "com.apple.Terminal",
                          sourceName: "Terminal"),
            ClipboardItem(text: "Tracking number 1Z 999 AA1 01 2345 6784 — arriving Thursday",
                          copiedAt: now.addingTimeInterval(-3 * 3_600), sourceBundleID: "com.apple.mail",
                          sourceName: "Mail", isPinned: true),
            ClipboardItem(text: "The attic keeps what you need close, and out of the way until you do.\nSecond draft.",
                          copiedAt: now.addingTimeInterval(-26 * 3_600), sourceBundleID: "com.apple.Notes",
                          sourceName: "Notes"),
        ]
    }
}
