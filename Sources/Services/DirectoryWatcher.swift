import CoreServices
import Foundation

/// Shared between the main-actor watcher and the FSEvents queue. FSEvents retains it
/// through the stream context, so an in-flight callback can never see a freed object.
private final class WatcherContext: @unchecked Sendable {
    let watchedPath: String
    weak var watcher: DirectoryWatcher?

    init(watchedPath: String, watcher: DirectoryWatcher) {
        self.watchedPath = watchedPath
        self.watcher = watcher
    }

    /// Runs on the FSEvents queue, so unrelated events never reach the main thread.
    func isRelevant(paths: [String], flags: UnsafeBufferPointer<FSEventStreamEventFlags>) -> Bool {
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
            | UInt32(kFSEventStreamEventFlagRootChanged)
            | UInt32(kFSEventStreamEventFlagUserDropped)
            | UInt32(kFSEventStreamEventFlagKernelDropped)
        for (index, path) in paths.enumerated() {
            let flag = index < flags.count ? flags[index] : 0
            if flag & rescan != 0 { return true }
            var eventPath = path
            while eventPath.count > 1, eventPath.hasSuffix("/") { eventPath.removeLast() }
            if eventPath == watchedPath { return true }
        }
        return false
    }
}

/// Serialized exclusively on `DirectoryWatcher.queue` so stream setup/teardown
/// (including `fileExists` and `FSEventStreamStart` on SMB mounts) never blocks the main thread.
private final class StreamHolder: @unchecked Sendable {
    let queue: DispatchQueue
    private var stream: FSEventStreamRef?
    private var activePath: String?
    private var generation: UInt64 = 0

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func requestWatch(path: String, watcher: DirectoryWatcher) {
        let gen = nextGeneration()
        queue.async { [weak self, weak watcher] in
            guard let self, self.isCurrent(gen) else { return }
            if self.activePath == path, self.stream != nil { return }
            self.tearDownOnQueue()
            guard let watcher, FileManager.default.fileExists(atPath: path) else { return }
            guard self.isCurrent(gen) else { return }

            let box = WatcherContext(watchedPath: path, watcher: watcher)
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: watcherContextRetain,
                release: watcherContextRelease,
                copyDescription: nil
            )
            // Directory-level events only (no kFSEventStreamCreateFlagFileEvents): the listing
            // only changes when the watched directory itself changes, and per-file events from
            // the whole subtree (e.g. a build under ~) would otherwise flood the app.
            let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes)
                | UInt32(kFSEventStreamCreateFlagWatchRoot)
                | UInt32(kFSEventStreamCreateFlagNoDefer)
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                directoryWatcherCallback,
                &context,
                [path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.2,
                flags
            ) else {
                return
            }
            FSEventStreamSetDispatchQueue(created, self.queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                return
            }
            if self.isCurrent(gen) {
                self.stream = created
                self.activePath = path
            } else {
                FSEventStreamStop(created)
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
            }
        }
    }

    func requestStop() {
        _ = nextGeneration()
        queue.async { [weak self] in
            self?.tearDownOnQueue()
        }
    }

    private let generationLock = NSLock()

    private func nextGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == gen
    }

    private func tearDownOnQueue() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        activePath = nil
    }
}

@MainActor
final class DirectoryWatcher {
    var onChange: (() -> Void)?

    private let holder = StreamHolder(queue: DispatchQueue(label: "tools.macexplorer.directory-watcher", qos: .utility))
    private var watchedPath: String?
    private var pendingChange: DispatchWorkItem?

    func watch(path: String) {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        if watchedPath == standardized { return }
        pendingChange?.cancel()
        pendingChange = nil
        watchedPath = standardized
        holder.requestWatch(path: standardized, watcher: self)
    }

    func stop() {
        pendingChange?.cancel()
        pendingChange = nil
        guard watchedPath != nil else { return }
        watchedPath = nil
        holder.requestStop()
    }

    isolated deinit {
        pendingChange?.cancel()
        holder.requestStop()
    }

    fileprivate func scheduleChange(for path: String) {
        guard watchedPath == path else { return }
        pendingChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingChange = nil
            self.onChange?()
        }
        pendingChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

// File-level (nonisolated) on purpose: FSEvents invokes these on its own queue, including
// when the stream is deallocated. Closures written inside the @MainActor class would
// inherit main-actor isolation and trap at runtime.
private func watcherContextRetain(_ info: UnsafeRawPointer?) -> UnsafeRawPointer? {
    guard let info else { return nil }
    _ = Unmanaged<WatcherContext>.fromOpaque(info).retain()
    return info
}

private func watcherContextRelease(_ info: UnsafeRawPointer?) {
    guard let info else { return }
    Unmanaged<WatcherContext>.fromOpaque(info).release()
}

private func directoryWatcherCallback(
    _ stream: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info, numEvents > 0 else { return }
    let context = Unmanaged<WatcherContext>.fromOpaque(info).takeUnretainedValue()
    let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
    let flags = UnsafeBufferPointer(start: eventFlags, count: numEvents)
    guard context.isRelevant(paths: paths, flags: flags) else { return }
    let path = context.watchedPath
    Task { @MainActor [weak context] in
        context?.watcher?.scheduleChange(for: path)
    }
}
