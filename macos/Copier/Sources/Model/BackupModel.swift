import CopierCore
import Foundation
import Observation

// MARK: - Review data

/// Why a file is listed, and whether it is ticked by default.
enum FileReason: String, Sendable {
    /// Not found in any check location — ticked by default.
    case new
    /// Already present somewhere — listed, greyed out, unticked.
    case backedUp = "backed up"
    /// Not a media file (sidecars such as `.XML`) — listed, greyed out, unticked.
    case other
}

/// One row of the review file list.
struct ReviewFile: Identifiable, Sendable {
    var file: MediaFile
    var reason: FileReason

    var id: URL { file.url }
}

/// One day group of the review screen.
struct ReviewDay: Identifiable, Sendable {
    var day: Day?
    var files: [ReviewFile]
    /// Files broken into runs taken close together — computed once, never in `body`.
    var clusters: [FileCluster]
    /// `[(photo, 112), (video, 36)]`, for the coloured counts in the header.
    var kindCounts: [(kind: FileKind, count: Int)]

    var id: String { day?.isoString ?? "unknown" }
    /// Files that are ticked when the screen opens.
    var newFiles: [ReviewFile] { files.filter { $0.reason == .new } }

    /// Files already present in a check location.
    let backedUpCount: Int
    /// Non-media files (sidecars and the like).
    let otherCount: Int
    /// Where the backed-up files were found, most files first.
    let places: [BackedUpPlace]

    init(day: Day?, files: [ReviewFile], places: [BackedUpPlace] = []) {
        self.day = day
        self.files = files
        self.places = places
        clusters = TimeClustering.cluster(files)
        kindCounts = TimeClustering.kindCounts(files)
        backedUpCount = files.count { $0.reason == .backedUp }
        otherCount = files.count { $0.reason == .other }
    }

    /// The detail line of a fully backed-up day, with the place most of it was found in.
    var backedUpNote: String {
        guard backedUpCount > 0 else { return "\(otherCount) other file\(otherCount == 1 ? "" : "s")" }
        var note = "All \(backedUpCount) file\(backedUpCount == 1 ? "" : "s") backed up"
        if let place = places.first {
            let folder = place.folder.lastPathComponent
            // A dated check location is its own folder; naming it twice says nothing.
            note += folder == place.location ? " in \(folder)" : " in \(place.location) › \(folder)"
            if places.count > 1 { note += " +\(places.count - 1)" }
        }
        if otherCount > 0 { note += " · \(otherCount) other" }
        return note
    }

    /// Every place with its full path, for the note's tooltip.
    var placesDetail: String {
        places.map { "\($0.location): \($0.folder.path) (\($0.count))" }.joined(separator: "\n")
    }

    /// `82 new · 3 backed up · 1 other`, leaving out what is zero.
    var countsNote: String {
        let newCount = files.count - backedUpCount - otherCount
        var parts: [String] = []
        if newCount > 0 { parts.append("\(newCount) new") }
        if backedUpCount > 0 { parts.append("\(backedUpCount) backed up") }
        if otherCount > 0 { parts.append("\(otherCount) other") }
        return parts.joined(separator: " · ")
    }
}

/// A dated folder in a check location that holds some of a day's files.
struct BackedUpPlace: Hashable, Sendable {
    var location: String
    var folder: URL
    var count: Int

    /// Count each file once per location and dated folder it was found in.
    static func places(of files: [MediaFile], in sources: [SourceResult], names: [String: String]) -> [BackedUpPlace] {
        var counts: [String: [URL: Int]] = [:]
        for source in sources {
            let location = names[source.name] ?? source.name
            for file in files {
                let folders = Set((source.index.folders(for: FileKey(file)) ?? []).map(Matcher.dateLevelFolder))
                for folder in folders { counts[location, default: [:]][folder, default: 0] += 1 }
            }
        }
        return counts
            .flatMap { location, folders in folders.map { BackedUpPlace(location: location, folder: $0.key, count: $0.value) } }
            .sorted { ($0.count, $1.location, $1.folder.path) > ($1.count, $0.location, $0.folder.path) }
    }
}

/// What a folder choice belongs to: a whole day, or one time block of a split day.
struct ShootKey: Hashable, Sendable {
    var day: Day?
    /// Index into ``ReviewDay/clusters``; `nil` for a day that is not split.
    var block: Int?
}

/// A configured check location and whether it answered.
struct LocationStatus: Identifiable, Sendable, Hashable {
    /// Matches ``BackupIndexSource/name`` so a pill can switch its source off.
    var sourceName: String
    /// Short label for the pill.
    var displayName: String
    /// Full path or host — the pill's tooltip.
    var detail: String
    var isNAS: Bool
    /// Only searched when the NAS API failed.
    var isFallback: Bool
    /// `nil` while the check is still running.
    var reachable: Bool?

    var id: String { sourceName }
}

// MARK: - Dependencies

/// Everything the model reaches the outside world through. Injected so the tests can
/// run against temporary folders, a throwaway defaults suite and a fake free-space provider.
struct BackupDependencies: Sendable {
    var volumes: VolumeLister = VolumeLister()
    var settings: SettingsStore = SettingsStore()
    var transfer: any FileTransferring = TransferService()
    var scan: BackupScan = BackupScan()
    var sources: @Sendable (SettingsStore) async -> [any BackupIndexSource] = BackupDependencies.liveSources
    var freeSpace: any FreeSpaceProviding = SystemFreeSpaceProvider()
    var existingFolders: @Sendable (URL) -> [String] = { FolderNaming.existingFolders(at: $0) }
    var eject: @Sendable (URL) throws -> Void = { try VolumeLister.eject($0) }

    /// The name ``SynologySource`` reports, used to tie its pill to its source.
    static let synologySourceName = "Synology API"

    /// The Synology API source (when configured) plus every configured check path.
    static func liveSources(_ settings: SettingsStore) async -> [any BackupIndexSource] {
        var result: [any BackupIndexSource] = []
        if let config = await CredentialResolver.synologyConfig(settings: settings) {
            result.append(
                SynologySource(
                    client: SynologyClient(config: config),
                    folders: config.folders,
                    cacheFile: FolderCache.fileURL(name: "synology-\(config.host)-\(config.port)-\(config.user)")
                )
            )
        }
        result.append(contentsOf: settings.checkPaths.map {
            LocalPathSource($0, cacheFile: FolderCache.fileURL(name: "local\($0.path)"))
        })
        return result
    }
}

// MARK: - Model

/// The state machine behind the SD Backup screen: one phase at a time, one primary action.
@MainActor
@Observable
final class BackupModel {
    /// The screen that is showing.
    enum Phase {
        case waiting
        /// A card is here and was not scanned yet — the user picks the check
        /// locations first, then starts the scan.
        case ready
        case scanning(ScanEvent?)
        case review
        case copying
        case done
        case failed(BackupError)
    }

    // MARK: Phase

    private(set) var phase: Phase = .waiting

    // MARK: Cards

    private(set) var cards: [RemovableVolume] = []
    private(set) var selectedCard: RemovableVolume?

    // MARK: Scan

    private(set) var scan: ScanResult?
    private(set) var days: [ReviewDay] = []
    private(set) var locations: [LocationStatus] = []
    /// Locations the user switched off for the next scan. Deliberately not persisted.
    private(set) var disabledLocationNames: Set<String> = []
    /// Sources that failed during the last scan — shown as a warning banner.
    private(set) var failedSources: [SourceResult] = []

    // MARK: Review state

    private(set) var ticked: Set<URL> = []
    /// `days`, but with the days that hold nothing to back up moved to the end.
    /// Rebuilt when the scan lands and whenever ticks change — never in a view body.
    private(set) var orderedDays: [ReviewDay] = []
    private(set) var backedUpOnlyDayIDs: Set<String> = []
    /// The day the preview shows.
    var selectedDayID: String?
    private(set) var targets: [ShootKey: FolderTarget] = [:]
    /// Days the user split into their time blocks — each block gets its own folder.
    private(set) var splitDayIDs: Set<String> = []
    /// Day → first day of its group. A day listed here uses that day's folder.
    private(set) var joins: [String: String] = [:]
    /// Days that start in the last backup's folder, for the "Continues…" note.
    private(set) var continuedDayIDs: Set<String> = []
    /// Days the user took out of the last backup's folder; a rebuild leaves them out.
    private var separatedDayIDs: Set<String> = []
    private(set) var existingFolderNames: [String] = []
    var cameraSubfolders: Bool = false {
        didSet { if remembersChoices { dependencies.settings.cameraSubfolders = cameraSubfolders } }
    }
    private(set) var destination: URL?
    private(set) var destinationFreeBytes: Int64?
    /// Set when the plan does not fit — blocks the primary action.
    private(set) var shortfall: SpaceShortfall?

    // MARK: Copy state

    private(set) var progress: CopyProgress?
    private(set) var bytesPerSecond: Double = 0
    private(set) var secondsRemaining: TimeInterval?
    private(set) var result: TransferResult?
    private(set) var finishedAt: Date?

    // MARK: Internals

    let dependencies: BackupDependencies
    private let effects: any BackupEffects
    /// `false` keeps a one-off run (the command line) from changing the saved settings.
    private let remembersChoices: Bool
    private var filesByURL: [URL: MediaFile] = [:]
    /// Every listed file that is not backed up yet — what "Select all" ticks.
    private var selectableIDs: Set<URL> = []
    private var work: Task<Void, Never>?
    /// The location probe that is currently running, if any.
    private var locationCheck: Task<Void, Never>?
    /// The check whether the picked folders already use camera subfolders, if any.
    private var cameraCheck: Task<Void, Never>?
    private var speed = SpeedEstimator()

    /// - Parameter destination: where to back up to; the saved choice when `nil`.
    init(
        dependencies: BackupDependencies = BackupDependencies(),
        effects: any BackupEffects = SilentBackupEffects(),
        destination: URL? = nil,
        remembersChoices: Bool = true
    ) {
        self.dependencies = dependencies
        self.effects = effects
        self.remembersChoices = remembersChoices
        cameraSubfolders = dependencies.settings.cameraSubfolders
        self.destination = destination
            ?? dependencies.settings.selectedDestination.map { URL(fileURLWithPath: $0) }
            ?? dependencies.settings.transferDestinations.first.map { URL(fileURLWithPath: $0) }
        locations = Self.configuredLocations(dependencies.settings)
    }

    // MARK: - Derived state

    var isBusy: Bool {
        switch phase {
        case .scanning, .copying: return true
        default: return false
        }
    }

    /// `true` when there is a card to scan and nothing is running.
    var canScan: Bool {
        selectedCard != nil && !isBusy
    }

    var isCopying: Bool {
        if case .copying = phase { return true }
        return false
    }

    /// Stable name of the current phase — used for `onChange` and debug snapshots.
    var phaseName: String {
        switch phase {
        case .waiting: return "waiting"
        case .ready: return "ready"
        case .scanning: return "scanning"
        case .review: return "review"
        case .copying: return "copying"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    /// Every file the user ticked.
    var tickedFiles: [MediaFile] {
        ticked.compactMap { filesByURL[$0] }
    }

    var tickedCount: Int { ticked.count }

    var tickedBytes: Int64 {
        ticked.reduce(0) { $0 + (filesByURL[$1]?.size ?? 0) }
    }

    /// `true` when the card holds nothing new.
    var allBackedUp: Bool {
        guard let scan else { return false }
        return scan.missing.isEmpty && !scan.allFiles.isEmpty
    }

    /// `11 new · 206 backed up`.
    var reviewSubtitle: String {
        guard let scan else { return "" }
        var parts = ["\(scan.missing.count) new"]
        if !scan.backedUp.isEmpty { parts.append("\(scan.backedUp.count) backed up") }
        return parts.joined(separator: " · ")
    }

    func isTicked(_ file: ReviewFile) -> Bool { ticked.contains(file.id) }

    /// `true` when every file that is not backed up yet is ticked.
    var isAllTicked: Bool { !selectableIDs.isEmpty && selectableIDs.isSubset(of: ticked) }

    /// `false` when everything on the card is backed up — nothing for "Select all" to tick.
    var canSelectAll: Bool { !selectableIDs.isEmpty }

    func isTicked(day: ReviewDay) -> Bool {
        day.files.contains { ticked.contains($0.id) }
    }

    /// `true` for a day that holds nothing new and has nothing ticked — it sits in the
    /// "Already backed up" block, collapsed and greyed.
    func isBackedUpOnly(_ day: ReviewDay) -> Bool {
        backedUpOnlyDayIDs.contains(day.id)
    }

    /// Days with something to copy first, fully backed-up days after; newest first in both.
    private func rebuildDayOrder() {
        var active: [ReviewDay] = []
        var settled: [ReviewDay] = []
        var settledIDs: Set<String> = []
        for day in days {
            if day.newFiles.isEmpty, !isTicked(day: day) {
                settled.append(day)
                settledIDs.insert(day.id)
            } else {
                active.append(day)
            }
        }
        orderedDays = active.reversed() + settled.reversed()
        backedUpOnlyDayIDs = settledIDs
    }

    /// The target used for a day or block. A joined day uses its group's first day.
    func target(for key: ShootKey) -> FolderTarget {
        targets[folderKey(for: key)] ?? .new(title: "")
    }

    /// Where a key's folder choice lives: a joined day's choice sits with its group's first day.
    private func folderKey(for key: ShootKey) -> ShootKey {
        guard key.block == nil, let anchor = joins[Self.id(of: key.day)] else { return key }
        return ShootKey(day: day(withID: anchor)?.day)
    }

    /// The day a day's folder takes its date from: the first day of its group.
    func folderDay(for day: ReviewDay) -> Day? {
        guard let anchor = joins[day.id] else { return day.day }
        return self.day(withID: anchor)?.day
    }

    private static func id(of day: Day?) -> String { day?.isoString ?? "unknown" }

    func day(withID id: String) -> ReviewDay? { days.first { $0.id == id } }

    /// The day the preview shows.
    var selectedDay: ReviewDay? { selectedDayID.flatMap(day(withID:)) }

    /// The newest day with something to copy; none when everything is backed up, so the
    /// preview shows that instead of a day's files.
    func selectDefaultDay() {
        selectedDayID = orderedDays.first { !isBackedUpOnly($0) }?.id
    }

    /// The folder a whole day goes into, as it will be named.
    func folderName(for day: ReviewDay) -> String {
        folderName(for: folderDay(for: day), target: target(for: day))
    }

    func target(for day: ReviewDay) -> FolderTarget {
        target(for: ShootKey(day: day.day))
    }

    func isSplit(_ day: ReviewDay) -> Bool { splitDayIDs.contains(day.id) }

    /// A day only offers a split when its files form more than one time block. A day
    /// that shares its folder with other days stays whole.
    func canSplit(_ day: ReviewDay) -> Bool {
        day.clusters.count > 1 && joins[day.id] == nil && !joins.values.contains(day.id)
    }

    /// The keys a day's folder choices live under: one per block when split.
    private func shootKeys(for day: ReviewDay) -> [ShootKey] {
        guard isSplit(day) else { return [ShootKey(day: day.day)] }
        return day.clusters.indices.map { ShootKey(day: day.day, block: $0) }
    }


    /// The plan the primary action would run.
    var plan: TransferPlan {
        guard let destination else { return TransferPlan(folders: [], jobs: []) }
        return TransferPlanner.plan(
            groups: planGroups,
            destination: destination,
            cameraSubfolders: cameraSubfolders,
            dateFormat: dependencies.settings.dateFormat,
            separator: dependencies.settings.folderSeparator
        )
    }

    /// The ticked files per folder choice: one group per day or per block of a split day.
    /// Joined days name their group's first day, so the planner puts them into one folder.
    private var planGroups: [PlanGroup] {
        func tickedFiles(_ files: [ReviewFile]) -> [MediaFile] {
            files.filter { ticked.contains($0.id) }.map(\.file)
        }
        return days.flatMap { day -> [PlanGroup] in
            guard isSplit(day) else {
                return [PlanGroup(day: folderDay(for: day), target: target(for: day), files: tickedFiles(day.files))]
            }
            return day.clusters.enumerated().map { block, cluster in
                PlanGroup(day: day.day, target: target(for: ShootKey(day: day.day, block: block)), files: tickedFiles(cluster.files))
            }
        }
    }

    /// Folder name a target renders to, for display in the field and the picker.
    func folderName(for day: Day?, target: FolderTarget) -> String {
        switch target {
        case let .new(title):
            return FolderNaming.folderName(
                day: day,
                title: title,
                format: dependencies.settings.dateFormat,
                separator: dependencies.settings.folderSeparator
            )
        case let .existing(url):
            return url.lastPathComponent
        }
    }

    /// The fixed `2026.09.18 -` prefix of a new folder; a trailing space would only
    /// add to the field's own gap.
    func datePrefix(for day: Day?) -> String {
        let date = day.map { FolderNaming.formatDate($0, format: dependencies.settings.dateFormat) } ?? "unknown"
        let prefix = date + dependencies.settings.folderSeparator
        return prefix.hasSuffix(" ") ? String(prefix.dropLast()) : prefix
    }

    // MARK: - Cards

    /// Re-read the mounted volumes. Nothing is scanned — a card just becomes available.
    func refreshCards() async {
        let listed = await dependencies.volumes.list()
        let excluded = Self.configuredPaths(dependencies.settings)
        let volumes = await Task.detached {
            listed.filter { Self.isCard($0, excluding: excluded) }
        }.value
        cards = volumes

        if let selected = selectedCard, !volumes.contains(where: { $0.url == selected.url }) {
            // Either unmounted, or it just became a configured location.
            cardDisappeared(selected)
            return
        }
        if selectedCard == nil, let first = volumes.first {
            select(first)
        }
    }

    /// Make a card the active one. Scanning is a deliberate step, so this only opens
    /// the ready screen. Refused during a copy — switching cards would cancel it.
    func select(_ card: RemovableVolume) {
        guard !isCopying else { return }
        guard selectedCard?.url != card.url else { return }
        work?.cancel()
        selectedCard = card
        resetScanState()
        phase = .ready
    }

    /// The active card vanished.
    private func cardDisappeared(_ card: RemovableVolume) {
        work?.cancel()
        work = nil
        selectedCard = nil
        effects.setDockProgress(nil)
        switch phase {
        case .copying, .scanning:
            phase = .failed(.cardRemoved(volume: card.url))
        case .done:
            phase = .waiting
            resetScanState()
        default:
            phase = .waiting
            resetScanState()
        }
        if let next = cards.first(where: { $0.url != card.url }) {
            if case .failed = phase { return }
            select(next)
        }
    }

    /// Paths the user configured as check locations or destinations — a volume holding
    /// one of them is a backup target, never a card to copy from.
    nonisolated static func configuredPaths(_ settings: SettingsStore) -> [String] {
        settings.checkPaths.map(\.path) + settings.transferDestinations
    }

    /// `true` when a mounted volume may be offered as a card.
    ///
    /// Excluded: volumes that contain (or are) a configured check location or
    /// destination, and network shares — an SMB mount of the NAS is not a card.
    nonisolated static func isCard(_ volume: RemovableVolume, excluding configured: [String]) -> Bool {
        let volumeComponents = URL(fileURLWithPath: volume.url.path).standardizedFileURL.pathComponents
        for path in configured {
            let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            guard components.count >= volumeComponents.count else { continue }
            if Array(components.prefix(volumeComponents.count)) == volumeComponents { return false }
        }
        if let isLocal = try? volume.url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal,
           isLocal == false {
            return false
        }
        return true
    }

    /// Entry point for the unmount notification.
    func handleUnmount(_ url: URL?) async {
        if let url { volumeUnmounted(url) }
        await refreshCards()
    }

    /// Called from the unmount notification.
    func volumeUnmounted(_ url: URL) {
        guard let selected = selectedCard, selected.url == url else {
            cards.removeAll { $0.url == url }
            return
        }
        cards.removeAll { $0.url == url }
        cardDisappeared(selected)
    }

    private func resetScanState() {
        scan = nil
        days = []
        orderedDays = []
        backedUpOnlyDayIDs = []
        ticked = []
        selectableIDs = []
        targets = [:]
        splitDayIDs = []
        joins = [:]
        continuedDayIDs = []
        separatedDayIDs = []
        existingFolderNames = []
        failedSources = []
        shortfall = nil
        progress = nil
        result = nil
        finishedAt = nil
        selectedDayID = nil
    }

    // MARK: - Scanning

    /// Scan the selected card. `skipCheck` is the fast scan that skips duplicate detection.
    func startScan(skipCheck: Bool = false) {
        guard let card = selectedCard else { return }
        work?.cancel()
        phase = .scanning(nil)
        shortfall = nil

        let dependencies = self.dependencies
        let destination = self.destination
        let throttle = Throttle<ScanEvent>(interval: 0.1) { [weak self] event in
            guard let self, case .scanning = self.phase else { return }
            self.phase = .scanning(event)
        }

        let disabled = disabledLocationNames
        work = Task.detached { [weak self] in
            let sources = await dependencies.sources(dependencies.settings)
                .filter { !disabled.contains($0.name) }
            do {
                let result = try await dependencies.scan.run(
                    card: card.url,
                    sources: sources,
                    skipCheck: skipCheck,
                    progress: { event in
                        // Always show the last metadata tick, otherwise the counter can
                        // stop short of the total before the review screen appears.
                        let isFinal = event.phase == .metadata && event.total != nil && event.count == event.total
                        throttle.send(event, force: isFinal)
                    }
                )
                let folders = destination.map { dependencies.existingFolders($0) } ?? []
                let free = destination.map { dependencies.freeSpace.freeBytes(at: $0) }
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.scanFinished(result, existingFolders: folders, freeBytes: free)
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.phase = .failed((error as? BackupError) ?? .cancelled)
                }
            }
        }
    }

    private func scanFinished(_ result: ScanResult, existingFolders: [String], freeBytes: Int64?) {
        scan = result
        failedSources = result.sources.filter { !$0.succeeded }
        // A scan is the most accurate reachability check there is — fold it back into
        // the pills so Review shows what actually answered.
        for source in result.sources {
            guard let index = locations.firstIndex(where: { $0.sourceName == source.name }) else { continue }
            locations[index].reachable = source.succeeded
        }
        existingFolderNames = existingFolders
        destinationFreeBytes = freeBytes

        // Enrichment (capture date, camera) only happened for the missing files —
        // fold it back into the full list so every row shows what is known.
        var enriched: [URL: MediaFile] = [:]
        for file in result.missing { enriched[file.url] = file }
        let backedUpURLs = Set(result.backedUp.map(\.url))

        var allFiles: [MediaFile] = []
        allFiles.reserveCapacity(result.allFiles.count)
        for file in result.allFiles {
            allFiles.append(enriched[file.url] ?? file)
        }
        DayGrouping.adoptSidecarDates(&allFiles)
        filesByURL = Dictionary(uniqueKeysWithValues: allFiles.map { ($0.url, $0) })

        let names = Dictionary(locations.map { ($0.sourceName, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        days = DayGrouping.group(allFiles).map { group in
            ReviewDay(
                day: group.day,
                files: group.files.map { file in
                    let reason: FileReason
                    if !file.isMedia {
                        reason = .other
                    } else if backedUpURLs.contains(file.url) {
                        reason = .backedUp
                    } else {
                        reason = .new
                    }
                    return ReviewFile(file: file, reason: reason)
                },
                places: BackedUpPlace.places(
                    of: group.files.filter { backedUpURLs.contains($0.url) },
                    in: result.sources,
                    names: names
                )
            )
        }

        ticked = sinceLastBackupIDs
        selectableIDs = Set(days.flatMap(\.files).filter { $0.reason != .backedUp }.map(\.id))
        // Folders sorted on the card already say how the day splits.
        splitDayIDs = Set(days.filter { canSplit($0) && $0.clusters.contains { $0.title != nil } }.map(\.id))
        rebuildDayOrder()
        selectDefaultDay()
        rebuildTargets()
        autoEnableCameraSubfolders()
        phase = .review
    }

    /// Name each folder after its card folder, or preselect an existing folder per day
    /// when one with the same date exists. New days right after the last backup start in
    /// that backup's folder. A title the user already typed is kept — switching the
    /// destination must not wipe it.
    private func rebuildTargets() {
        let format = dependencies.settings.dateFormat
        let continuation = continuationFolder
        var continued: Set<String> = []
        var next: [ShootKey: FolderTarget] = [:]
        for group in days {
            // Folders named after a card folder belong to that block, not the day's first.
            let claimed = Set(group.clusters.compactMap(\.title).map { folderName(for: group.day, target: .new(title: $0)) })
            let sameDay = existingFolderNames.filter { !claimed.contains($0) }
            for key in shootKeys(for: group) {
                if let typed = targets[key], Self.hasTypedTitle(typed) {
                    next[key] = typed
                } else if let title = cardFolderTitle(for: key, in: group) {
                    let name = folderName(for: key.day, target: .new(title: title))
                    if let destination, existingFolderNames.contains(name) {
                        next[key] = .existing(destination.appending(path: name, directoryHint: .notDirectory))
                    } else {
                        next[key] = .new(title: title)
                    }
                } else if let destination, let day = key.day, (key.block ?? 0) == 0,
                          let match = FolderNaming.preselectedFolder(in: sameDay, for: day, format: format) {
                    // Only the whole day, or the first block of a split one, picks up the same-day folder.
                    next[key] = .existing(destination.appending(path: match, directoryHint: .notDirectory))
                } else if key.block == nil, let continuation, continuation.dayIDs.contains(group.id) {
                    next[key] = .existing(continuation.folder)
                    continued.insert(group.id)
                } else {
                    next[key] = .new(title: "")
                }
            }
        }
        targets = next
        continuedDayIDs = continued
    }

    /// Two days this far apart or closer still count as the same trip.
    static let tripGap = 3

    /// The folder the last backup went to, when it exists at the destination, and the new
    /// days that follow that backup without a gap longer than ``tripGap`` days — including
    /// the day it stopped in, when that day has new files after it.
    private var continuationFolder: (folder: URL, dayIDs: Set<String>)? {
        guard let destination,
              let (index, laterFiles) = lastBackup,
              let name = days[index].places.first?.folder.lastPathComponent,
              existingFolderNames.contains(name)
        else { return nil }
        var previous = days[index].day
        var ids: Set<String> = []
        if !laterFiles.isEmpty, !separatedDayIDs.contains(days[index].id) { ids.insert(days[index].id) }
        for day in days[(index + 1)...] where !day.newFiles.isEmpty {
            guard let current = day.day, let last = previous,
                  Self.daysBetween(last, current) <= Self.tripGap else { break }
            if !separatedDayIDs.contains(day.id) { ids.insert(day.id) }
            previous = current
        }
        guard !ids.isEmpty else { return nil }
        return (destination.appending(path: name, directoryHint: .notDirectory), ids)
    }

    private static func daysBetween(_ from: Day, _ to: Day) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        let start = DateComponents(year: from.year, month: from.month, day: from.day)
        let end = DateComponents(year: to.year, month: to.month, day: to.day)
        return calendar.dateComponents([.day], from: start, to: end).day ?? .max
    }

    /// The card folder a block came from; a whole day only has one when all of it did.
    private func cardFolderTitle(for key: ShootKey, in day: ReviewDay) -> String? {
        guard let block = key.block else {
            return day.clusters.count == 1 ? day.clusters[0].title : nil
        }
        return day.clusters.indices.contains(block) ? day.clusters[block].title : nil
    }

    private static func hasTypedTitle(_ target: FolderTarget) -> Bool {
        if case let .new(title) = target { return !title.isEmpty }
        return false
    }

    private func autoEnableCameraSubfolders() {
        let selected = targets.values.compactMap { target -> URL? in
            if case let .existing(url) = target { return url }
            return nil
        }
        guard !selected.isEmpty else { return }
        let files = tickedFiles
        cameraCheck = Task { [weak self] in
            let auto = await Task.detached {
                FolderNaming.autoCheckCameraSubfolder(files: files, selectedExistingFolders: selected)
            }.value
            if auto { await MainActor.run { self?.cameraSubfolders = true } }
        }
    }

    // MARK: - Ticking

    func setTicked(_ file: ReviewFile, _ isOn: Bool) {
        if isOn {
            ticked.insert(file.id)
        } else {
            ticked.remove(file.id)
        }
        rebuildDayOrder()
        shortfall = nil
    }

    /// Ticking a day on includes the files Copier would pick by default; ticking it
    /// off drops everything from that day.
    func setTicked(day: ReviewDay, _ isOn: Bool) {
        if isOn {
            let candidates = day.newFiles.isEmpty ? day.files : day.newFiles
            for file in candidates { ticked.insert(file.id) }
        } else {
            for file in day.files { ticked.remove(file.id) }
        }
        rebuildDayOrder()
        shortfall = nil
    }

    /// Ticks every file that is not backed up yet, or none.
    func setTickedAll(_ isOn: Bool) {
        ticked = isOn ? selectableIDs : []
        rebuildDayOrder()
        shortfall = nil
    }

    /// `true` once a day on the card has files that are backed up already.
    var hasBackedUpDays: Bool { days.contains { $0.day != nil && $0.backedUpCount > 0 } }

    /// The last day with backed-up files, and its new files taken after the newest
    /// backed-up one: the rest of the day the last backup stopped in.
    private var lastBackup: (index: Int, laterFiles: [ReviewFile])? {
        guard let index = days.lastIndex(where: { $0.day != nil && $0.backedUpCount > 0 }) else { return nil }
        let files = days[index].files
        let cut = files.lastIndex { $0.reason == .backedUp }.map { $0 + 1 } ?? files.endIndex
        return (index, files[cut...].filter { $0.reason == .new })
    }

    /// The new files taken after the newest backed-up file; every new file when nothing
    /// is backed up yet. What a scan ticks first.
    private var sinceLastBackupIDs: Set<URL> {
        guard let lastBackup else { return Set(days.flatMap(\.newFiles).map(\.id)) }
        let later = lastBackup.laterFiles + days[(lastBackup.index + 1)...].flatMap(\.newFiles)
        return Set(later.map(\.id))
    }

    /// `true` when exactly the files since the last backup are ticked.
    var isSinceLastBackupTicked: Bool { !ticked.isEmpty && ticked == sinceLastBackupIDs }

    func tickSinceLastBackup() {
        ticked = sinceLastBackupIDs
        rebuildDayOrder()
        shortfall = nil
    }

    // MARK: - Day groups

    /// Ticked days that share one folder, newest first: days joined into one folder, days
    /// that continue the last backup, or days given the same existing folder.
    var folderGroups: [[ReviewDay]] {
        var byName: [String: [ReviewDay]] = [:]
        var names: [String] = []
        for day in orderedDays where isTicked(day: day) && !isSplit(day) {
            let name = folderName(for: folderDay(for: day), target: target(for: day))
            if byName[name] == nil { names.append(name) }
            byName[name, default: []].append(day)
        }
        return names.compactMap { name in byName[name].flatMap { $0.count > 1 ? $0 : nil } }
    }

    /// The days `day` shares its folder with, itself included; `nil` when it has its own.
    func group(of day: ReviewDay) -> [ReviewDay]? {
        folderGroups.first { $0.contains { $0.id == day.id } }
    }

    /// Ticked, whole days that still have a folder of their own — what "One folder" joins.
    var joinableDays: [ReviewDay] {
        let grouped = Set(folderGroups.flatMap { $0.map(\.id) })
        return orderedDays.filter { isTicked(day: $0) && !isSplit($0) && !grouped.contains($0.id) }
    }

    /// Put `days` into one folder. It takes the first day's date and the first name
    /// given to any of them.
    func join(_ days: [ReviewDay]) {
        guard days.count > 1, let first = days.min(by: { $0.id < $1.id }) else { return }
        let firstKey = ShootKey(day: first.day)
        if !Self.isNamed(target(for: firstKey)),
           let named = days.map({ target(for: $0) }).first(where: Self.isNamed) {
            targets[firstKey] = named
        }
        for day in days where day.id != first.id { joins[day.id] = first.id }
        shortfall = nil
    }

    /// Give every day of `day`'s group its own folder again. Days that continued the last
    /// backup get a new folder and stay out of it on the next rebuild.
    func separate(_ day: ReviewDay) {
        let members = group(of: day) ?? [day]
        let shared = target(for: day)
        for member in members {
            joins[member.id] = nil
            let key = ShootKey(day: member.day)
            if continuedDayIDs.remove(member.id) != nil { separatedDayIDs.insert(member.id) }
            if case .existing = shared, targets[key] == shared { targets[key] = .new(title: "") }
        }
        shortfall = nil
    }

    private static func isNamed(_ target: FolderTarget) -> Bool {
        if case let .new(title) = target { return !title.isEmpty }
        return true
    }

    // MARK: - Folder targets

    func setTitle(_ title: String, for key: ShootKey) {
        setTarget(.new(title: title), for: key)
    }

    func setTitle(_ title: String, for day: ReviewDay) {
        setTitle(title, for: ShootKey(day: day.day))
    }

    func setExistingFolder(_ url: URL?, for key: ShootKey) {
        setTarget(url.map { .existing($0) } ?? .new(title: ""), for: key)
    }

    func setExistingFolder(_ url: URL?, for day: ReviewDay) {
        setExistingFolder(url, for: ShootKey(day: day.day))
    }

    private func setTarget(_ target: FolderTarget, for key: ShootKey) {
        targets[folderKey(for: key)] = target
        shortfall = nil
    }

    /// Give each time block of `day` its own folder. The first block keeps the day's
    /// current choice, the others start as new folders named after their card folder.
    func split(_ day: ReviewDay) {
        guard canSplit(day), !isSplit(day) else { return }
        let whole = ShootKey(day: day.day)
        let current = targets[whole] ?? .new(title: "")
        targets[whole] = nil
        for block in day.clusters.indices {
            targets[ShootKey(day: day.day, block: block)] = block == 0
                ? current
                : .new(title: day.clusters[block].title ?? "")
        }
        splitDayIDs.insert(day.id)
        shortfall = nil
    }

    /// Undo ``split(_:)``: the day goes back to one folder, the first block's choice.
    func merge(_ day: ReviewDay) {
        guard isSplit(day) else { return }
        let first = targets[ShootKey(day: day.day, block: 0)] ?? .new(title: "")
        for block in day.clusters.indices {
            targets[ShootKey(day: day.day, block: block)] = nil
        }
        targets[ShootKey(day: day.day)] = first
        splitDayIDs.remove(day.id)
        shortfall = nil
    }

    /// Existing folders at the destination, same-day matches first.
    func folderChoices(for day: ReviewDay) -> [String] {
        guard let target = day.day else { return existingFolderNames }
        let format = dependencies.settings.dateFormat
        let sameDay = FolderNaming.folders(existingFolderNames, matching: target, format: format)
        let rest = existingFolderNames.filter { !sameDay.contains($0) }.sorted(by: >)
        return sameDay + rest
    }

    func isSameDay(_ name: String, as day: ReviewDay) -> Bool {
        guard let target = day.day else { return false }
        return name.hasPrefix(FolderNaming.formatDate(target, format: dependencies.settings.dateFormat))
    }

    // MARK: - Destination

    func setDestination(_ url: URL) {
        destination = url
        dependencies.settings.selectedDestination = url.path
        var known = dependencies.settings.transferDestinations
        if !known.contains(url.path) {
            known.insert(url.path, at: 0)
            dependencies.settings.transferDestinations = known
        }
        shortfall = nil
        refreshDestinationInfo()
    }

    /// Re-read the destination's folder list and free space off the main actor.
    func refreshDestinationInfo() {
        guard let destination else { return }
        let dependencies = self.dependencies
        Task { [weak self] in
            let folders = await Task.detached { dependencies.existingFolders(destination) }.value
            let free = await Task.detached { dependencies.freeSpace.freeBytes(at: destination) }.value
            await MainActor.run {
                guard let self else { return }
                self.existingFolderNames = folders
                self.destinationFreeBytes = free
                if case .review = self.phase { self.rebuildTargets() }
            }
        }
    }

    // MARK: - Copying

    /// Primary action of the review screen.
    ///
    /// The free-space preflight stats the destination volume, so it runs off the main
    /// actor; the phase only switches once it came back clean.
    func startBackup() {
        guard destination != nil else { return }
        let plan = self.plan
        guard !plan.jobs.isEmpty else { return }

        shortfall = nil
        let transfer = dependencies.transfer
        let jobs = plan.jobs
        work = Task { [weak self] in
            let problem = await Task.detached { transfer.checkFreeSpace(jobs: jobs) }.value
            await MainActor.run {
                guard let self, case .review = self.phase else { return }
                if let problem {
                    self.shortfall = problem
                    return
                }
                self.beginCopy(jobs: jobs, bytesTotal: plan.totalBytes)
            }
        }
    }

    private func beginCopy(jobs: [CopyJob], bytesTotal: Int64) {
        speed = SpeedEstimator()
        bytesPerSecond = 0
        secondsRemaining = nil
        progress = CopyProgress(
            filesDone: 0,
            filesTotal: jobs.count,
            bytesDone: 0,
            bytesTotal: bytesTotal,
            currentFile: "",
            folders: []
        )
        phase = .copying

        let transfer = dependencies.transfer
        let throttle = Throttle<CopyProgress>(interval: 0.1) { [weak self] snapshot in
            self?.copyProgressed(snapshot)
        }

        work = Task { [weak self] in
            let outcome = await transfer.copy(
                jobs: jobs,
                progress: { snapshot in
                    // The snapshot that completes the run must not be throttled away.
                    throttle.send(snapshot, force: snapshot.filesDone == snapshot.filesTotal)
                }
            )
            await MainActor.run { self?.copyFinished(outcome) }
        }
    }

    private func copyProgressed(_ snapshot: CopyProgress) {
        guard case .copying = phase else { return }
        progress = snapshot
        speed.update(bytesDone: snapshot.bytesDone, at: ProcessInfo.processInfo.systemUptime)
        bytesPerSecond = speed.bytesPerSecond
        secondsRemaining = speed.timeRemaining(bytesDone: snapshot.bytesDone, bytesTotal: snapshot.bytesTotal)
        effects.setDockProgress(snapshot.fraction)
    }

    private func copyFinished(_ outcome: TransferResult) {
        guard case .copying = phase else { return }
        work = nil
        result = outcome
        finishedAt = Date()
        effects.setDockProgress(nil)
        if outcome.cancelled {
            phase = .review
            return
        }
        phase = .done
        effects.backupFinished(files: progress?.filesTotal ?? 0, failures: outcome.failures.count)
    }

    /// Wait until the running scan or copy, and everything it started, is done.
    func settle() async {
        var last: Task<Void, Never>?
        // Starting a backup replaces its preflight task with the copy task.
        while let current = work, current != last {
            last = current
            await current.value
        }
        await cameraCheck?.value
    }

    /// Cancel a running scan or copy.
    func cancel() {
        work?.cancel()
        work = nil
        effects.setDockProgress(nil)
        switch phase {
        case .scanning:
            if scan != nil {
                phase = .review
            } else {
                phase = selectedCard == nil ? .waiting : .ready
            }
        case .copying:
            break // the transfer reports back and returns to review
        default:
            break
        }
    }

    // MARK: - Done

    /// Primary action of the done screen.
    func ejectCard() {
        guard let card = selectedCard, !card.isFixture else {
            finish()
            return
        }
        let eject = dependencies.eject
        let url = card.url
        Task { [weak self] in
            try? await Task.detached { try eject(url) }.value
            await MainActor.run { self?.finish() }
        }
    }

    /// Leave the done screen without ejecting.
    func finish() {
        resetScanState()
        selectedCard = nil
        phase = .waiting
        Task { await refreshCards() }
    }

    /// Start over after a failure: back to the ready screen for the same card, so the
    /// check locations can be changed before trying again.
    func retry() {
        if selectedCard != nil {
            resetScanState()
            phase = .ready
        } else {
            phase = .waiting
            Task { await refreshCards() }
        }
    }

    // MARK: - Locations

    /// The configured check locations, in the order the scan searches them.
    static func configuredLocations(_ settings: SettingsStore) -> [LocationStatus] {
        var result: [LocationStatus] = []
        if let host = settings.synologyHost, !host.isEmpty, !settings.synologyFolders.isEmpty {
            result.append(
                LocationStatus(
                    sourceName: BackupDependencies.synologySourceName,
                    displayName: host,
                    detail: "Synology API · " + settings.synologyFolders.joined(separator: ", "),
                    isNAS: true,
                    isFallback: false,
                    reachable: nil
                )
            )
        }
        for path in settings.checkPaths {
            result.append(
                LocationStatus(
                    sourceName: path.label,
                    displayName: path.label,
                    detail: path.path,
                    isNAS: false,
                    isFallback: path.fallbackOnly,
                    reachable: nil
                )
            )
        }
        return result
    }

    /// Switch a location off (or back on) for the next scan. In memory only — this is
    /// a "skip it this time", not a settings change.
    func toggleLocation(_ location: LocationStatus) {
        if disabledLocationNames.contains(location.sourceName) {
            disabledLocationNames.remove(location.sourceName)
        } else {
            disabledLocationNames.insert(location.sourceName)
        }
    }

    func isDisabled(_ location: LocationStatus) -> Bool {
        disabledLocationNames.contains(location.sourceName)
    }

    /// Re-read the configured locations after a settings change.
    func reloadLocations() {
        let configured = Self.configuredLocations(dependencies.settings)
        // Keep what we already know about locations that did not change.
        let known = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.reachable) })
        locations = configured.map { location in
            var updated = location
            updated.reachable = known[location.id] ?? nil
            return updated
        }
    }

    /// Probe every configured location: local paths must exist, the NAS must accept a login.
    ///
    /// Only one probe runs at a time: every screen showing the pill row, plus each
    /// settings change, would otherwise start its own — and each NAS probe resolves
    /// credentials, which can mean a keychain prompt and an `op` call.
    func checkLocations() async {
        if let running = locationCheck {
            await running.value
            return
        }
        let task = Task { await probeLocations() }
        locationCheck = task
        await task.value
        locationCheck = nil
    }

    private func probeLocations() async {
        reloadLocations()
        let settings = dependencies.settings
        var updated = locations
        for (index, location) in locations.enumerated() {
            updated[index].reachable = nil
            locations = updated
            if location.isNAS {
                let reachable = await Task.detached { () -> Bool in
                    // Reaching the NAS is about credentials — shared folders are a
                    // scanning concern, so a missing folder list must not read as offline.
                    let configuration = await CredentialResolver.makeSynologyConfig(
                        settings: settings,
                        requireFolders: false
                    )
                    guard let config = try? configuration.get() else { return false }
                    let client = SynologyClient(config: config)
                    do {
                        try await client.login()
                        await client.logout()
                        return true
                    } catch {
                        return false
                    }
                }.value
                updated[index].reachable = reachable
            } else {
                let path = location.detail
                let exists = await Task.detached { FileManager.default.fileExists(atPath: path) }.value
                updated[index].reachable = exists
            }
            locations = updated
        }
    }
}
