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
    /// A JPG whose RAW is already present, while such JPGs are left out — unticked.
    case rawBackedUp = "RAW backed up"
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

    /// What ticking the day picks: its new files, else the JPGs that were left out because
    /// their RAW is backed up, else every file.
    let defaultFiles: [ReviewFile]
    /// Files already present in a check location.
    let backedUpCount: Int
    /// JPGs left out because their RAW is already present.
    let rawBackedUpCount: Int
    /// Non-media files (sidecars and the like).
    let otherCount: Int
    /// Where the backed-up files were found, most files first.
    let places: [BackedUpPlace]

    init(day: Day?, files: [ReviewFile], places: [BackedUpPlace] = []) {
        self.day = day
        self.files = files
        self.places = places
        newFiles = files.filter { $0.reason == .new }
        let leftOut = files.filter { $0.reason == .rawBackedUp }
        defaultFiles = !newFiles.isEmpty ? newFiles : !leftOut.isEmpty ? leftOut : files
        var seen: Set<String> = []
        pictures = defaultFiles.map(\.file).filter {
            $0.kind != .other && seen.insert($0.url.deletingPathExtension().path).inserted
        }
        clusters = TimeClustering.cluster(files)
        kindCounts = TimeClustering.kindCounts(files)
        backedUpCount = files.count { $0.reason == .backedUp }
        rawBackedUpCount = leftOut.count
        otherCount = files.count { $0.reason == .other }
    }

    /// The detail line of a fully backed-up day, with the place most of it was found in.
    var backedUpNote: String {
        if rawBackedUpCount > 0 {
            return "\(Format.count(rawBackedUpCount)) JPG\(rawBackedUpCount == 1 ? "" : "s") left out, the RAW is backed up"
        }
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
        var parts: [String] = []
        if !newFiles.isEmpty { parts.append("\(newFiles.count) new") }
        if rawBackedUpCount > 0 { parts.append("\(rawBackedUpCount) with a backed-up RAW") }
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
    /// `NAS` instead of its address.
    var shortName: String { isNAS ? "NAS" : displayName }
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
    /// The review list, newest first: what has something new, what only has JPGs of
    /// backed-up RAWs, and what is all backed up.
    private(set) var rows: [ReviewRow] = []
    private(set) var rawBackedUpRows: [ReviewRow] = []
    private(set) var backedUpRows: [ReviewRow] = []
    /// Days that only hold what a camera writes for itself. Never counted as backed up.
    private(set) var otherRows: [ReviewRow] = []
    /// List the days and their folders while nothing is new, instead of the one-line answer.
    var showsBackedUpDays = false
    /// The row whose photos are showing.
    var openRowID: String?
    /// Put everything ticked into one folder instead of one per row.
    var sharesFolder: Bool = false {
        didSet { if remembersChoices { dependencies.settings.sharesFolder = sharesFolder } }
    }
    /// Treat JPGs as new although their RAW is already backed up.
    var includesJPGsOfRaws: Bool = true {
        didSet {
            guard includesJPGsOfRaws != oldValue else { return }
            if remembersChoices { dependencies.settings.includesJPGsOfRaws = includesJPGsOfRaws }
            applyJPGChoice()
        }
    }
    /// Names typed, as they stand in the field; they win over ``targets``.
    private var typedNames: [ShootKey: String] = [:]
    private(set) var targets: [ShootKey: FolderTarget] = [:]
    /// Folders the user picked; a new suggestion never replaces them.
    private var chosen: Set<ShootKey> = []
    /// Where new folders go that are not created at the selected destination.
    private var newFolderPlaces: [ShootKey: URL] = [:]
    /// Days the user split into their time blocks — each block gets its own folder.
    private(set) var splitDayIDs: Set<String> = []
    /// Days that start in the last backup's folder, for the "Continues…" note.
    private(set) var continuedDayIDs: Set<String> = []
    /// The folder the last backup went to and the new days that follow it, as of the scan.
    private var continuation: (folder: URL, dayIDs: Set<String>)?
    /// Set when a backup is done and the card still holds something new.
    private(set) var finishedCopy: FinishedCopy?
    /// The saved destinations, the selected one first.
    private(set) var destinations: [BackupDestination] = []
    /// A destination that is not mounted, although RAWs of this card lie in its folders.
    private(set) var missedDestinations: [(destination: BackupDestination, days: Int)] = []
    var cameraSubfolders: Bool = false {
        didSet { if remembersChoices { dependencies.settings.cameraSubfolders = cameraSubfolders } }
    }
    /// Where new folders are created.
    private(set) var destination: URL?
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
    /// `false` when one destination was asked for: then everything goes there.
    private let usesAllDestinations: Bool
    private var filesByURL: [URL: MediaFile] = [:]
    /// Every photo and video that is not backed up yet: what a scan and "Select all" tick.
    private var newIDs: Set<URL> = []
    private var work: Task<Void, Never>?
    /// The location probe that is currently running, if any.
    private var locationCheck: Task<Void, Never>?
    /// The check whether the picked folders already use camera subfolders, if any.
    private var cameraCheck: Task<Void, Never>?
    private var speed = SpeedEstimator()

    /// - Parameter destination: where everything goes. When `nil`, new folders go to the saved
    ///   choice, and days that have a folder at another saved destination go there.
    init(
        dependencies: BackupDependencies = BackupDependencies(),
        effects: any BackupEffects = SilentBackupEffects(),
        destination: URL? = nil,
        remembersChoices: Bool = true
    ) {
        self.dependencies = dependencies
        self.effects = effects
        self.remembersChoices = remembersChoices
        usesAllDestinations = destination == nil
        cameraSubfolders = dependencies.settings.cameraSubfolders
        sharesFolder = remembersChoices && dependencies.settings.sharesFolder
        includesJPGsOfRaws = dependencies.settings.includesJPGsOfRaws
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

    /// `true` when a scan found nothing to back up.
    var hasNothingNew: Bool { scan != nil && newIDs.isEmpty }

    /// `11 new · 206 backed up`, or `nothing new`.
    var reviewSubtitle: String {
        guard scan != nil else { return "" }
        if hasNothingNew { return "nothing new" }
        let backedUp = days.reduce(0) { $0 + $1.backedUpCount }
        return "\(Format.count(newIDs.count)) new" + (backedUp > 0 ? " · \(Format.count(backedUp)) backed up" : "")
    }

    func isTicked(_ file: ReviewFile) -> Bool { ticked.contains(file.id) }

    /// `true` when every new photo and video is ticked.
    var isAllTicked: Bool { !newIDs.isEmpty && newIDs.isSubset(of: ticked) }

    /// `true` when ticking the day once more would add nothing.
    func isFullyTicked(day: ReviewDay) -> Bool {
        day.defaultFiles.allSatisfy { ticked.contains($0.id) }
    }

    func isTicked(day: ReviewDay) -> Bool {
        day.files.contains { ticked.contains($0.id) }
    }

    /// The rows with something ticked, oldest first.
    var tickedRows: [ReviewRow] {
        (rows + rawBackedUpRows + backedUpRows + otherRows).filter { isTicked(day: $0.group) }.sorted { $0.id < $1.id }
    }

    /// The JPGs on the card whose RAW is backed up while they are not.
    private var jpgsOfRaws: Set<URL> = []
    var hasJPGsOfRaws: Bool { !jpgsOfRaws.isEmpty }

    /// Why a file that is not backed up is listed.
    private func reasonWhenMissing(_ url: URL) -> FileReason {
        !includesJPGsOfRaws && jpgsOfRaws.contains(url) ? .rawBackedUp : .new
    }

    /// Move the JPGs of backed-up RAWs in or out of the new files, and tick them to match.
    private func applyJPGChoice() {
        guard hasJPGsOfRaws else { return }
        var changed: Set<URL> = []
        days = days.map { day in
            let files = day.files.map { file -> ReviewFile in
                guard file.reason == .new || file.reason == .rawBackedUp, jpgsOfRaws.contains(file.id) else { return file }
                changed.insert(file.id)
                return ReviewFile(file: file.file, reason: reasonWhenMissing(file.id))
            }
            return ReviewDay(day: day.day, files: files, places: day.places)
        }
        if includesJPGsOfRaws { ticked.formUnion(changed) } else { ticked.subtract(changed) }
        shortfall = nil
        rebuildRows()
        // The screen for "nothing new" has no ticks to undo.
        if hasNothingNew { ticked = [] }
        continuation = findContinuation()
        rebuildTargets()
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
        rawBackedUpRows = all.filter { $0.group.newFiles.isEmpty && $0.group.rawBackedUpCount > 0 }
        backedUpRows = all.filter { $0.group.newFiles.isEmpty && $0.group.rawBackedUpCount == 0 && $0.group.backedUpCount > 0 }
        otherRows = all.filter { $0.group.otherCount == $0.group.files.count }
        newIDs = Set(days.flatMap(\.newFiles).map(\.id))
    }

    /// The target used for a day, a block or the shared folder: the typed name, otherwise
    /// the suggestion.
    func target(for key: ShootKey) -> FolderTarget {
        typedNames[key].flatMap { target(named: $0, for: key) } ?? targets[key] ?? (key == .shared ? sharedSuggestion : .new(title: ""))
    }

    /// The folder a typed name stands for: one that exists, or a new one. `nil` when the
    /// field holds no name.
    private func target(named typed: String, for key: ShootKey) -> FolderTarget? {
        let settings = dependencies.settings
        let name = FolderNaming.cleanName(typed, format: settings.dateFormat, separator: settings.folderSeparator)
        guard !name.isEmpty else { return nil }
        // Disks don't tell `birds` from `Birds`, so neither does this.
        if let place = info(newFolderPlace(for: key)),
           let match = place.folders.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return .existing(place.url(ofFolder: match))
        }
        return .named(name)
    }

    // MARK: - Places

    private func info(_ url: URL?) -> BackupDestination? {
        guard let url else { return nil }
        return destinations.first { $0.url.path == url.path }
    }

    /// Folders at the selected destination.
    var existingFolderNames: [String] { info(destination)?.folders ?? [] }
    var destinationFreeBytes: Int64? { info(destination)?.freeBytes }
    /// The destinations a folder can be picked or created at.
    var reachableDestinations: [BackupDestination] { destinations.filter(\.isReachable) }

    /// Where a new folder for `key` is created: where its field says, which is where the
    /// folder it had before lies.
    private func newFolderPlace(for key: ShootKey) -> URL? {
        if let place = newFolderPlaces[key] { return place }
        if case let .existing(url)? = targets[key], let place = destinations.first(where: { $0.holds(url) }) { return place.url }
        return destination
    }

    /// The folder the files for `key` end up in.
    func folderURL(for key: ShootKey) -> URL? {
        let target = target(for: key)
        if case let .existing(url) = target { return url }
        return newFolderPlace(for: key)?.appending(path: folderName(for: folderDay(for: key), target: target), directoryHint: .notDirectory)
    }

    /// `NAS` or `Desktop`: the short name of the place a folder lies in.
    func placeName(of folder: URL) -> String {
        // `YYYY/MM.DD` puts folders one level deeper, so the destination can be further up.
        let inside = destinations.filter { folder.path.hasPrefix($0.url.path + "/") }.max { $0.url.path.count < $1.url.path.count }
        return (inside ?? BackupDestination(url: folder.deletingLastPathComponent())).shortName
    }

    /// Where the files for `key` go, for the tag in its field.
    func placeName(for key: ShootKey) -> String? { folderURL(for: key).map(placeName(of:)) }

    /// How much goes where, most first: `NAS 26 GB, Desktop 25.6 GB`.
    var bytesPerPlace: [(place: String, bytes: Int64)] {
        var bytes: [String: Int64] = [:]
        for row in tickedRows {
            guard let place = placeName(for: sharesFolder ? .shared : row.key) else { continue }
            bytes[place, default: 0] += row.group.files.reduce(0) { $0 + (ticked.contains($1.id) ? $1.file.size : 0) }
        }
        return bytes.map { ($0.key, $0.value) }.sorted { ($0.bytes, $1.place) > ($1.bytes, $0.place) }
    }

    /// The same folder as the app reaches it, when it lies at a mounted destination.
    func reachable(_ folder: URL) -> URL? {
        let name = folder.lastPathComponent
        return destinations.first { $0.isReachable && $0.holds(folder) && $0.folders.contains(name) }?.url(ofFolder: name)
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
        func group(_ key: ShootKey, _ files: [MediaFile]) -> PlanGroup {
            PlanGroup(day: key.day, target: target(for: key), files: files, destination: newFolderPlace(for: key))
        }
        if sharesFolder {
            let picked = tickedRows
            guard let first = picked.first else { return [] }
            let files = picked.flatMap { tickedFiles($0.group.files) }
            return [PlanGroup(day: first.key.day, target: target(for: .shared), files: files, destination: newFolderPlace(for: .shared))]
        }
        return days.flatMap { day -> [PlanGroup] in
            guard isSplit(day) else {
                return [group(ShootKey(day: day.day), tickedFiles(day.files))]
            }
            return day.clusters.enumerated().map { block, cluster in
                group(ShootKey(day: day.day, block: block), tickedFiles(cluster.files))
            }
        }
    }

    /// Where everything ticked goes: the folder all of it has anyway, otherwise a new one
    /// dated after the first day. A folder only some days belong to is never suggested, nor
    /// one at another destination than the one shown beside the field.
    private var sharedSuggestion: FolderTarget {
        let own = Set(tickedRows.map { target(for: $0.key) })
        guard own.count == 1, let target = own.first else { return .new(title: "") }
        if case let .existing(url) = target, destinations.contains(where: { $0.url.path != destination?.path && $0.holds(url) }) {
            return .new(title: "")
        }
        return target
    }

    /// How many folders the ticked files go into.
    var folderCount: Int {
        if sharesFolder { return tickedCount == 0 ? 0 : 1 }
        return Set(tickedRows.map { folderURL(for: $0.key) }).count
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
        rawBackedUpRows = []
        backedUpRows = []
        otherRows = []
        showsBackedUpDays = false
        jpgsOfRaws = []
        ticked = []
        openRowID = nil
        newIDs = []
        targets = [:]
        typedNames = [:]
        chosen = []
        newFolderPlaces = [:]
        splitDayIDs = []
        continuedDayIDs = []
        continuation = nil
        finishedCopy = nil
        destinations = []
        missedDestinations = []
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
        let destinationURLs = self.destinationURLs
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
                let destinations = await BackupDestination.load(destinationURLs, with: dependencies)
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.scanFinished(result, destinations: destinations)
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self?.phase = .failed((error as? BackupError) ?? .cancelled)
                }
            }
        }
    }

    /// `2 folders on NAS could not be read, e.g. Moon + Drone.` per check location with such folders.
    var unreadNotes: [String] {
        (scan?.sources ?? []).filter(\.succeeded).compactMap { source in
            guard let first = source.index.unreadFolders.first else { return nil }
            let count = source.index.unreadFolders.count
            let place = placeName(of: source)
            let name = (first as NSString).lastPathComponent
            return count == 1
                ? "\(name) on \(place) could not be read."
                : "\(count) folders on \(place) could not be read, e.g. \(name)."
        }
    }

    /// `NAS` or `YANU-SSD-1` for a check location.
    func placeName(of source: SourceResult) -> String {
        locations.first { $0.sourceName == source.name }?.shortName ?? source.name
    }

    /// A location that answered while one of its own folders could not be read, such as a NAS
    /// that is just waking up. Backing up now could copy everything it holds a second time,
    /// so it has to wait. A location that is offline only warns: that can last for days.
    var unreadLocation: SourceResult? {
        let sources = scan?.sources ?? []
        // Fallback paths stand in for the NAS.
        let hasFallback = sources.contains { source in
            source.succeeded && locations.contains { $0.isFallback && $0.sourceName == source.name }
        }
        return sources.first { !$0.index.unreadRoots.isEmpty && !($0.kind == .api && hasFallback) }
    }

    private func scanFinished(_ result: ScanResult, destinations: [BackupDestination]) {
        scan = result
        failedSources = result.sources.filter { !$0.succeeded }
        // A scan is the most accurate reachability check there is — fold it back into
        // the pills so Review shows what actually answered.
        for source in result.sources {
            guard let index = locations.firstIndex(where: { $0.sourceName == source.name }) else { continue }
            locations[index].reachable = source.succeeded
        }
        self.destinations = destinations
        jpgsOfRaws = Set(result.rawFolders.keys)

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
                        reason = reasonWhenMissing(file.url)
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
        showsBackedUpDays = false
        finishedCopy = nil
        continuation = findContinuation()
        rebuildTargets()
        autoEnableCameraSubfolders()
        phase = .review
    }

    /// Suggest a folder for everything the user did not pick one for: the folder that holds
    /// the RAWs, the card folder's name, an existing folder with the same date, or the
    /// folder the last backup went to. The selected destination comes before the others.
    private func rebuildTargets() {
        let format = dependencies.settings.dateFormat
        // The last backup may have gone somewhere else; a folder of that name counts too.
        let continued = continuation.flatMap { last -> URL? in
            reachable(last.folder) ?? info(destination).flatMap { place in
                place.folders.contains(last.folder.lastPathComponent) ? place.url(ofFolder: last.folder.lastPathComponent) : nil
            }
        }
        var continuedIDs: Set<String> = []
        var next: [ShootKey: FolderTarget] = [:]
        var missed: [String: Set<String>] = [:]
        for group in days {
            // Folders named after a card folder belong to that block, not the day's first.
            let claimed = Set(group.clusters.compactMap(\.title).map { folderName(for: group.day, target: .new(title: $0)) })
            for key in shootKeys(for: group) {
                if chosen.contains(key), let target = targets[key] {
                    next[key] = target
                    continue
                }
                let raws = rawFolders(for: key, in: group)
                if let folder = raws.lazy.compactMap({ self.reachable($0) }).first {
                    next[key] = .existing(folder)
                    continue
                }
                if let folder = raws.first, let away = destinations.first(where: { !$0.isReachable && $0.holds(folder) }) {
                    missed[away.id, default: []].insert(group.id)
                }
                if let title = cardFolderTitle(for: key, in: group) {
                    let name = folderName(for: key.day, target: .new(title: title))
                    next[key] = reachableDestinations.first { $0.folders.contains(name) }.map { .existing($0.url(ofFolder: name)) }
                        ?? .new(title: title)
                } else if let day = key.day, (key.block ?? 0) == 0, let match = sameDayFolder(for: day, except: claimed, format: format) {
                    // Only the whole day, or the first block of a split one, picks up the same-day folder.
                    next[key] = .existing(match)
                } else if key.block == nil, let continued, continuation?.dayIDs.contains(group.id) == true {
                    next[key] = .existing(continued)
                    continuedIDs.insert(group.id)
                } else {
                    next[key] = .new(title: "")
                }
            }
        }
        targets = next
        continuedDayIDs = continuedIDs
        missedDestinations = destinations.compactMap { destination in missed[destination.id].map { (destination, $0.count) } }
    }

    private func sameDayFolder(for day: Day, except claimed: Set<String>, format: String) -> URL? {
        for place in reachableDestinations {
            let free = place.folders.filter { !claimed.contains($0) }
            if let name = FolderNaming.preselectedFolder(in: free, for: day, format: format) { return place.url(ofFolder: name) }
        }
        return nil
    }

    /// The folders that hold the RAWs of a day's or a block's JPGs, most RAWs first.
    private func rawFolders(for key: ShootKey, in day: ReviewDay) -> [URL] {
        guard let found = scan?.rawFolders, !found.isEmpty else { return [] }
        let files = key.block.map { day.clusters[$0].files } ?? day.files
        var counts: [URL: Int] = [:]
        for file in files { for folder in Set(found[file.id] ?? []) { counts[folder, default: 0] += 1 } }
        // With as many here as there, the selected destination wins.
        func isHere(_ folder: URL) -> Int { info(destination)?.holds(folder) == true ? 1 : 0 }
        return counts.keys.sorted { (counts[$0]!, isHere($0), $1.path) > (counts[$1]!, isHere($1), $0.path) }
    }

    /// The folder that holds the RAWs of the JPGs behind `key`, when it can be reached.
    func rawFolder(for key: ShootKey) -> URL? {
        guard let day = days.first(where: { $0.day == key.day }), key != .shared else { return nil }
        return rawFolders(for: key, in: day).lazy.compactMap { self.reachable($0) }.first
    }

    /// Two days this far apart or closer still count as the same trip.
    static let tripGap = 3

    /// The folder the last backup went to and the new days that follow that backup without
    /// a gap longer than ``tripGap`` days — including the day it stopped in, when that day
    /// has new files after it.
    private func findContinuation() -> (folder: URL, dayIDs: Set<String>)? {
        guard let (index, laterFiles) = lastBackup,
              let folder = days[index].places.first?.folder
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
            for file in day.defaultFiles { ticked.insert(file.id) }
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
        chosen.insert(key)
        typedNames[key] = nil
        newFolderPlaces[key] = nil
        shortfall = nil
    }

    /// Start a new folder for `key` at `place`; its name waits for a title.
    func setNewFolder(dated day: Day?, at place: URL, for key: ShootKey) {
        setTarget(.new(title: ""), for: key)
        newFolderPlaces[key] = place
        typedNames[key] = newFolderPrefix(for: day)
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
        if chosen.remove(whole) != nil { chosen.insert(ShootKey(day: day.day, block: 0)) }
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
        for block in day.clusters.indices where chosen.remove(ShootKey(day: day.day, block: block)) != nil && block == 0 {
            chosen.insert(ShootKey(day: day.day))
        }
        splitDayIDs.remove(day.id)
        rebuildRows()
        shortfall = nil
    }

    /// Existing folders at a destination that are named for one of `days`, newest first.
    func sameDayFolders(for days: [Day?], at place: BackupDestination) -> [String] {
        let format = dependencies.settings.dateFormat
        let dates = days.compactMap { $0.map { FolderNaming.formatDate($0, format: format) } }
        return place.folders.sorted(by: >).filter { name in dates.contains { name.hasPrefix($0) } }
    }

    // MARK: - Destination

    /// The destinations to look at, the selected one first.
    private var destinationURLs: [URL] {
        let saved = usesAllDestinations ? dependencies.settings.transferDestinations.map { URL(fileURLWithPath: $0) } : []
        return ([destination].compactMap(\.self) + saved).reduce(into: []) { urls, url in
            if !urls.contains(where: { $0.path == url.path }) { urls.append(url) }
        }
    }

    /// Choose where new folders go.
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

    /// Re-read the folders and the free space of every destination off the main actor.
    func refreshDestinationInfo() {
        let urls = destinationURLs
        guard !urls.isEmpty else { return }
        let dependencies = self.dependencies
        Task { [weak self] in
            let loaded = await Task.detached { await BackupDestination.load(urls, with: dependencies) }.value
            await MainActor.run {
                // Another destination was picked meanwhile; its own read follows.
                guard let self, urls == self.destinationURLs else { return }
                self.destinations = loaded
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
        guard destination != nil, unreadLocation == nil else { return }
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
        days = days.map { day in
            let copied = Dictionary(grouping: day.files.compactMap { folders[$0.id] }, by: \.self).mapValues(\.count)
            guard !copied.isEmpty else { return day }
            let places = copied.map { BackedUpPlace(location: placeName(of: $0.key), folder: $0.key, count: $0.value) }
            return ReviewDay(
                day: day.day,
                files: day.files.map { ReviewFile(file: $0.file, reason: folders[$0.id] == nil ? $0.reason : .backedUp) },
                places: places.sorted { $0.count > $1.count } + day.places
            )
        }
        // What is left was left out on purpose.
        ticked = []
        typedNames = [:]
        chosen = []
        newFolderPlaces = [:]
        targets[.shared] = nil
        jpgsOfRaws.subtract(folders.keys)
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

    /// The locations worth showing: a fallback only while the scan would use it, because the
    /// NAS does not answer or is switched off.
    var shownLocations: [LocationStatus] { Self.shown(locations, without: disabledLocationNames) }

    static func shown(_ locations: [LocationStatus], without disabled: Set<String>) -> [LocationStatus] {
        let nasAnswers = locations.contains { $0.isNAS && $0.reachable != false && !disabled.contains($0.sourceName) }
        return locations.filter { !$0.isFallback || !nasAnswers }
    }

    /// The locations the next scan looks through, as far as is known.
    var checkedLocations: [LocationStatus] {
        shownLocations.filter { $0.reachable != false && !isDisabled($0) }
    }

    /// `Checks NAS and Desktop for duplicates`
    var locationsSummary: String {
        let names = checkedLocations.map(\.shortName)
        guard !names.isEmpty else { return "No duplicate check, every file will look new" }
        return "Checks \(names.formatted(.list(type: .and).locale(Locale(identifier: "en")))) for duplicates"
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
