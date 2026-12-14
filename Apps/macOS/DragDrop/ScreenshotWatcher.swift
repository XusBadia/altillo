import Foundation

/// Watches Spotlight for newly saved macOS screenshots (`kMDItemIsScreenCapture == 1`) while enabled (R63).
/// Opt-in: starts only when the user enables "Add new screenshots to the shelf" in Settings. Never requests
/// Screen Recording permission; delivers each finalized file URL once so the Shelf can add a lightweight reference.
@MainActor
final class ScreenshotWatcher {
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var seenPaths: Set<String> = []
    private var startedAt: Date = .distantFuture
    private var onScreenshot: ((URL) -> Void)?

    func update(enabled: Bool, onScreenshot: @escaping (URL) -> Void) {
        self.onScreenshot = onScreenshot
        if enabled {
            startIfNeeded()
        } else {
            stop()
        }
    }

    func stop() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        query?.stop()
        query = nil
        seenPaths.removeAll()
    }

    private func startIfNeeded() {
        guard query == nil else { return }
        startedAt = Date()
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUserHomeScope]
        q.predicate = NSPredicate(format: "kMDItemIsScreenCapture == 1 && kMDItemFSCreationDate >= %@", startedAt as NSDate)
        q.notificationBatchingInterval = 0.5

        let center = NotificationCenter.default
        let handleUpdate: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.harvest()
            }
        }
        observers.append(center.addObserver(forName: .NSMetadataQueryDidUpdate, object: q, queue: .main, using: handleUpdate))
        observers.append(center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: q, queue: .main, using: handleUpdate))
        query = q
        q.start()
    }

    private func harvest() {
        guard let query else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }

        let count = query.resultCount
        for index in 0..<count {
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey as String) as? String,
                  !seenPaths.contains(path) else { continue }
            let url = URL(filePath: path)
            // Ignore hidden temporary files macOS writes while the floating thumbnail is still on screen.
            guard !url.lastPathComponent.hasPrefix("."),
                  FileManager.default.fileExists(atPath: path) else { continue }
            if let created = item.value(forAttribute: NSMetadataItemFSCreationDateKey as String) as? Date,
               created < startedAt.addingTimeInterval(-2) {
                seenPaths.insert(path)
                continue
            }
            seenPaths.insert(path)
            onScreenshot?(url)
        }
    }
}
