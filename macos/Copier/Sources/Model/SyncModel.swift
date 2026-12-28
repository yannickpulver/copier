import CopierCore
import Foundation
import Observation

/// State of the Folder Sync screen: pick one or more source folders and a target,
/// compare, and copy what is missing.
@MainActor
@Observable
final class SyncModel {
    enum Phase {
        case idle
        case comparing(String)
        case compared
        case copying(done: Int, total: Int, file: String)
        case finished(copied: Int, tagged: Int, failures: [CopyFailure], cancelled: Bool)
    }

    /// A `path`/`size` pair ready to display — already prefixed with the source folder
    /// name when there is more than one source.
    struct SyncRow: Identifiable {
        var id: String { path }
        let path: String
        let size: Int64
        /// A file of that name is already in the target with another size: copying overwrites it.
        var replaces = false

        var name: String { (path as NSString).lastPathComponent }
    }

    /// The rows of one folder in the file list. `id` is the folder path, empty for files
    /// that sit directly in the source folder.
    struct FileGroup: Identifiable {
        let id: String
        let title: String
        let rows: [SyncRow]

        var bytes: Int64 { rows.reduce(0) { $0 + $1.size } }
    }

    /// Everything compare() found for one source, resolved against its own destination.
    struct SourceResult {
        let source: URL
        let destination: URL
        var diff: SyncDiff
        var tagUpdates: [TagUpdate]
        var sourceCount: Int
        var targetCount: Int
    }

    private(set) var phase: Phase = .idle

    /// Not persisted: every launch starts with no sources.
    var sources: [URL] = [] {
        didSet {
            if oldValue != sources { resetResults() }
        }
    }
    var target: URL? {
        didSet {
            if remembersChoices { settings.syncTarget = target?.path }
            if oldValue != target { resetResults() }
        }
    }
    var appendSourceName: Bool {
        didSet {
            if remembersChoices { settings.syncAppendSourceName = appendSourceName }
            if oldValue != appendSourceName { resetResults() }
        }
    }
    /// Copy Finder tags from the source files onto their counterparts in the target.
    var syncFinderTags: Bool = true

    private(set) var results: [SourceResult] = []
    /// The folder groups open in the file list. After a compare a short list opens every
    /// group; a long one starts closed unless it is a single group.
    var expandedGroups: Set<String> = []
    private(set) var errorMessage: String?

    private(set) var bytesPerSecond: Double = 0
    private(set) var secondsRemaining: TimeInterval?
    private(set) var bytesCopied: Int64 = 0
    private(set) var bytesTotal: Int64 = 0
    private var speed = SpeedEstimator()

    private let settings: SettingsStore
    private let log: TransferLog?
    private var work: Task<Void, Never>?
    /// `false` keeps a one-off run (the command line) from changing the saved settings.
    private let remembersChoices: Bool

    init(settings: SettingsStore = SettingsStore(), log: TransferLog? = nil, remembersChoices: Bool = true) {
        self.settings = settings
        self.remembersChoices = remembersChoices
        self.log = log
        target = settings.syncTarget.map { URL(fileURLWithPath: $0) }
        appendSourceName = settings.syncAppendSourceName
    }

    /// The "Back up to" destinations from Settings, offered as quick picks for the target.
    /// Read live so a destination added in Settings shows up without restarting.
    var suggestedTargets: [URL] {
        settings.transferDestinations.map { URL(fileURLWithPath: $0) }
    }

    // MARK: Sources

    /// Add folders, deduping by path and keeping the existing order.
    func addSources(_ urls: [URL]) {
        var updated = sources
        var seen = Set(updated.map(\.path))
        for url in urls where !seen.contains(url.path) {
            updated.append(url)
            seen.insert(url.path)
        }
        sources = updated
    }

    func removeSource(_ url: URL) {
        sources.removeAll { $0.path == url.path }
    }

    private func resetResults() {
        work?.cancel()
        work = nil
        results = []
        expandedGroups = []
        errorMessage = nil
        if case .compared = phase { phase = .idle }
        if isBusy { phase = .idle }
    }

    /// Where one source's files land. With several sources the source's own folder
    /// name is always appended, so they never collide in the target.
    func destination(for source: URL) -> URL? {
        guard let target else { return nil }
        let append = sources.count > 1 || appendSourceName
        return SyncTarget.resolve(source: source, target: target, appendSourceName: append)
    }

    /// Where files actually land for the single-source case — what the Target card
    /// shows. With no source or several sources this is just the raw target.
    var effectiveTarget: URL? {
        guard let target else { return nil }
        guard sources.count == 1, let source = sources.first else { return target }
        return destination(for: source)
    }

    // MARK: Aggregates over `results`

    var sourceCount: Int? {
        results.isEmpty ? nil : results.reduce(0) { $0 + $1.sourceCount }
    }

    var targetCount: Int? {
        results.isEmpty ? nil : results.reduce(0) { $0 + $1.targetCount }
    }

    /// Files that would be copied: missing plus different, across every source.
    var filesToCopy: [SyncFile] {
        results.flatMap { $0.diff.missing + $0.diff.different }
    }

    var bytesToCopy: Int64 {
        filesToCopy.reduce(0) { $0 + $1.size }
    }

    /// Files that do not exist in the target at all.
    var addedCount: Int { results.reduce(0) { $0 + $1.diff.missing.count } }

    /// Files that exist in the target with a different size — these get overwritten.
    var replacedCount: Int { results.reduce(0) { $0 + $1.diff.different.count } }

    /// Source files the target already has with the same name and size.
    var identicalCount: Int { results.reduce(0) { $0 + $1.diff.present.count } }

    var tagUpdates: [TagUpdate] { results.flatMap(\.tagUpdates) }

    /// Rows ready to display, prefixed with the source folder name when there is
    /// more than one source so files from different sources aren't confused.
    var displayFiles: [SyncRow] {
        let prefixes = results.count > 1
        return results.flatMap { result in
            let prefix = prefixes ? "\(result.source.lastPathComponent)/" : ""
            return result.diff.missing.map { SyncRow(path: prefix + $0.relativePath, size: $0.size) }
                + result.diff.different.map { SyncRow(path: prefix + $0.relativePath, size: $0.size, replaces: true) }
        }
    }

    /// Up to this many files, every group starts open.
    static let openListLimit = 50

    /// `displayFiles` grouped by folder, a folder's own files before its subfolders.
    var fileGroups: [FileGroup] {
        Self.groups(displayFiles, topLevelTitle: results.first?.source.lastPathComponent ?? "")
    }

    /// Groups rows by the folder part of their path. Rows without a folder get
    /// `topLevelTitle`: with one source that is the source folder's own name.
    static func groups(_ rows: [SyncRow], topLevelTitle: String) -> [FileGroup] {
        var order: [String] = []
        var byFolder: [String: [SyncRow]] = [:]
        for row in rows {
            let folder = (row.path as NSString).deletingLastPathComponent
            if byFolder[folder] == nil { order.append(folder) }
            byFolder[folder, default: []].append(row)
        }
        return order
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { FileGroup(id: $0, title: $0.isEmpty ? topLevelTitle : $0, rows: byFolder[$0] ?? []) }
    }

    var canCompare: Bool {
        !sources.isEmpty && target != nil && !isBusy
    }

    /// The target may not exist yet — it is created on copy. What must exist is a
    /// writable folder somewhere above it. Otherwise an unmounted NAS share compares as
    /// "0 files" and the copy fails on every file with a permission error from `/Volumes`.
    private func targetProblem(_ target: URL) -> String? {
        let fileManager = FileManager.default
        var existing = target.standardizedFileURL
        while !fileManager.fileExists(atPath: existing.path) {
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            existing = parent
        }
        if target.path.hasPrefix("/Volumes/"), existing.path == "/Volumes" || existing.path == "/" {
            return "The volume for \"\(target.path)\" is not mounted."
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: existing.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "\"\(existing.path)\" is a file, so \"\(target.lastPathComponent)\" cannot be created inside it."
        }
        if !fileManager.isWritableFile(atPath: existing.path) {
            return "No write access to \"\(existing.path)\", so the target folder cannot be created."
        }
        return nil
    }

    var isBusy: Bool {
        switch phase {
        case .comparing, .copying: return true
        default: return false
        }
    }

    /// Comparing/copying step text: plain for one source, "Source 2 of 3" for several.
    private static func stepText(_ label: String, _ index: Int, _ total: Int) -> String {
        total > 1 ? "\(label) \(index + 1) of \(total)" : label
    }

    /// Walk every source against its own destination and diff them.
    func compare() {
        let sourcesSnapshot = sources
        guard !sourcesSnapshot.isEmpty, let target else { return }
        work?.cancel()
        errorMessage = nil
        results = []

        // A rescan can start from `.compared`; without dropping back to idle the cleared
        // results would read as "everything is already in the target".
        if let problem = targetProblem(target) {
            errorMessage = problem
            phase = .idle
            return
        }

        if sourcesSnapshot.count > 1 {
            var seenNames = Set<String>()
            for source in sourcesSnapshot {
                let name = source.lastPathComponent.lowercased()
                if seenNames.contains(name) {
                    errorMessage = "Two source folders are both called \"\(source.lastPathComponent)\". Rename one so they do not sync into the same target folder."
                    phase = .idle
                    return
                }
                seenNames.insert(name)
            }
        }

        let append = sourcesSnapshot.count > 1 || appendSourceName
        let destinations = sourcesSnapshot.map { SyncTarget.resolve(source: $0, target: target, appendSourceName: append) }
        let syncTags = syncFinderTags
        let total = sourcesSnapshot.count
        phase = .comparing(Self.stepText("Source", 0, total))

        let settings = self.settings
        work = Task.detached { [weak self] in
            let nas = await NASTargetReader.connect(settings: settings, destinations: destinations)
            defer { if let nas { Task { await nas.client.logout() } } }
            var collected: [SourceResult] = []
            for index in sourcesSnapshot.indices {
                let source = sourcesSnapshot[index]
                let destination = destinations[index]
                do {
                    await MainActor.run { self?.phase = .comparing(Self.stepText("Source", index, total)) }
                    let sourceFiles = try await FolderSync.walk(source)
                    if Task.isCancelled { return }
                    await MainActor.run { self?.phase = .comparing(Self.stepText("Target", index, total)) }
                    let targetFiles: [SyncFile]
                    if let viaNAS = try await nas?.walk(destination) {
                        targetFiles = viaNAS
                    } else {
                        targetFiles = (try? await FolderSync.walk(destination)) ?? []
                    }
                    let result = FolderSync.diff(source: sourceFiles, destination: targetFiles)

                    var updates: [TagUpdate] = []
                    if syncTags {
                        await MainActor.run { self?.phase = .comparing(Self.stepText("Tags", index, total)) }
                        // Both trees were just walked — read the tags of those files instead
                        // of walking everything a second time. In the target only the
                        // counterparts of tagged source files matter.
                        let sourceTags = FinderTags.read(urls: sourceFiles.map(\.url))
                        let targetTags = FinderTags.read(
                            urls: TagPlanner.destinationsToRead(
                                diff: result,
                                sourceTags: sourceTags,
                                destinationRoot: destination
                            )
                        )
                        updates = TagPlanner.updates(
                            for: result.present,
                            sourceTags: sourceTags,
                            destinationTags: targetTags
                        )
                        updates += TagPlanner.copyUpdates(
                            for: result.missing + result.different,
                            sourceTags: sourceTags,
                            destinationTags: targetTags,
                            destinationRoot: destination
                        )
                    }

                    if Task.isCancelled { return }
                    collected.append(
                        SourceResult(
                            source: source,
                            destination: destination,
                            diff: result,
                            tagUpdates: updates,
                            sourceCount: sourceFiles.count,
                            targetCount: targetFiles.count
                        )
                    )
                } catch {
                    if Task.isCancelled { return }
                    await MainActor.run {
                        self?.errorMessage = error.localizedDescription
                        self?.phase = .idle
                    }
                    return
                }
            }

            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.results = collected
                let groups = self.fileGroups
                let isShort = groups.reduce(0) { $0 + $1.rows.count } <= Self.openListLimit
                self.expandedGroups = groups.count == 1 || isShort ? Set(groups.map(\.id)) : []
                self.phase = .compared
            }
        }
    }

    /// Copy the missing/different files for every source and write the pending tag
    /// updates. Stops at the first source whose copy is cancelled.
    ///
    /// - Parameter replacing: `false` leaves files alone that the target already has with
    ///   another size.
    func copyMissing(replacing: Bool = true) {
        if !replacing {
            for index in results.indices {
                let destination = results[index].destination
                let kept = Set(results[index].diff.different.map { destination.appendingPathComponent($0.relativePath) })
                results[index].diff.different = []
                results[index].tagUpdates.removeAll { kept.contains($0.destinationURL) }
            }
        }
        let allResults = results
        guard !allResults.isEmpty else { return }
        let totalFiles = allResults.reduce(0) { $0 + $1.diff.missing.count + $1.diff.different.count }
        let totalUpdates = allResults.reduce(0) { $0 + $1.tagUpdates.count }
        guard totalFiles > 0 || totalUpdates > 0 else { return }
        // The share may have gone away between compare and copy.
        if let target, let problem = targetProblem(target) {
            errorMessage = problem
            return
        }
        work?.cancel()
        errorMessage = nil
        phase = .copying(done: 0, total: totalFiles, file: "")
        bytesTotal = bytesToCopy
        speed = SpeedEstimator()
        bytesCopied = 0
        bytesPerSecond = 0
        secondsRemaining = nil

        let throttle = Throttle<CopyTick>(interval: 0.1) { [weak self] tick in
            guard let self, case .copying = self.phase else { return }
            self.phase = .copying(done: tick.filesDone, total: tick.filesTotal, file: tick.file)
            self.bytesCopied = tick.bytesDone
            self.speed.update(bytesDone: tick.bytesDone, at: ProcessInfo.processInfo.systemUptime)
            self.bytesPerSecond = self.speed.bytesPerSecond
            self.secondsRemaining = self.speed.timeRemaining(bytesDone: tick.bytesDone, bytesTotal: self.bytesTotal)
        }
        let prefixFailures = allResults.count > 1
        let log = self.log

        work = Task.detached { [weak self] in
            var totalCopied = 0
            var allFailures: [CopyFailure] = []
            var tagged = 0
            var offset = 0
            var bytesOffset: Int64 = 0
            var cancelledOverall = false

            for result in allResults {
                let files = result.diff.missing + result.diff.different
                let baseOffset = offset
                let baseBytesOffset = bytesOffset
                let tracker = CopyTickTracker(filesDone: baseOffset)
                let outcome = await FolderSync.copy(
                    files: files,
                    destinationRoot: result.destination,
                    progress: { done, total, name in
                        let snapshot = tracker.fileProgressed(filesDone: baseOffset + done, name: name)
                        throttle.send(
                            CopyTick(
                                filesDone: snapshot.filesDone,
                                filesTotal: totalFiles,
                                file: snapshot.file,
                                bytesDone: baseBytesOffset + snapshot.bytesDone
                            ),
                            force: done == total
                        )
                    },
                    onBytes: { chunk in
                        let snapshot = tracker.bytesProgressed(chunk)
                        throttle.send(
                            CopyTick(
                                filesDone: snapshot.filesDone,
                                filesTotal: totalFiles,
                                file: snapshot.file,
                                bytesDone: baseBytesOffset + snapshot.bytesDone
                            )
                        )
                    },
                    log: log
                )
                totalCopied += outcome.copied
                if prefixFailures {
                    let prefix = result.source.lastPathComponent
                    allFailures += outcome.failures.map { CopyFailure(file: "\(prefix)/\($0.file)", reason: $0.reason) }
                } else {
                    allFailures += outcome.failures
                }
                offset += files.count
                bytesOffset += files.reduce(0) { $0 + $1.size }
                if outcome.cancelled {
                    cancelledOverall = true
                    break
                }
            }

            if !cancelledOverall {
                writes: for result in allResults {
                    for update in result.tagUpdates {
                        if Task.isCancelled {
                            cancelledOverall = true
                            break writes
                        }
                        if (try? FinderTags.write(update.tags, to: update.destinationURL)) != nil { tagged += 1 }
                    }
                }
            }

            await MainActor.run {
                guard let self else { return }
                self.phase = .finished(
                    copied: totalCopied,
                    tagged: tagged,
                    failures: allFailures,
                    cancelled: cancelledOverall
                )
                self.bytesPerSecond = 0
                self.secondsRemaining = nil
                // A cancelled run left work behind: keep the results so it can be resumed.
                if !cancelledOverall {
                    self.results = []
                }
            }
        }
    }

    /// Wait until the running compare or copy is done.
    func settle() async {
        await work?.value
    }

    func cancel() {
        work?.cancel()
        work = nil
        // A finished-with-cancel phase is set by the copy task itself; only a cancelled
        // comparison drops straight back to idle.
        if case .comparing = phase { phase = results.isEmpty ? .idle : .compared }
    }
}

/// One throttled progress sample for a copy run: file counts (already offset across
/// sources) plus the bytes copied so far (also offset across sources).
private struct CopyTick: Sendable {
    var filesDone: Int
    var filesTotal: Int
    var file: String
    var bytesDone: Int64
}

/// Tracks the running totals for a single source's copy, shared between the per-file
/// `progress` closure and the per-chunk `onBytes` closure — both fire off the main
/// actor, on `TransferService`'s own task, so the shared state needs a lock.
private final class CopyTickTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var filesDone: Int
    private var currentFile = ""
    private var bytesDone: Int64 = 0

    /// `filesDone` starts at the count already finished by earlier sources, so the
    /// first chunks of a later source do not make the counter jump back to zero.
    init(filesDone: Int) {
        self.filesDone = filesDone
    }

    /// A file finished (or failed): advance the file count and name.
    func fileProgressed(filesDone: Int, name: String) -> (filesDone: Int, file: String, bytesDone: Int64) {
        lock.lock()
        defer { lock.unlock() }
        self.filesDone = filesDone
        self.currentFile = name
        return (self.filesDone, self.currentFile, self.bytesDone)
    }

    /// A chunk was written: advance the byte count.
    func bytesProgressed(_ chunk: Int64) -> (filesDone: Int, file: String, bytesDone: Int64) {
        lock.lock()
        defer { lock.unlock() }
        bytesDone += chunk
        return (self.filesDone, self.currentFile, self.bytesDone)
    }
}

/// Reads Folder Sync targets on an SMB mount of the Synology through its API: one
/// request per folder instead of one per file, and unchanged folders from the cache.
/// Copies and tags still go through the mount.
struct NASTargetReader: Sendable {
    let client: SynologyClient
    let cachePrefix: String

    /// A logged-in reader when one of `destinations` is on an SMB mount and the NAS
    /// credentials in Settings work, else `nil`.
    static func connect(settings: SettingsStore, destinations: [URL]) async -> NASTargetReader? {
        guard destinations.contains(where: { FolderSync.nasPath(of: $0) != nil }),
              let config = try? await CredentialResolver.makeSynologyConfig(
                  settings: settings,
                  requireFolders: false
              ).get()
        else { return nil }
        let client = SynologyClient(config: config)
        guard (try? await client.login()) != nil else { return nil }
        return NASTargetReader(client: client, cachePrefix: "sync-synology-\(config.host)-\(config.port)-\(config.user)")
    }

    /// The files under `destination`, or `nil` when it is not a folder on this NAS or the
    /// NAS can't read all of it. The mount is asked then.
    func walk(_ destination: URL) async throws -> [SyncFile]? {
        guard let nasRoot = FolderSync.nasPath(of: destination),
              await FolderSync.sameEntries(nasFolder: nasRoot, localFolder: destination, browser: client)
        else { return nil }
        do {
            return try await FolderSync.walk(
                nasRoot: nasRoot,
                localRoot: destination,
                browser: client,
                cacheFile: FolderCache.fileURL(name: cachePrefix + nasRoot)
            )
        } catch BackupError.sourceUnavailable {
            return nil
        }
    }
}
