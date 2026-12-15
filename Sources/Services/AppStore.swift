import AppKit
import Foundation

private struct PersistedState: Codable {
    var preferences: Preferences
    var pinned: [String]?
    var recent: [RecentItem]
    var session: PersistedSession?
    var lastDeleted: [DeletedItem]?
    var lastUndo: UndoRecord?

    init(preferences: Preferences, pinned: [String]?, recent: [RecentItem], session: PersistedSession?, lastDeleted: [DeletedItem]?, lastUndo: UndoRecord? = nil) {
        self.preferences = preferences
        self.pinned = pinned
        self.recent = recent
        self.session = session
        self.lastDeleted = lastDeleted
        self.lastUndo = lastUndo
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        preferences = (try? container.decode(Preferences.self, forKey: .preferences)) ?? Preferences()
        pinned = try? container.decode([String].self, forKey: .pinned)
        recent = (try? container.decode([RecentItem].self, forKey: .recent)) ?? []
        session = try? container.decode(PersistedSession.self, forKey: .session)
        lastDeleted = try? container.decode([DeletedItem].self, forKey: .lastDeleted)
        lastUndo = try? container.decode(UndoRecord.self, forKey: .lastUndo)
    }
}

@MainActor
final class AppStore {
    static let shared = AppStore()

    var preferences = Preferences()
    var pinned: [String]?
    var recent: [RecentItem] = []
    var session: PersistedSession?
    var lastDeleted: [DeletedItem]?
    /// The last mutating operation (move/copy/rename/create/extract/trash), for Undo.
    var lastUndo: UndoRecord?

    private let stateURL: URL
    private let writeQueue = DispatchQueue(label: "tools.macexplorer.state-writer", qos: .utility)
    private var pendingSave: DispatchWorkItem?

    private init() {
        let transient = CommandLine.arguments.contains {
            ["--ui-test", "--self-test", "--screenshot", "--screenshot-exit"].contains($0)
        }
        let directory: URL
        if transient {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("MacExplorerState-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            directory = support.appendingPathComponent("Mac Explorer", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        stateURL = directory.appendingPathComponent("state.json")
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        guard let state = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        preferences = state.preferences
        pinned = state.pinned
        recent = state.recent
        session = state.session
        lastDeleted = state.lastDeleted?.filter { FileManager.default.fileExists(atPath: $0.trashPath) }
        if lastDeleted?.isEmpty == true { lastDeleted = nil }
        lastUndo = state.lastUndo.flatMap(Self.sanitizedUndo)
        // Pre-unified state: no lastUndo recorded, but a Trash receipt exists.
        if lastUndo == nil, let lastDeleted {
            lastUndo = UndoRecord(kind: .trash, trashed: lastDeleted)
        }
    }

    /// Drops undo entries whose items no longer exist (deleted/moved outside the app).
    private static func sanitizedUndo(_ record: UndoRecord) -> UndoRecord? {
        var record = record
        record.moves = record.moves.filter { FileManager.default.fileExists(atPath: $0.from) }
        record.created = record.created.filter { FileManager.default.fileExists(atPath: $0) }
        record.trashed = record.trashed?.filter { FileManager.default.fileExists(atPath: $0.trashPath) }
        if record.trashed?.isEmpty == true { record.trashed = nil }
        return record.isEmpty ? nil : record
    }

    /// Coalesces bursts of changes into one write, off the main thread.
    func save() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingSave = nil
            self?.writeNow(inBackground: true)
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Writes synchronously (use at termination).
    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        writeNow(inBackground: false)
    }

    private func writeNow(inBackground: Bool = false) {
        let state = PersistedState(
            preferences: preferences,
            pinned: pinned,
            recent: recent,
            session: session,
            lastDeleted: lastDeleted,
            lastUndo: lastUndo
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        let url = stateURL
        let write: @Sendable () -> Void = {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
        if inBackground {
            writeQueue.async(execute: write)
        } else {
            writeQueue.sync(execute: write)
        }
    }

    func saveSession(_ snapshot: PersistedSession) {
        guard session != snapshot else { return }
        session = snapshot
        save()
    }

    func ensureDefaults(system: SystemInfo) {
        guard pinned == nil else { return }
        let keys = ["desktop", "downloads", "documents", "pictures", "music", "videos", "applications"]
        pinned = system.specialFolders.filter { keys.contains($0.key) }.map { $0.path }
        save()
    }

    var pinnedPaths: [String] {
        pinned ?? []
    }

    func togglePin(_ paths: [String]) -> Bool {
        let unique = Array(Set(paths)).sorted()
        guard !unique.isEmpty else { return false }
        var current = pinned ?? []
        let allPinned = unique.allSatisfy { current.contains($0) }
        if allPinned {
            current.removeAll { unique.contains($0) }
        } else {
            for path in unique where !current.contains(path) {
                current.append(path)
            }
            preferences.quickAccessOpen = true
        }
        pinned = current
        save()
        return !allPinned
    }

    func isPinned(_ path: String) -> Bool {
        pinned?.contains(path) ?? false
    }

    func addRecent(_ entry: FileEntry) {
        guard !entry.isDirectory else { return }
        let item = RecentItem(
            path: entry.path,
            name: entry.name,
            kind: entry.kind,
            modified: entry.modified,
            parent: PathTools.dirname(entry.path)
        )
        recent.removeAll { $0.path == item.path }
        recent.insert(item, at: 0)
        if recent.count > 12 { recent.removeLast(recent.count - 12) }
        save()
    }

    func removeRecent(_ path: String) {
        recent.removeAll { $0.path == path }
        save()
    }

    func clearRecent() {
        recent = []
        save()
    }
}
