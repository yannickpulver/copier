import Foundation

/// A subfolder together with its modification date (`nil` when it could not be read).
public struct Subfolder: Sendable, Hashable {
    public var path: String
    public var modified: Date?

    public init(path: String, modified: Date?) {
        self.path = path
        self.modified = modified
    }
}

/// Everything directly inside one folder.
public struct FolderListing: Sendable {
    public var files: [FileKey]
    public var subfolders: [Subfolder]

    public init(files: [FileKey], subfolders: [Subfolder]) {
        self.files = files
        self.subfolders = subfolders
    }
}

/// How a walk reads one location: the file system or the Synology API.
public protocol FolderBrowser: Sendable {
    /// The files and subfolders directly in `folder`. Throws when the folder can't be read.
    func list(_ folder: String) async throws -> FolderListing
    /// The subfolders of a folder that has not changed since it was cached, with fresh dates.
    /// `cached` are the subfolder paths from the cache.
    func subfolders(of folder: String, cached: [String]) async throws -> [Subfolder]
}

/// What a walk remembers about one folder.
public struct CachedFolder: Sendable, Codable, Equatable {
    public var modified: Date
    public var files: [FileKey]
    public var subfolders: [String]

    public init(modified: Date, files: [FileKey], subfolders: [String]) {
        self.modified = modified
        self.files = files
        self.subfolders = subfolders
    }
}

/// The cache of one source, stored as JSON. A folder's own modification date changes
/// whenever a file or subfolder directly in it is added, removed or renamed, so an
/// unchanged date means the cached files are still right.
public struct FolderCache: Sendable, Codable, Equatable {
    public var folders: [String: CachedFolder] = [:]

    public init(folders: [String: CachedFolder] = [:]) {
        self.folders = folders
    }

    /// The cache at `url`, or an empty one when it is missing or unreadable.
    public static func load(from url: URL) -> FolderCache {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(FolderCache.self, from: data)
        else { return FolderCache() }
        return cache
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// `~/Library/Application Support/Copier/FolderCache/<name>.json`, with `name`
    /// reduced to characters that are safe in a file name.
    public static func fileURL(name: String) -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." ? $0 : "_" })
        return support
            .appendingPathComponent("Copier/FolderCache", isDirectory: true)
            .appendingPathComponent("\(safe).json")
    }
}

/// Indexes a location by walking it newest-first, several folders at a time. Folders whose
/// modification date matches the cache are not read again, only their subfolders' dates
/// are refreshed. An unchanged folder without subfolders costs nothing.
public enum FolderWalk {
    /// Folders read at the same time. Each one is a network round trip on a NAS.
    public static let concurrency = 8

    /// - Parameters:
    ///   - roots: the folders to walk. They are always read, never taken from the cache.
    ///   - targetKeys: the walk stops early once every key has been found.
    ///   - notBefore: subfolders named for a day or year before this date are skipped
    ///     (see ``Matcher/folderDay(_:)``). Folders without a date are always walked.
    ///   - cacheFile: where the cache is loaded from and saved to; `nil` disables caching.
    public static func index(
        roots: [String],
        browser: any FolderBrowser,
        targetKeys: Set<FileKey>? = nil,
        notBefore: Date? = nil,
        cacheFile: URL? = nil,
        progress: (@Sendable (ScanProgress) -> Void)? = nil
    ) async throws -> LocationIndex {
        let cached = cacheFile.map(FolderCache.load) ?? FolderCache()
        let cutoff = notBefore.map(day)
        var visited = FolderCache()
        var found: [String: FolderListing] = [:]
        var fileCount = 0
        var remaining = targetKeys
        var stoppedEarly = false
        var skipped: Set<String> = []
        var unread: [String] = []

        try await withThrowingTaskGroup(of: (Subfolder, FolderListing?).self) { group in
            var stack = roots.reversed().map { Subfolder(path: $0, modified: nil) }
            var running = 0
            while true {
                if Task.isCancelled { throw BackupError.cancelled }
                while running < concurrency, let folder = stack.popLast() {
                    progress?(ScanProgress(count: fileCount, folder: (folder.path as NSString).lastPathComponent))
                    let known = cached.folders[folder.path]
                    running += 1
                    group.addTask { (folder, await read(folder, known: known, browser: browser)) }
                }
                guard let (folder, listing) = try await group.next() else { break }
                running -= 1
                // A folder that can't be read is skipped and never cached, so it is retried next time.
                guard let listing else {
                    unread.append(folder.path)
                    continue
                }

                if let modified = folder.modified {
                    visited.folders[folder.path] = CachedFolder(
                        modified: modified,
                        files: listing.files,
                        subfolders: listing.subfolders.map(\.path)
                    )
                }

                var walked: [Subfolder] = []
                for subfolder in listing.subfolders {
                    if let cutoff, let day = Matcher.folderDay((subfolder.path as NSString).lastPathComponent), day < cutoff {
                        skipped.insert(subfolder.path)
                    } else {
                        walked.append(subfolder)
                    }
                }
                // Ascending, popLast takes from the end — newest (date-named) folders first.
                walked.sort { $0.path < $1.path }
                found[folder.path] = FolderListing(files: listing.files, subfolders: walked)
                fileCount += listing.files.count

                remaining?.subtract(listing.files)
                if let remaining, remaining.isEmpty {
                    stoppedEarly = true
                    group.cancelAll()
                    break
                }
                stack.append(contentsOf: walked)
            }
        }
        if Task.isCancelled { throw BackupError.cancelled }

        if let cacheFile {
            // A full walk saw every folder that still exists, except inside skipped
            // folders; an early stop keeps the rest.
            var cache = visited
            for (path, entry) in cached.folders where cache.folders[path] == nil {
                if stoppedEarly || isInside(path, skipped) { cache.folders[path] = entry }
            }
            if cache != cached { try? cache.save(to: cacheFile) }
        }
        var index = index(of: found, roots: roots)
        // With every file found, the rest does not matter.
        if !stoppedEarly {
            index.unreadFolders = unread.map(FolderSync.mountName).sorted()
            index.unreadRoots = unread.filter(roots.contains).map(FolderSync.mountName).sorted()
        }
        return index
    }

    /// The content of one folder, from the cache when its date did not change.
    /// `nil` when it can't be read, after a second try: a NAS under load may drop a request.
    private static func read(_ folder: Subfolder, known: CachedFolder?, browser: any FolderBrowser) async -> FolderListing? {
        if let known, folder.modified == known.modified {
            if known.subfolders.isEmpty { return FolderListing(files: known.files, subfolders: []) }
            if let subfolders = try? await browser.subfolders(of: folder.path, cached: known.subfolders) {
                return FolderListing(files: known.files, subfolders: subfolders.filter(isWalked))
            }
        }
        for _ in 0..<2 where !Task.isCancelled {
            if let listing = try? await browser.list(folder.path) {
                return FolderListing(
                    files: listing.files.filter { !Matcher.isIgnored(directoryName: $0.name) },
                    subfolders: listing.subfolders.filter(isWalked)
                )
            }
        }
        return nil
    }

    private static func isWalked(_ folder: Subfolder) -> Bool {
        !Matcher.isIgnored(directoryName: (folder.path as NSString).lastPathComponent)
    }

    /// Folders finish in any order, so the index is built afterwards, newest folder first:
    /// a file with several copies always reports the same one first. Folders are named as
    /// the Mac shows them, see ``FolderSync/mountName(_:)``.
    private static func index(of found: [String: FolderListing], roots: [String]) -> LocationIndex {
        var index = LocationIndex()
        var stack = Array(roots.reversed())
        while let path = stack.popLast() {
            guard let listing = found[path] else { continue }
            let url = URL(fileURLWithPath: FolderSync.mountName(path), isDirectory: true)
            for key in listing.files { index.add(key, folder: url) }
            stack.append(contentsOf: listing.subfolders.map(\.path))
        }
        return index
    }

    /// `yyyymmdd` of a date in the current calendar, comparable with ``Matcher/folderDay(_:)``.
    private static func day(_ date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    /// `true` when `path` is one of `folders` or lies inside one of them.
    private static func isInside(_ path: String, _ folders: Set<String>) -> Bool {
        guard !folders.isEmpty else { return false }
        var current = path
        while current.count > 1 {
            if folders.contains(current) { return true }
            current = (current as NSString).deletingLastPathComponent
        }
        return false
    }
}
