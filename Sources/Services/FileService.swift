import AppKit
import Foundation
import UniformTypeIdentifiers

struct PasteOutcome: Sendable {
    var result: OpResult
    var remainingSources: [String]
}

enum FileService {
    // MARK: - Trash restore origins

    private static let restoreOriginsLock = NSLock()
    private nonisolated(unsafe) static var restoreOriginsCache: [String: String]?

    private static func restoreOriginsURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directory = support.appendingPathComponent("Mac Explorer", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("trash-origins.json")
    }

    private static func loadRestoreOrigins() -> [String: String] {
        restoreOriginsLock.lock()
        defer { restoreOriginsLock.unlock() }
        if let cache = restoreOriginsCache { return cache }
        let url = restoreOriginsURL()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            restoreOriginsCache = [:]
            return [:]
        }
        // Drop entries for items that left the Trash outside this app (e.g. emptied in Finder).
        let pruned = decoded.filter { FileManager.default.fileExists(atPath: $0.key) }
        if pruned.count != decoded.count, let encoded = try? JSONEncoder().encode(pruned) {
            try? encoded.write(to: url, options: .atomic)
        }
        restoreOriginsCache = pruned
        return pruned
    }

    private static func saveRestoreOrigins(_ map: [String: String]) {
        restoreOriginsLock.lock()
        restoreOriginsCache = map
        restoreOriginsLock.unlock()
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: restoreOriginsURL(), options: .atomic)
        }
    }

    // MARK: - Stat helpers

    struct StatInfo {
        var isDirectory: Bool
        var size: Int64
        var modified: Date
        var created: Date
        var isSymlink: Bool = false
        var allocated: Int64 = 0
        var linkCount: Int = 1
        var device: Int64 = 0
        var inode: UInt64 = 0
    }

    /// `followSymlinks: false` uses lstat, so a symlink reports itself (isSymlink == true).
    static func statInfo(_ path: String, followSymlinks: Bool = true) -> StatInfo? {
        var info = stat()
        let status: Int32 = path.withCString { cPath in
            if followSymlinks { return stat(cPath, &info) }
            return lstat(cPath, &info)
        }
        guard status == 0 else { return nil }
        let modified = Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        let created = Date(
            timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
        )
        let type = info.st_mode & S_IFMT
        let isDirectory = type == S_IFDIR
        return StatInfo(
            isDirectory: isDirectory,
            size: isDirectory ? 0 : Int64(info.st_size),
            modified: modified,
            created: created,
            isSymlink: type == S_IFLNK,
            allocated: Int64(info.st_blocks) * 512,
            linkCount: Int(info.st_nlink),
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino)
        )
    }

    static func isSymlink(_ path: String) -> Bool {
        statInfo(path, followSymlinks: false)?.isSymlink ?? false
    }

    static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    static func isSameFile(_ first: String, _ second: String) -> Bool {
        var a = stat()
        var b = stat()
        let firstStatus = first.withCString { stat($0, &a) }
        let secondStatus = second.withCString { stat($0, &b) }
        guard firstStatus == 0, secondStatus == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    static func entry(name: String, path: String) -> FileEntry? {
        guard let link = statInfo(path, followSymlinks: false) else { return nil }
        return makeEntry(name: name, path: path, link: link)
    }

    /// Builds an entry from an lstat result; only symlinks pay for a second (following) stat.
    static func makeEntry(name: String, path: String, link: StatInfo) -> FileEntry {
        let info = link.isSymlink ? (statInfo(path) ?? link) : link
        return FileEntry(
            name: name,
            path: path,
            isDirectory: info.isDirectory,
            isSymlink: link.isSymlink,
            size: info.size,
            modified: info.modified,
            created: info.created,
            kind: FileKinds.kind(name, isDirectory: info.isDirectory),
            hidden: name.hasPrefix(".")
        )
    }

    // MARK: - Listing

    /// Reads the link itself, even when its target volume isn't mounted.
    static func isVolumeSymlink(_ path: String, volumesRoot: String = "/Volumes") -> Bool {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return false }
        let absolute = target.hasPrefix("/") ? target : (PathTools.dirname(path) as NSString).appendingPathComponent(target)
        let root = (volumesRoot as NSString).standardizingPath
        return (absolute as NSString).standardizingPath.hasPrefix(root + "/")
    }

    private static let listingResourceKeys: [URLResourceKey] = [
        .nameKey,
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
        .contentModificationDateKey,
        .creationDateKey,
    ]
    private static let listingResourceKeySet = Set(listingResourceKeys)

    static func readDirectory(_ target: String, preservingPath: Bool = false) throws -> DirListing {
        // Pinned paths are the user's stable entry points, not the current targets of their symlinks.
        let resolved = preservingPath ? target : URL(fileURLWithPath: target).standardizedFileURL.path
        // Enumerate through the symlink target so Foundation's bulk getattrlistbulk call succeeds,
        // while keeping `resolved` as the reported listing path and entry parent.
        let enumerationURL = preservingPath
            ? URL(fileURLWithPath: resolved).resolvingSymlinksInPath()
            : URL(fileURLWithPath: resolved, isDirectory: true)
        // Fetch metadata in bulk (getattrlistbulk under the hood) so SMB shares avoid N+1 lstat round trips.
        let urls = try FileManager.default.contentsOfDirectory(
            at: enumerationURL,
            includingPropertiesForKeys: listingResourceKeys,
            options: []
        )
        var entries: [FileEntry] = []
        entries.reserveCapacity(urls.count)
        let base = resolved as NSString
        let epoch = Date(timeIntervalSince1970: 0)

        for url in urls {
            let values = try? url.resourceValues(forKeys: listingResourceKeySet)
            let name = values?.name ?? url.lastPathComponent
            let fullPath = base.appendingPathComponent(name)
            let isSymlink = values?.isSymbolicLink ?? false

            let isDirectory: Bool
            let size: Int64
            let modified: Date
            let created: Date

            if isSymlink, let targetInfo = statInfo(fullPath) {
                isDirectory = targetInfo.isDirectory
                size = targetInfo.size
                modified = targetInfo.modified
                created = targetInfo.created
            } else {
                let dirFlag = values?.isDirectory ?? false
                isDirectory = dirFlag
                size = dirFlag ? 0 : Int64(values?.fileSize ?? 0)
                modified = values?.contentModificationDate ?? epoch
                created = values?.creationDate ?? epoch
            }

            entries.append(FileEntry(
                name: name,
                path: fullPath,
                isDirectory: isDirectory,
                isSymlink: isSymlink,
                size: size,
                modified: modified,
                created: created,
                kind: FileKinds.kind(name, isDirectory: isDirectory),
                hidden: name.hasPrefix(".")
            ))
        }

        let parent = resolved == "/" ? nil : PathTools.dirname(resolved)
        return DirListing(path: resolved, parent: parent, entries: entries)
    }

    // MARK: - Search

    /// Filesystem-only search (no Spotlight); see `SearchService` for the indexed search.
    static func search(
        root: String,
        query: String,
        showHidden: Bool,
        limit: Int = 250
    ) -> SearchResponse {
        SearchService.search(root: root, query: query, showHidden: showHidden, limit: limit, useIndex: false)
    }

    static func gallery(root: String, limit: Int = 160) -> GalleryResponse {
        let start = URL(fileURLWithPath: root).standardizedFileURL.path
        let deadline = Date().addingTimeInterval(6)
        var queue: [(path: String, depth: Int)] = [(start, 0)]
        var head = 0
        var images: [FileEntry] = []
        var truncated = false

        scan: while head < queue.count, images.count < limit {
            if Task.isCancelled || Date() > deadline {
                truncated = true
                break
            }
            let current = queue[head]
            head += 1
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current.path) else { continue }
            for (offset, name) in names.enumerated() {
                if offset & 63 == 63, Task.isCancelled || Date() > deadline {
                    truncated = true
                    break scan
                }
                if name.hasPrefix(".") { continue }
                let fullPath = (current.path as NSString).appendingPathComponent(name)
                guard let link = statInfo(fullPath, followSymlinks: false) else { continue }
                if link.isDirectory {
                    if current.depth < 6,
                       !FileKinds.searchSkip.contains(name),
                       !FileKinds.isPackageDirectory(name),
                       !FileKinds.isSkippedSystemPath(fullPath) {
                        queue.append((fullPath, current.depth + 1))
                    }
                    continue
                }
                guard FileKinds.kind(name, isDirectory: false) == .image else { continue }
                let entry = makeEntry(name: name, path: fullPath, link: link)
                guard !entry.isDirectory else { continue }
                images.append(entry)
                if images.count >= limit {
                    truncated = true
                    break scan
                }
            }
        }
        if head < queue.count { truncated = true }
        images.sort { $0.modified > $1.modified }
        return GalleryResponse(root: start, entries: images, truncated: truncated)
    }

    // MARK: - Open / reveal / terminal

    static func openPath(_ path: String) -> OpResult {
        let url = URL(fileURLWithPath: path)
        if NSWorkspace.shared.open(url) { return .success(path: path) }
        return .failure("Could not open “\(PathTools.basename(path))”.")
    }

    static func defaultApplication(toOpen path: String) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: URL(fileURLWithPath: path))
    }

    /// The content type whose default app can be changed from this file, or nil when a change
    /// wouldn't reliably apply to it. Requires a filename extension that belongs to the file's
    /// type, which rules out extensionless files (`public.data`, or name-based types like
    /// `Makefile`, where LaunchServices may resolve the per-file handler differently) and generic
    /// types whose default would reassign every unknown file.
    static func defaultAppContentType(forPath path: String) -> UTType? {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty,
              let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
                ?? UTType(filenameExtension: ext),
              ![UTType.item, .data, .content, .text, .directory, .folder, .package].contains(type),
              type.tags[.filenameExtension]?.contains(where: { $0.lowercased() == ext }) == true
        else { return nil }
        return type
    }

    static func defaultApplication(forContentType type: UTType) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: type)
    }

    /// Extensions covered by a default-app change for `type`, most common first (`.jpg, .jpeg, .jpe`).
    static func filenameExtensions(of type: UTType, preferring ext: String) -> [String] {
        var result = [ext.lowercased()]
        for tag in type.tags[.filenameExtension] ?? [] where !result.contains(tag.lowercased()) {
            result.append(tag.lowercased())
        }
        return result
    }

    /// Completes only after macOS applies the change. macOS may first show its own confirmation
    /// prompt (CoreServicesUIAgent), so this can wait on the user; declining it returns a failure
    /// with no message.
    static func setDefaultApplication(at applicationURL: URL, toOpen type: UTType) async -> OpResult {
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpen: type)
            return .success(path: applicationURL.path)
        } catch let error as CocoaError where error.code == .userCancelled {
            return OpResult(ok: false, error: nil, path: nil, paths: nil, count: nil)
        } catch {
            return .failure("Could not change the default app: \(error.localizedDescription)")
        }
    }

    static func applicationName(at url: URL) -> String {
        let info = Bundle(url: url)?.infoDictionary
        return (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    static func applications(toOpen path: String) -> [(name: String, url: URL)] {
        let urls = NSWorkspace.shared.urlsForApplications(toOpen: URL(fileURLWithPath: path))
        var seen = Set<String>()
        var result: [(String, URL)] = []
        for url in urls {
            guard url.pathExtension.lowercased() == "app" else { continue }
            let standardized = url.standardizedFileURL.path
            guard !seen.contains(standardized) else { continue }
            seen.insert(standardized)
            result.append((applicationName(at: url), url))
        }
        return result.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
    }

    static func open(_ path: String, withApplicationAt applicationURL: URL) async -> OpResult {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open(
                [URL(fileURLWithPath: path)],
                withApplicationAt: applicationURL,
                configuration: configuration
            )
            return .success(path: path)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    static func reveal(_ path: String) -> OpResult {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        return .success(path: path)
    }

    static func openTerminal(_ path: String) -> OpResult {
        guard let info = statInfo(path) else { return .failure("This item no longer exists.") }
        let directory = info.isDirectory ? path : PathTools.dirname(path)
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: directory)], withApplicationAt: terminal, configuration: configuration)
        return .success(path: directory)
    }

    // MARK: - Unique names

    static func uniqueNewPath(dir: String, baseName: String, extension ext: String = "") -> String {
        var candidate = (dir as NSString).appendingPathComponent(baseName + ext)
        var counter = 2
        while exists(candidate) {
            candidate = (dir as NSString).appendingPathComponent("\(baseName) (\(counter))\(ext)")
            counter += 1
        }
        return candidate
    }

    static func uniquePastePath(dir: String, sourceName: String, sourceIsDirectory: Bool) -> String {
        let direct = (dir as NSString).appendingPathComponent(sourceName)
        if !exists(direct) { return direct }
        let ext = sourceIsDirectory ? "" : (sourceName as NSString).pathExtension
        let base = ext.isEmpty ? sourceName : String(sourceName.dropLast(ext.count + 1))
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = (dir as NSString).appendingPathComponent("\(base) - Copy\(suffix)")
        var counter = 2
        while exists(candidate) {
            candidate = (dir as NSString).appendingPathComponent("\(base) - Copy (\(counter))\(suffix)")
            counter += 1
        }
        return candidate
    }

    // MARK: - Create / rename

    static func createFolder(dir: String, name: String? = nil) -> OpResult {
        let target = uniqueNewPath(dir: dir, baseName: (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "New folder" : name!.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
            return .success(path: target)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    static func createTextFile(dir: String, name: String? = nil) -> OpResult {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty
            ? uniqueNewPath(dir: dir, baseName: "New Text Document", extension: ".txt")
            : uniqueNewPath(dir: dir, baseName: trimmed)
        do {
            guard FileManager.default.createFile(atPath: target, contents: Data()) else {
                return .failure("Could not create the file.")
            }
            return .success(path: target)
        }
    }

    static func rename(_ target: String, to newName: String) -> OpResult {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else {
            return .failure("Enter a valid name.")
        }
        guard !trimmed.contains("/"), !trimmed.contains("\0") else {
            return .failure("A name can’t contain a slash.")
        }
        let parent = PathTools.dirname(target)
        let destination = (parent as NSString).appendingPathComponent(trimmed)
        if destination == target { return .success(path: target) }
        let caseOnlyChange = destination.lowercased() == target.lowercased()
        if exists(destination), !isSameFile(target, destination) {
            return .failure("There is already a file with the same name in this location.")
        }
        do {
            if caseOnlyChange {
                let temp = (parent as NSString).appendingPathComponent(".macexplorer-rename-\(UUID().uuidString)")
                try FileManager.default.moveItem(atPath: target, toPath: temp)
                do {
                    try FileManager.default.moveItem(atPath: temp, toPath: destination)
                } catch {
                    try? FileManager.default.moveItem(atPath: temp, toPath: target)
                    throw error
                }
            } else {
                try FileManager.default.moveItem(atPath: target, toPath: destination)
            }
            return .success(path: destination)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: - Trash / delete

    static func partitionDeleteTargets(_ paths: [String]) -> (trash: [String], permanent: [String]) {
        var trash: [String] = []
        var permanent: [String] = []
        var networkByParent: [URL: Bool] = [:]
        for path in paths {
            // The parent determines where the directory entry lives, even for a symlink.
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            let isNetwork = networkByParent[parent] ?? (
                (try? parent.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
            )
            networkByParent[parent] = isNetwork
            if isNetwork {
                permanent.append(path)
            } else {
                trash.append(path)
            }
        }
        return (trash, permanent)
    }

    struct TrashReceipt: Sendable {
        var result: OpResult
        var items: [DeletedItem]
    }

    static func trash(_ targets: [String]) -> OpResult {
        trashWithReceipt(targets).result
    }

    static func trashWithReceipt(_ targets: [String]) -> TrashReceipt {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var count = 0
        var errors: [String] = []
        var deleted: [DeletedItem] = []
        var origins = loadRestoreOrigins()
        for target in targets {
            let resolved = URL(fileURLWithPath: target).standardizedFileURL.path
            let components = resolved.split(separator: "/")
            if resolved == "/" || resolved == home || components.count < 2 {
                errors.append("\(PathTools.basename(target)): refusing to move this location to the Trash")
                continue
            }
            do {
                var resulting: NSURL?
                try FileManager.default.trashItem(at: URL(fileURLWithPath: target), resultingItemURL: &resulting)
                let destination = resulting?.path ?? (home + "/.Trash/" + PathTools.basename(resolved))
                origins[destination] = PathTools.dirname(resolved)
                deleted.append(
                    DeletedItem(
                        trashPath: destination,
                        originDir: PathTools.dirname(resolved),
                        name: PathTools.basename(resolved),
                        date: Date()
                    )
                )
                count += 1
            } catch {
                errors.append("\(PathTools.basename(target)): \(error.localizedDescription)")
            }
        }
        if !deleted.isEmpty { saveRestoreOrigins(origins) }
        let result = OpResult(
            ok: errors.isEmpty,
            error: errors.isEmpty ? nil : errors.joined(separator: " · "),
            path: nil,
            paths: deleted.map(\.trashPath),
            count: count
        )
        return TrashReceipt(result: result, items: deleted)
    }

    static func remove(_ targets: [String]) -> OpResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var count = 0
        var errors: [String] = []
        for target in targets {
            let url = URL(fileURLWithPath: target).standardizedFileURL
            let resolved = url.path
            let components = resolved.split(separator: "/")
            let isVolume = (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true
            if resolved == "/" || resolved == home || components.count < 2 || isVolume {
                errors.append("\(PathTools.basename(target)): refusing to permanently delete this location")
                continue
            }
            do {
                try FileManager.default.removeItem(atPath: resolved)
                count += 1
            } catch {
                errors.append("\(PathTools.basename(target)): \(error.localizedDescription)")
            }
        }
        return OpResult(ok: errors.isEmpty, error: errors.isEmpty ? nil : errors.joined(separator: " · "),
                        path: nil, paths: nil, count: count)
    }

    // MARK: - Copy / move

    private static func isCrossDevice(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EXDEV) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EXDEV)
        }
        return false
    }

    private static func copyItem(from source: String, to destination: String) throws {
        try FileManager.default.copyItem(atPath: source, toPath: destination)
    }

    private static func moveItem(from source: String, to destination: String) throws {
        do {
            try FileManager.default.moveItem(atPath: source, toPath: destination)
        } catch {
            guard isCrossDevice(error) else { throw error }
            try copyItem(from: source, to: destination)
            do {
                try FileManager.default.removeItem(atPath: source)
            } catch {
                try? FileManager.default.removeItem(atPath: destination)
                throw error
            }
        }
    }

    struct PastePlan: Sendable {
        var sources: [String]
        var cut: Bool
        var cutOperation: UUID?
        var pasteboardGeneration: Int?
    }

    static func paste(plan: PastePlan, into dir: String) -> PasteOutcome {
        let outcome = TransferService.run(mode: .paste, sources: plan.sources, into: dir, move: plan.cut)
        return PasteOutcome(result: outcome.result, remainingSources: outcome.remainingSources)
    }

    static func transfer(_ sources: [String], to destination: String, copy: Bool) -> OpResult {
        TransferService.run(mode: .drop, sources: sources, into: destination, move: !copy).result
    }

    // MARK: - Properties

    private struct FolderTotals {
        var size: Int64 = 0
        var allocated: Int64 = 0
        var files = 0
        var folders = 0
        var truncated = false
    }

    private static func folderTotals(_ target: String) -> FolderTotals {
        let deadline = Date().addingTimeInterval(2.5)
        let maxItems = 20_000
        var stack = [target]
        var totals = FolderTotals()
        var inspected = 0
        var seenHardLinks = Set<String>()

        walk: while let current = stack.popLast() {
            if Task.isCancelled || Date() >= deadline || inspected >= maxItems {
                totals.truncated = true
                break
            }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: current) else { continue }
            for name in names {
                inspected += 1
                if Task.isCancelled || Date() >= deadline || inspected >= maxItems {
                    totals.truncated = true
                    break walk
                }
                let fullPath = (current as NSString).appendingPathComponent(name)
                guard let info = statInfo(fullPath, followSymlinks: false), !info.isSymlink else { continue }
                if info.isDirectory {
                    totals.folders += 1
                    stack.append(fullPath)
                } else {
                    totals.files += 1
                    if info.linkCount > 1 {
                        let key = "\(info.device):\(info.inode)"
                        if !seenHardLinks.insert(key).inserted { continue }
                    }
                    totals.size += info.size
                    totals.allocated += info.allocated
                }
            }
        }
        if !stack.isEmpty { totals.truncated = true }
        return totals
    }

    static func properties(_ targets: [String]) -> PropertiesResult {
        let empty = PropertiesResult(
            ok: false, error: "No selection.", name: "", type: "", location: "", size: 0, sizeOnDisk: 0,
            files: 0, folders: 0, created: Date(timeIntervalSince1970: 0), modified: Date(timeIntervalSince1970: 0),
            isDirectory: false, isSymlink: false, path: "", multiple: false
        )
        guard !targets.isEmpty else { return empty }

        let multiple = targets.count > 1
        var totalSize: Int64 = 0
        var totalAllocated: Int64 = 0
        var truncated = false
        var files = 0
        var folders = 0
        var created = Date.distantFuture
        var modified = Date(timeIntervalSince1970: 0)
        var hasDirectory = false
        var hasSymlink = false

        for target in targets {
            if Task.isCancelled { return empty }
            let link = statInfo(target, followSymlinks: false)
            let followed = link?.isSymlink == true ? statInfo(target) : link
            guard let info = followed else {
                var failure = empty
                failure.error = "This item no longer exists."
                failure.path = target
                failure.multiple = multiple
                return failure
            }
            hasDirectory = hasDirectory || info.isDirectory
            hasSymlink = hasSymlink || (link?.isSymlink ?? false)
            if !info.isDirectory { totalAllocated += info.allocated }
            created = min(created, info.created)
            modified = max(modified, info.modified)
            if info.isDirectory {
                let totals = folderTotals(target)
                totalSize += totals.size
                totalAllocated += totals.allocated
                truncated = truncated || totals.truncated
                files += totals.files
                folders += totals.folders + 1
            } else {
                totalSize += info.size
                files += 1
            }
        }

        if multiple {
            let parents = Set(targets.map { PathTools.dirname($0) })
            return PropertiesResult(
                ok: true, error: nil, name: "\(targets.count) items", type: "Multiple items",
                location: parents.count == 1 ? parents.first! : "Multiple locations",
                size: totalSize, sizeOnDisk: totalAllocated, files: files, folders: folders,
                created: created == .distantFuture ? Date(timeIntervalSince1970: 0) : created,
                modified: modified, isDirectory: hasDirectory, isSymlink: hasSymlink,
                path: targets[0], multiple: true, truncated: truncated
            )
        }

        let target = targets[0]
        let name = PathTools.basename(target)
        return PropertiesResult(
            ok: true, error: nil, name: name.isEmpty ? target : name,
            type: FileKinds.typeLabel(name, hasDirectory), location: PathTools.dirname(target),
            size: totalSize, sizeOnDisk: totalAllocated, files: files, folders: hasDirectory ? folders : 0,
            created: created == .distantFuture ? Date(timeIntervalSince1970: 0) : created,
            modified: modified, isDirectory: hasDirectory, isSymlink: hasSymlink,
            path: target, multiple: false, truncated: truncated
        )
    }

    // MARK: - System info

    private static func volumeInfo(path: String, name: String) -> Volume? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path) else { return nil }
        let total = (attributes[.systemSize] as? NSNumber)?.int64Value ?? 0
        let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        return Volume(name: name, path: path, total: total, free: free)
    }

    private static func localHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        if gethostname(&buffer, buffer.count) == 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        return "localhost"
    }

    static func systemInfo() -> SystemInfo {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates: [SpecialFolder] = [
            SpecialFolder(key: "desktop", label: "Desktop", path: home + "/Desktop"),
            SpecialFolder(key: "downloads", label: "Downloads", path: home + "/Downloads"),
            SpecialFolder(key: "documents", label: "Documents", path: home + "/Documents"),
            SpecialFolder(key: "pictures", label: "Pictures", path: home + "/Pictures"),
            SpecialFolder(key: "music", label: "Music", path: home + "/Music"),
            SpecialFolder(key: "videos", label: "Movies", path: home + "/Movies"),
            SpecialFolder(key: "applications", label: "Applications", path: "/Applications"),
            SpecialFolder(key: "trash", label: "Trash", path: home + "/.Trash"),
        ]

        return SystemInfo(
            home: home,
            username: NSUserName(),
            hostname: localHostName(),
            trashPath: home + "/.Trash",
            specialFolders: candidates.filter { exists($0.path) },
            volumes: volumeList()
        )
    }

    static func volumeList() -> [Volume] {
        var volumes: [Volume] = []
        let rootName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Macintosh HD"
        if let root = volumeInfo(path: "/", name: rootName) { volumes.append(root) }

        if let names = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes") {
            for name in names.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                if name.hasPrefix(".") { continue }
                let volumePath = "/Volumes/" + name
                guard let info = statInfo(volumePath), info.isDirectory else { continue }
                let resolved = URL(fileURLWithPath: volumePath).resolvingSymlinksInPath().path
                if resolved == "/" { continue }
                if let volume = volumeInfo(path: volumePath, name: name) { volumes.append(volume) }
            }
        }
        return volumes.filter { $0.name.caseInsensitiveCompare("Recovery") != .orderedSame }
    }

    static func isEjectableVolume(path: String) -> Bool {
        guard path != "/" else { return false }
        var unmountable: ObjCBool = false
        if NSWorkspace.shared.getFileSystemInfo(
            forPath: path,
            isRemovable: nil,
            isWritable: nil,
            isUnmountable: &unmountable,
            description: nil,
            type: nil
        ) {
            return unmountable.boolValue
        }
        return path.hasPrefix("/Volumes/")
    }

    static func ejectVolume(at path: String) -> OpResult {
        guard path != "/" else { return .failure("The startup disk can’t be ejected.") }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path))
            return .success(path: path)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: - Trash restore / empty

    static func restoreItems(_ targets: [String]) -> OpResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var count = 0
        var errors: [String] = []
        var origins = loadRestoreOrigins()
        for target in targets {
            let resolved = URL(fileURLWithPath: target).standardizedFileURL.path
            guard FileService.exists(resolved) else {
                errors.append("\(PathTools.basename(target)): no longer exists")
                continue
            }
            let origin = origins[resolved] ?? home
            let destinationParent = (origin.isEmpty || origin == (home + "/.Trash")) ? home : origin
            guard let info = statInfo(destinationParent), info.isDirectory else {
                errors.append("\(PathTools.basename(target)): original location unavailable")
                continue
            }
            let isDirectory = statInfo(resolved)?.isDirectory ?? false
            let destination = uniquePastePath(dir: destinationParent, sourceName: PathTools.basename(resolved), sourceIsDirectory: isDirectory)
            do {
                try moveItem(from: resolved, to: destination)
                origins.removeValue(forKey: resolved)
                count += 1
            } catch {
                errors.append("\(PathTools.basename(target)): \(error.localizedDescription)")
            }
        }
        saveRestoreOrigins(origins)
        return OpResult(ok: errors.isEmpty, error: errors.isEmpty ? nil : errors.joined(separator: " · "),
                        path: nil, paths: nil, count: count)
    }

    static func emptyTrashBin(at trashPath: String? = nil) -> OpResult {
        let path = trashPath ?? (FileManager.default.homeDirectoryForCurrentUser.path + "/.Trash")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return .failure("Could not read the Trash.")
        }
        var count = 0
        var errors: [String] = []
        var origins = loadRestoreOrigins()
        for name in names {
            let target = (path as NSString).appendingPathComponent(name)
            do {
                try FileManager.default.removeItem(atPath: target)
                origins.removeValue(forKey: target)
                count += 1
            } catch {
                errors.append("\(name): \(error.localizedDescription)")
            }
        }
        saveRestoreOrigins(origins)
        return OpResult(ok: errors.isEmpty, error: errors.isEmpty ? nil : errors.joined(separator: " · "),
                        path: nil, paths: nil, count: count)
    }

    // MARK: - Compress

    private static func commonAncestor(_ paths: [String]) -> String {
        var common = paths[0].split(separator: "/").map(String.init)
        for path in paths.dropFirst() {
            let parts = path.split(separator: "/").map(String.init)
            var count = 0
            while count < min(common.count, parts.count), common[count] == parts[count] { count += 1 }
            common = Array(common.prefix(count))
        }
        return "/" + common.joined(separator: "/")
    }

    static func compressToArchive(_ sources: [String], destinationParent: String? = nil) -> OpResult {
        let resolvedSources = sources.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard !resolvedSources.isEmpty else { return .failure("Nothing to compress.") }
        let parents = resolvedSources.map { PathTools.dirname($0) }
        let allSameParent = parents.allSatisfy { $0 == parents[0] }
        let parent = destinationParent ?? (allSameParent ? parents[0] : PathTools.dirname(resolvedSources[0]))
        guard let parentInfo = statInfo(parent), parentInfo.isDirectory else {
            return .failure("The destination folder no longer exists.")
        }

        let baseName: String
        if resolvedSources.count == 1 {
            let name = PathTools.basename(resolvedSources[0])
            let ext = (name as NSString).pathExtension
            baseName = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        } else {
            baseName = "Archive"
        }
        let archivePath = uniqueNewPath(dir: parent, baseName: baseName.isEmpty ? "Archive" : baseName, extension: ".zip")

        let canonicalParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().path
        guard !resolvedSources.contains(where: { source in
            let canonicalSource = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
            return canonicalSource == "/" || canonicalParent == canonicalSource || canonicalParent.hasPrefix(canonicalSource + "/")
        }) else {
            return .failure("Choose a destination outside the items being compressed.")
        }
        let stagingDirectory = URL(fileURLWithPath: parent).appendingPathComponent(".MacExplorer-\(UUID().uuidString)")
        let stagedArchive = stagingDirectory.appendingPathComponent("Archive.zip")
        do {
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        let process = Process()
        if resolvedSources.count == 1 {
            // Same as Finder's Compress: keeps extended attributes and resource forks.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", resolvedSources[0], stagedArchive.path]
        } else {
            // Store paths relative to the shared ancestor rather than absolute paths,
            // and keep symlinks as links (-y) instead of following them.
            let base = allSameParent ? parents[0] : commonAncestor(parents)
            // Prefix operands so names beginning with '-' cannot become zip options.
            let relative = resolvedSources.map { path -> String in
                "./" + (base == "/" ? String(path.dropFirst()) : String(path.dropFirst(base.count + 1)))
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = URL(fileURLWithPath: base)
            process.arguments = ["-r", "-y", "-q", "-MM", "-nw", stagedArchive.path] + relative
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return .failure(error.localizedDescription)
        }
        // Read to EOF before waiting so a chatty tool can't block on a full pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(trimmed.isEmpty ? "Could not create the archive." : trimmed)
        }
        do {
            try FileManager.default.moveItem(atPath: stagedArchive.path, toPath: archivePath)
            return .success(path: archivePath)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

}
