import Foundation

/// What to call each session's folder on screen, decided over all the sessions the user sees at once.
///
/// Usually just the folder's name ("app"). When sessions sit in different folders with the same name, each one gets
/// as many parent folders as it takes to tell it apart ("shop/app", "admin/app"), so nobody approves a change in the
/// wrong repository. `AgentSession.project` itself never changes: this is only for showing.
///
/// Works on the path's text alone, never on disk. A session whose folder isn't known (empty `cwd`) keeps its project
/// name and doesn't count as a clash.
public struct AgentProjectNames: Equatable, Sendable {
    public struct Name: Equatable, Sendable {
        /// "app", or "shop/app" when another "app" is on screen.
        public var text: String
        /// `text` in few characters for tight spots, keeping what tells it apart ("…production/app"). The same as
        /// `text` when it's short or nothing clashes.
        public var compact: String
        /// Parent folders were added: views must not truncate it freely.
        public var isQualified: Bool
    }

    /// How long a compact name should be. It grows if two of them would read the same.
    static let compactLength = 16

    /// By the folder's path components.
    private var names: [[String]: Name] = [:]

    public init(_ sessions: some Sequence<AgentSession>) {
        let folders = Set(sessions.map { Self.components($0.cwd) }.filter { !$0.isEmpty })
        let clashes = Dictionary(grouping: folders, by: { $0.last ?? "" }).values.filter { $0.count > 1 }
        let labels = clashes.flatMap { group in group.map { Label($0, among: group) } }
        guard !labels.isEmpty else { return }

        var length = Self.compactLength
        var compact = labels.map { $0.compact(length) }
        // Ends at the latest when every name is whole, and whole names are all different.
        while Set(compact).count < labels.count {
            length += 2
            compact = labels.map { $0.compact(length) }
        }
        for (label, compact) in zip(labels, compact) {
            names[label.folder] = Name(text: label.text, compact: compact, isQualified: true)
        }
    }

    public subscript(session: AgentSession) -> Name {
        names[Self.components(session.cwd)]
            ?? Name(text: session.project, compact: session.project, isQualified: false)
    }

    /// "/Users/me/shop/app/" → ["Users", "me", "shop", "app"]. Agents may report macOS's `/tmp` as `/private/tmp`.
    private static func components(_ path: String) -> [String] {
        let parts = path.split(separator: "/").map(String.init).filter { $0 != "." }
        if parts.count > 1, parts[0] == "private", ["tmp", "var", "etc"].contains(parts[1]) {
            return Array(parts.dropFirst())
        }
        return parts
    }

    /// One folder's name among the others that end the same.
    private struct Label {
        let folder: [String]
        /// The outermost folder shown: the one that tells it apart.
        let top: String
        /// The folders between `top` and the last one.
        let middle: [String]
        let last: String
        /// Where `top` stops being the same as its closest rival's.
        let difference: Int

        var text: String { ([top] + middle + [last]).joined(separator: "/") }

        init(_ folder: [String], among group: [[String]]) {
            self.folder = folder
            last = folder.last ?? ""
            let rivals = group.filter { $0 != folder }
            let depth = (1...folder.count).first { depth in
                !rivals.contains { $0.suffix(depth) == folder.suffix(depth) }
            }
            guard let depth, depth > 1 else {
                // The whole path is the end of another one ("/app" next to "/shop/app"): say it starts at the root.
                top = folder.count > 1 ? "/" + folder[0] : ""
                middle = Array(folder.dropFirst().dropLast())
                difference = 0
                return
            }
            let shown = folder.suffix(depth)
            let top = shown.first ?? ""
            self.top = top
            middle = Array(shown.dropFirst().dropLast())
            difference = rivals.filter { $0.count >= depth && $0.suffix(depth - 1) == folder.suffix(depth - 1) }
                .map { $0[$0.count - depth].commonPrefix(with: top).count }
                .max() ?? 0
        }

        /// The last folder is the same in every rival, so it gives way first; then the start `top` shares with them.
        func compact(_ length: Int) -> String {
            guard text.count > length else { return text }
            let separator = middle.isEmpty ? "/" : "/…/"
            let room = length - separator.count
            let lastRoom = min(last.count, max(5, room - top.count))
            return Self.keeping(difference, of: top, in: room - lastRoom) + separator
                + Self.withoutMiddle(last, in: lastRoom)
        }

        /// `text` in `room` characters, keeping the one at `index`.
        private static func keeping(_ index: Int, of text: String, in room: Int) -> String {
            guard text.count > room else { return text }
            if index < room - 1 { return text.prefix(room - 1) + "…" }
            let end = text.suffix(room - 1)
            if index >= text.count - end.count { return "…" + end }
            return "…" + text.dropFirst(index).prefix(room - 2) + "…"
        }

        private static func withoutMiddle(_ text: String, in room: Int) -> String {
            guard text.count > room else { return text }
            let tail = (room - 1) / 2
            return text.prefix(room - 1 - tail) + "…" + text.suffix(tail)
        }
    }
}
