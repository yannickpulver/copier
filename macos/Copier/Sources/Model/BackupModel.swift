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
    let day: Day?
    let files: [ReviewFile]
    /// Files broken into runs taken close together — computed once, never in `body`.
    var clusters: [FileCluster]
    /// `[(photo, 112), (video, 36)]`, for the coloured counts in the header.
    var kindCounts: [(kind: FileKind, count: Int)]

    var id: String { day?.isoString ?? "unknown" }
    /// Files that are ticked when the screen opens.
    let newFiles: [ReviewFile]
    /// What the day's picture row picks from: its new photos and videos, or all of them
    /// when nothing is new. A RAW and its JPEG count as one.
    let pictures: [MediaFile]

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
        newFiles = files.filter { $0.reason == .new }
        var seen: Set<String> = []
        pictures = (newFiles.isEmpty ? files : newFiles).map(\.file).filter {
            $0.kind != .other && seen.insert($0.url.deletingPathExtension().path).inserted
        }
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

    /// The one folder everything ticked goes into.
    static let shared = ShootKey(day: nil, block: -1)
}

/// One line of the review list, and one folder when every line gets its own: a day, or a
/// part of a day that was sorted into its own folder on the card.
struct ReviewRow: Identifiable, Sendable {
    var key: ShootKey
    /// The row's files; for a part of a day only that part's.
    var group: ReviewDay
    /// The folder on the card a part of a day came from.
    var cardFolder: String?

    var id: String { group.id + (key.block.map { "#\($0)" } ?? "") }
}

/// What the last backup on this card copied, for the note above the list.
struct FinishedCopy: Sendable, Equatable {
    var files: Int
    var folders: [URL]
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
    /// The review list, newest first: what has something new, and what is all backed up.
    private(set) var rows: [ReviewRow] = []
    private(set) var backedUpRows: [ReviewRow] = []
    /// The row whose photos are showing.
    var openRowID: String?
    /// Put everything ticked into one folder instead of one per row.
    var sharesFolder: Bool = false {
        didSet { if remembersChoices { dependencies.settings.sharesFolder = sharesFolder } }
    }
    /// Names typed, as they stand in the field; they win over ``targets``.
    private var typedNames: [ShootKey: String] = [:]
    private(set) var targets: [ShootKey: FolderTarget] = [:]
    /// Days the user split into their time blocks — each block gets its own folder.
    private(set) var splitDayIDs: Set<String> = []
    /// Days that start in the last backup's folder, for the "Continues…" note.
    private(set) var continuedDayIDs: Set<String> = []
    /// The folder the last backup went to and the new days that follow it, as of the scan.
    private var continuation: (folder: String, dayIDs: Set<String>)?
    /// Set when a backup is done and the card still holds something new.
    private(set) var finishedCopy: FinishedCopy?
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
    /// Every photo and video that is not backed up yet: what a scan and "Select all" tick.
    private var newIDs: Set<URL> = []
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
        sharesFolder = remembersChoices && dependencies.settings.sharesFolder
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
    var allBackedUp: Bool { scan != nil && newIDs.isEmpty && !days.isEmpty }

    /// `11 new · 206 backed up`.
    var reviewSubtitle: String {
        guard scan != nil else { return "" }
        let backedUp = days.reduce(0) { $0 + $1.backedUpCount }
        return "\(Format.count(newIDs.count)) new" + (backedUp > 0 ? " · \(Format.count(backedUp)) backed up" : "")
    }

    func isTicked(_ file: ReviewFile) -> Bool { ticked.contains(file.id) }

    /// `true` when every new photo and video is ticked.
    var isAllTicked: Bool { !newIDs.isEmpty && newIDs.isSubset(of: ticked) }

    /// `true` when ticking the day once more would add nothing.
    func isFullyTicked(day: ReviewDay) -> Bool {
        let newFiles = day.newFiles
        return (newFiles.isEmpty ? day.files : newFiles).allSatisfy { ticked.contains($0.id) }
    }

    /// `false` when everything on the card is backed up — nothing for "Select all" to tick.
    var canSelectAll: Bool { !newIDs.isEmpty }

    func isTicked(day: ReviewDay) -> Bool {
        day.files.contains { ticked.contains($0.id) }
    }

    /// The rows with something ticked, oldest first.
    var tickedRows: [ReviewRow] {
        (rows + backedUpRows).filter { isTicked(day: $0.group) }.sorted { $0.id < $1.id }
    }

    private func rebuildRows() {
        let all = days.reversed().flatMap { day -> [ReviewRow] in
            guard isSplit(day) else { return [ReviewRow(key: ShootKey(day: day.day), group: day)] }
            return day.clusters.enumerated().map { block, cluster in
                ReviewRow(
                    key: ShootKey(day: day.day, block: block),
                    group: ReviewDay(day: day.day, files: cluster.files, places: day.places),
                    cardFolder: cluster.title
                )
            }
        }
        rows = all.filter { !$0.group.newFiles.isEmpty }
        backedUpRows = all.filter { $0.group.newFiles.isEmpty }
        newIDs = Set(days.flatMap(\.newFiles).map(\.id))
    }

    /// The target used for a day, a block or the shared folder: the typed name, otherwise
    /// the suggestion.
    func target(for key: ShootKey) -> FolderTarget {
        typedNames[key].flatMap(target(named:)) ?? targets[key] ?? (key == .shared ? sharedSuggestion : .new(title: ""))
    }

    /// The folder a typed name stands for: one that exists, or a new one. `nil` when the
    /// field holds no name.
    private func target(named typed: String) -> FolderTarget? {
        let settings = dependencies.settings
        let name = FolderNaming.cleanName(typed, format: settings.dateFormat, separator: settings.folderSeparator)
        guard !name.isEmpty else { return nil }
        // Disks don't tell `birds` from `Birds`, so neither does this.
        if let destination, let match = existingFolderNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return .existing(destination.appending(path: match, directoryHint: .notDirectory))
        }
        return .named(name)
    }

    func day(withID id: String) -> ReviewDay? { days.first { $0.id == id } }

    /// The folder a whole day goes into, as it will be named.
    func folderName(for day: ReviewDay) -> String {
        folderName(for: day.day, target: target(for: day))
    }

    func target(for day: ReviewDay) -> FolderTarget {
        target(for: ShootKey(day: day.day))
    }

    func isSplit(_ day: ReviewDay) -> Bool { splitDayIDs.contains(day.id) }

    /// A day only offers a split when its files form more than one time block.
    func canSplit(_ day: ReviewDay) -> Bool { day.clusters.count > 1 }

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

    /// The ticked files per folder choice: all of them together, or one group per day or
    /// per block of a split day.
    private var planGroups: [PlanGroup] {
        func tickedFiles(_ files: [ReviewFile]) -> [MediaFile] {
            files.filter { ticked.contains($0.id) }.map(\.file)
        }
        if sharesFolder {
            let picked = tickedRows
            guard let first = picked.first else { return [] }
            let files = picked.flatMap { tickedFiles($0.group.files) }
            return [PlanGroup(day: first.key.day, target: target(for: .shared), files: files)]
        }
        return days.flatMap { day -> [PlanGroup] in
            guard isSplit(day) else {
                return [PlanGroup(day: day.day, target: target(for: day), files: tickedFiles(day.files))]
            }
            return day.clusters.enumerated().map { block, cluster in
                PlanGroup(day: day.day, target: target(for: ShootKey(day: day.day, block: block)), files: tickedFiles(cluster.files))
            }
        }
    }

    /// Where everything ticked goes: the folder all of it has anyway, otherwise a new one
    /// dated after the first day. A folder only some days belong to is never suggested.
    private var sharedSuggestion: FolderTarget {
        let own = Set(tickedRows.map { target(for: $0.key) })
        guard own.count == 1, let target = own.first else { return .new(title: "") }
        return target
    }

    /// How many folders the ticked files go into.
    var folderCount: Int {
        if sharesFolder { return tickedCount == 0 ? 0 : 1 }
        return Set(tickedRows.map { folderName(for: $0.key.day, target: target(for: $0.key)) }).count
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
        case let .named(name):
            return name
        case let .existing(url):
            return url.lastPathComponent
        }
    }

    /// `2026.09.18 - `: a new folder's name up to where the title goes.
    func newFolderPrefix(for day: Day?) -> String {
        folderName(for: day, target: .new(title: "")) + dependencies.settings.folderSeparator
    }

    // MARK: - Names in the fields

    /// The day a new folder for `key` is dated after.
    func folderDay(for key: ShootKey) -> Day? {
        key == .shared ? tickedRows.first?.key.day : key.day
    }

    /// What the name field for `key` shows.
    func nameText(for key: ShootKey) -> String {
        if let typed = typedNames[key] { return typed }
        let day = folderDay(for: key)
        let target = target(for: key)
        return target == .new(title: "") ? newFolderPrefix(for: day) : folderName(for: day, target: target)
    }

    func setName(_ name: String, for key: ShootKey) {
        // A field also reports its text when it only loses focus; that is not a choice.
        guard name != nameText(for: key) else { return }
        typedNames[key] = name
        shortfall = nil
    }

    /// `true` when the files for `key` are added to a folder that is already there.
    func isExistingFolder(for key: ShootKey) -> Bool {
        if case .existing = target(for: key) { return true }
        return false
    }

    /// `true` when the field for `key` holds a date that still waits for its title.
    func awaitsTitle(for key: ShootKey) -> Bool {
        !isExistingFolder(for: key) && nameText(for: key).hasSuffix(dependencies.settings.folderSeparator)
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
        rows = []
        backedUpRows = []
        ticked = []
        openRowID = nil
        newIDs = []
        targets = [:]
        typedNames = [:]
        splitDayIDs = []
        continuedDayIDs = []
        continuation = nil
        finishedCopy = nil
        existingFolderNames = []
        failedSources = []
        shortfall = nil
        progress = nil
        result = nil
        finishedAt = nil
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

        // Folders sorted on the card already say how the day splits.
        splitDayIDs = Set(days.filter { canSplit($0) && $0.clusters.contains { $0.title != nil } }.map(\.id))
        rebuildRows()
        ticked = newIDs
        finishedCopy = nil
        continuation = findContinuation()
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
        let continuation = continuation.flatMap { existingFolderNames.contains($0.folder) ? $0 : nil }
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
                } else if key.block == nil, let destination, let continuation, continuation.dayIDs.contains(group.id) {
                    next[key] = .existing(destination.appending(path: continuation.folder, directoryHint: .notDirectory))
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

    /// The folder the last backup went to and the new days that follow that backup without
    /// a gap longer than ``tripGap`` days — including the day it stopped in, when that day
    /// has new files after it.
    private func findContinuation() -> (folder: String, dayIDs: Set<String>)? {
        guard let (index, laterFiles) = lastBackup,
              let folder = days[index].places.first?.folder.lastPathComponent
        else { return nil }
        var previous = days[index].day
        var ids: Set<String> = laterFiles.isEmpty ? [] : [days[index].id]
        for day in days[(index + 1)...] where !day.newFiles.isEmpty {
            guard let current = day.day, let last = previous,
                  Self.daysBetween(last, current) <= Self.tripGap else { break }
            ids.insert(day.id)
            previous = current
        }
        return ids.isEmpty ? nil : (folder, ids)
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
        shortfall = nil
    }

    /// Ticks every new photo and video, or none.
    /// - Parameter includingOther: also tick sidecars and other files that are not media.
    func setTickedAll(_ isOn: Bool, includingOther: Bool = false) {
        ticked = isOn ? newIDs : []
        if isOn, includingOther {
            ticked.formUnion(days.flatMap(\.files).filter { $0.reason == .other }.map(\.id))
        }
        shortfall = nil
    }

    /// The last day with backed-up files, and its new files taken after the newest
    /// backed-up one: the rest of the day the last backup stopped in.
    private var lastBackup: (index: Int, laterFiles: [ReviewFile])? {
        guard let index = days.lastIndex(where: { $0.day != nil && $0.backedUpCount > 0 }) else { return nil }
        let files = days[index].files
        let cut = files.lastIndex { $0.reason == .backedUp }.map { $0 + 1 } ?? files.endIndex
        return (index, files[cut...].filter { $0.reason == .new })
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

    func setTarget(_ target: FolderTarget, for key: ShootKey) {
        targets[key] = target
        typedNames[key] = nil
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
        rebuildRows()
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
        rebuildRows()
        shortfall = nil
    }

    /// Existing folders at the destination, those of one of `days` first, then newest first.
    func folderChoices(for days: [Day?]) -> (sameDay: [String], others: [String]) {
        let format = dependencies.settings.dateFormat
        let dates = days.compactMap { $0.map { FolderNaming.formatDate($0, format: format) } }
        let sorted = existingFolderNames.sorted(by: >)
        let sameDay = sorted.filter { name in dates.contains { name.hasPrefix($0) } }
        return (sameDay, sorted.filter { !sameDay.contains($0) })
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
        finishedCopy = nil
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
            await MainActor.run { self?.copyFinished(outcome, jobs: jobs) }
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

    private func copyFinished(_ outcome: TransferResult, jobs: [CopyJob]) {
        guard case .copying = phase else { return }
        work = nil
        result = outcome
        finishedAt = Date()
        effects.setDockProgress(nil)
        if outcome.cancelled {
            phase = .review
            return
        }
        effects.backupFinished(files: progress?.filesTotal ?? 0, failures: outcome.failures.count)
        if outcome.failures.isEmpty {
            markBackedUp(jobs)
            if !newIDs.isEmpty {
                finishedCopy = FinishedCopy(files: jobs.count, folders: outcome.folders)
                phase = .review
                refreshDestinationInfo()
                return
            }
        }
        phase = .done
    }

    /// Turn the files just copied into backed-up ones and clear the choices made for them,
    /// so the list shows what is left.
    private func markBackedUp(_ jobs: [CopyJob]) {
        let folders = Dictionary(jobs.map { ($0.file.url, $0.plannedFolder) }, uniquingKeysWith: { first, _ in first })
        let location = destination?.lastPathComponent ?? ""
        days = days.map { day in
            let copied = Dictionary(grouping: day.files.compactMap { folders[$0.id] }, by: \.self).mapValues(\.count)
            guard !copied.isEmpty else { return day }
            let places = copied.map { BackedUpPlace(location: location, folder: $0.key, count: $0.value) }
            return ReviewDay(
                day: day.day,
                files: day.files.map { ReviewFile(file: $0.file, reason: folders[$0.id] == nil ? $0.reason : .backedUp) },
                places: places.sorted { $0.count > $1.count } + day.places
            )
        }
        // What is left was left out on purpose.
        ticked = []
        typedNames = [:]
        targets[.shared] = nil
        openRowID = nil
        rebuildRows()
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
