import Darwin
import Foundation

struct TransferProgress: Sendable {
    var itemsTotal: Int
    var itemsDone: Int
    var bytesTotal: Int64
    var bytesDone: Int64
    var currentName: String
    var isPreparing: Bool
}

struct TransferOutcome: Sendable {
    var result: OpResult
    var remainingSources: [String]
    var cancelled: Bool
    /// Completed (source, destination) pairs, in completion order — for Undo.
    var moves: [UndoMove] = []
}

/// Copies or moves items one file at a time so a run can report progress and stop part-way.
/// Large files are copied in chunks, then `copyfile(COPYFILE_METADATA)` reapplies the source's
/// mode, dates, flags, extended attributes (resource forks included) and ACLs to the new file.
enum TransferService {
    /// `paste` keeps the clipboard's cut rules; `drop` keeps drag-and-drop's.
    enum Mode: Sendable {
        case paste
        case drop
    }

    private struct Cancelled: Error {}

    static func run(
        mode: Mode = .paste,
        sources: [String],
        into destination: String,
        move: Bool,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }
    ) -> TransferOutcome {
        let targetRoot = URL(fileURLWithPath: destination).standardizedFileURL.path
        var created: [String] = []
        var completedMoves: [UndoMove] = []
        var errors: [String] = []
        var remaining: [String] = []
        var cancelled = false

        if mode == .drop, FileService.statInfo(targetRoot)?.isDirectory != true {
            return TransferOutcome(
                result: .failure("The destination folder no longer exists."),
                remainingSources: [],
                cancelled: false
            )
        }

        var jobs: [(source: String, resolved: String, isDirectory: Bool)] = []
        for source in sources {
            let resolved = URL(fileURLWithPath: source).standardizedFileURL.path
            guard FileService.exists(resolved) else {
                errors.append("\(PathTools.basename(source)): no longer exists")
                continue
            }
            let isDirectory = FileService.statInfo(resolved)?.isDirectory ?? false
            if mode == .drop {
                if resolved == targetRoot { continue }
                if move, PathTools.dirname(resolved) == targetRoot { continue }
            } else if move, resolved == targetRoot || PathTools.dirname(resolved) == targetRoot {
                continue
            }
            if isDirectory, targetRoot.hasPrefix(resolved + "/") {
                errors.append("\(PathTools.basename(source)): " + (mode == .paste
                    ? "can’t paste a folder into itself"
                    : "can’t move a folder into itself"))
                if mode == .paste { remaining.append(source) }
                continue
            }
            jobs.append((source, resolved, isDirectory))
        }

        let tracker = Tracker(isCancelled: isCancelled, emit: progress)
        tracker.emitPreparing()
        // A move within one volume is a rename: instant at any tree size, so don't
        // walk the whole tree first just to size a progress bar nobody needs.
        // Cross-volume moves and copies still scan, for honest remaining counts.
        let destDevice = FileService.statInfo(targetRoot)?.device
        let needsScan = !move || jobs.contains { job in
            guard let device = FileService.statInfo(job.resolved)?.device, let destDevice else { return true }
            return device != destDevice
        }
        let totals: [RootTotals]
        if needsScan {
            totals = jobs.map { scan($0.resolved, tracker: tracker) }
            tracker.setTotals(items: totals.reduce(0) { $0 + $1.items }, bytes: totals.reduce(0) { $0 + $1.bytes })
        } else {
            totals = jobs.map { _ in RootTotals() }
            tracker.setTotals(items: jobs.count, bytes: 0)
        }

        for (index, job) in jobs.enumerated() {
            if tracker.isCancelled {
                cancelled = true
                remaining.append(job.source)
                continue
            }
            let destinationPath = FileService.uniquePastePath(
                dir: targetRoot,
                sourceName: PathTools.basename(job.resolved),
                sourceIsDirectory: job.isDirectory
            )
            // Every create below is exclusive, so a destination that appears mid-copy is never
            // written to — and only a destination this run made is ever cleaned up.
            let destinationExisted = FileService.exists(destinationPath)
            do {
                if move, try rename(from: job.resolved, to: destinationPath) {
                    tracker.completeRoot(
                        name: PathTools.basename(job.resolved),
                        items: totals[index].items,
                        bytes: totals[index].bytes
                    )
                } else {
                    try copyTree(from: job.resolved, to: destinationPath, tracker: tracker)
                    if move {
                        do {
                            try FileManager.default.removeItem(atPath: job.resolved)
                        } catch {
                            if !destinationExisted { try? FileManager.default.removeItem(atPath: destinationPath) }
                            throw error
                        }
                    }
                }
                created.append(destinationPath)
                completedMoves.append(UndoMove(from: destinationPath, to: job.resolved))
            } catch is Cancelled {
                cancelled = true
                if !destinationExisted { try? FileManager.default.removeItem(atPath: destinationPath) }
                remaining.append(job.source)
            } catch {
                errors.append("\(PathTools.basename(job.source)): \(error.localizedDescription)")
                if !destinationExisted { try? FileManager.default.removeItem(atPath: destinationPath) }
                remaining.append(job.source)
            }
        }

        tracker.emitFinal()

        let result = OpResult(
            ok: errors.isEmpty,
            error: errors.isEmpty ? nil : errors.joined(separator: " · "),
            path: nil,
            paths: created,
            count: created.count
        )
        return TransferOutcome(result: result, remainingSources: remaining, cancelled: cancelled, moves: completedMoves)
    }

    // MARK: - Items

    private struct RootTotals {
        var items = 0
        var bytes: Int64 = 0
    }

    private static func scan(_ root: String, tracker: Tracker) -> RootTotals {
        var totals = RootTotals()
        var stack = [root]
        while let current = stack.popLast() {
            if tracker.isCancelled { break }
            guard let info = FileService.statInfo(current, followSymlinks: false) else { continue }
            totals.items += 1
            if info.isDirectory {
                if let names = try? FileManager.default.contentsOfDirectory(atPath: current) {
                    stack.append(contentsOf: names.map { (current as NSString).appendingPathComponent($0) })
                }
            } else if !info.isSymlink {
                totals.bytes += info.size
            }
        }
        return totals
    }

    /// Returns false when the source and destination are on different volumes, so the caller
    /// falls back to copying the bytes and deleting the source afterwards.
    private static func rename(from source: String, to destination: String) throws -> Bool {
        do {
            try FileManager.default.moveItem(atPath: source, toPath: destination)
            return true
        } catch {
            guard isCrossDevice(error) else { throw error }
            return false
        }
    }

    private static func isCrossDevice(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EXDEV) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EXDEV)
        }
        return false
    }

    private static func copyTree(from source: String, to destination: String, tracker: Tracker) throws {
        if tracker.isCancelled { throw Cancelled() }
        guard let info = FileService.statInfo(source, followSymlinks: false) else {
            throw posixError(ENOENT, path: source)
        }
        let expected: Int64 = info.isDirectory || info.isSymlink ? 0 : info.size
        tracker.beginItem(name: PathTools.basename(source))

        if info.isSymlink {
            try copyWholeItem(from: source, to: destination)
        } else if info.isDirectory {
            try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
            for name in try FileManager.default.contentsOfDirectory(atPath: source) {
                try copyTree(
                    from: (source as NSString).appendingPathComponent(name),
                    to: (destination as NSString).appendingPathComponent(name),
                    tracker: tracker
                )
            }
            try applyMetadata(from: source, to: destination)
        } else if info.size > 0, info.allocated * 2 < info.size {
            // Sparse or compressed: a plain copy keeps the holes, so skip chunked copying.
            try FileManager.default.copyItem(atPath: source, toPath: destination)
            tracker.addBytes(info.size)
        } else {
            try copyData(from: source, to: destination, size: info.size, tracker: tracker)
        }
        tracker.finishItem(expected: expected)
    }

    private static func copyWholeItem(from source: String, to destination: String) throws {
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL)
        let result = copyfile(source, destination, nil, flags)
        guard result == 0 else { throw posixError(errno, path: source) }
    }

    private static func applyMetadata(from source: String, to destination: String) throws {
        let result = copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW_SRC))
        guard result == 0 else { throw posixError(errno, path: destination) }
    }

    private static func copyData(from source: String, to destination: String, size: Int64, tracker: Tracker) throws {
        let input = open(source, O_RDONLY)
        guard input >= 0 else { throw posixError(errno, path: source) }
        defer { close(input) }

        let output = open(destination, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard output >= 0 else { throw posixError(errno, path: destination) }
        var outputOpen = true
        defer { if outputOpen { close(output) } }

        var buffer = [UInt8](repeating: 0, count: Int(min(1 << 20, max(4096, size))))
        while true {
            if tracker.isCancelled { throw Cancelled() }
            let readCount = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw posixError(errno, path: source)
            }
            if readCount == 0 { break }
            var written = 0
            while written < readCount {
                let writtenCount = buffer.withUnsafeBytes {
                    write(output, $0.baseAddress!.advanced(by: written), readCount - written)
                }
                if writtenCount < 0 {
                    if errno == EINTR { continue }
                    throw posixError(errno, path: destination)
                }
                written += writtenCount
            }
            tracker.addBytes(Int64(readCount))
        }
        close(output)
        outputOpen = false
        try applyMetadata(from: source, to: destination)
    }

    private static func posixError(_ code: Int32, path: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSLocalizedDescriptionKey: String(cString: strerror(code)),
                NSFilePathErrorKey: path,
            ]
        )
    }

    // MARK: - Progress

    /// Counts items and bytes for one run. Every method is safe to call from the worker thread;
    /// the UI closure is invoked at most about ten times a second.
    final class Tracker: @unchecked Sendable {
        private let lock = NSLock()
        private let isCancelledClosure: @Sendable () -> Bool
        private let emit: @Sendable (TransferProgress) -> Void
        private var itemsTotal = 0
        private var itemsDone = 0
        private var bytesTotal: Int64 = 0
        private var bytesDone: Int64 = 0
        private var itemStartBytes: Int64 = 0
        private var currentName = ""
        private var preparing = true
        private var lastEmit = Date.distantPast

        init(isCancelled: @escaping @Sendable () -> Bool, emit: @escaping @Sendable (TransferProgress) -> Void) {
            self.isCancelledClosure = isCancelled
            self.emit = emit
        }

        var isCancelled: Bool { isCancelledClosure() }

        func emitPreparing() {
            emitNow()
        }

        func emitFinal() {
            lock.withLock { preparing = false }
            emitNow()
        }

        func setTotals(items: Int, bytes: Int64) {
            lock.withLock {
                itemsTotal = items
                bytesTotal = bytes
                preparing = false
            }
            emitNow()
        }

        func beginItem(name: String) {
            lock.withLock {
                currentName = name
                itemStartBytes = bytesDone
            }
            emitThrottled()
        }

        func addBytes(_ delta: Int64) {
            lock.withLock { bytesDone += delta }
            emitThrottled()
        }

        /// Closes the current item, topping up bytes the copy never reported (a rename, a plain
        /// `copyItem`, or a file that grew while it was being copied).
        func finishItem(expected: Int64) {
            lock.withLock {
                let counted = bytesDone - itemStartBytes
                if expected > counted { bytesDone += expected - counted }
                itemsDone += 1
            }
            emitThrottled()
        }

        func completeRoot(name: String, items: Int, bytes: Int64) {
            lock.withLock {
                currentName = name
                bytesDone += bytes
                itemsDone += items
            }
            emitNow()
        }

        private func emitThrottled() {
            guard Date().timeIntervalSince(lastEmit) >= 0.1 else { return }
            emitNow()
        }

        private func emitNow() {
            let snapshot = lock.withLock {
                TransferProgress(
                    itemsTotal: itemsTotal,
                    itemsDone: itemsDone,
                    bytesTotal: bytesTotal,
                    bytesDone: bytesDone,
                    currentName: currentName,
                    isPreparing: preparing
                )
            }
            lastEmit = Date()
            emit(snapshot)
        }
    }
}
