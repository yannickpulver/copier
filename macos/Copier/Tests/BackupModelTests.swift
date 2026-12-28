import CopierCore
import Foundation
import Testing

// MARK: - Fixtures

/// No real volume ever qualifies, so only the injected fixture card shows up.
private struct NoDisks: DiskInfoProviding {
    func diskInfo(forMountPath path: String) async -> DiskInfo? { nil }
}

/// A destination volume with a fixed amount of room.
private struct FakeFreeSpace: FreeSpaceProviding {
    var free: Int64
    func volumeIdentifier(for url: URL) -> String { "fake" }
    func freeBytes(at url: URL) -> Int64 { free }
}

/// A transfer that starts and then waits to be released, so a test can observe the
/// copying phase without moving real bytes.
private final class GatedTransfer: FileTransferring, @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var running = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }

    private var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    private func setRunning(_ value: Bool) {
        lock.lock()
        running = value
        lock.unlock()
    }

    func checkFreeSpace(jobs: [CopyJob]) -> SpaceShortfall? { nil }

    func copy(jobs: [CopyJob], progress: (@Sendable (CopyProgress) -> Void)?) async -> TransferResult {
        setRunning(true)
        while !isReleased, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        setRunning(false)
        var folders: [URL] = []
        for job in jobs where !folders.contains(job.plannedFolder) { folders.append(job.plannedFolder) }
        return TransferResult(failures: [], cancelled: Task.isCancelled, folders: folders)
    }
}

/// An index source that reports everything it was given as already backed up.
private struct EverythingBackedUp: BackupIndexSource {
    let name = "Fake NAS"
    let kind = SourceKind.local
    let isFallbackOnly = false
    let folder: URL

    func index(
        targetKeys: Set<FileKey>,
        notBefore: Date?,
        progress: (@Sendable (ScanProgress) -> Void)?
    ) async throws -> LocationIndex {
        var index = LocationIndex()
        for key in targetKeys { index.add(key, folder: folder) }
        return index
    }
}

/// Reports only the named files as already backed up.
private struct FilesBackedUp: BackupIndexSource {
    let name = "Fake NAS"
    let kind = SourceKind.local
    let isFallbackOnly = false
    let folder: URL
    let names: Set<String>

    init(folder: URL, names: [String]) {
        self.folder = folder
        self.names = Set(names)
    }

    func index(
        targetKeys: Set<FileKey>,
        notBefore: Date?,
        progress: (@Sendable (ScanProgress) -> Void)?
    ) async throws -> LocationIndex {
        var index = LocationIndex()
        for key in targetKeys where names.contains(key.name) {
            index.add(key, folder: folder)
        }
        return index
    }
}

/// Holds files the card does not have in the same form, such as RAWs, under any folder path.
private struct Holding: BackupIndexSource {
    let name = "Fake NAS"
    let kind = SourceKind.local
    let isFallbackOnly = false
    let files: [(name: String, size: Int64, folder: String)]
    var unread: [String] = []
    var unreadRoots: [String] = []

    func index(
        targetKeys: Set<FileKey>,
        notBefore: Date?,
        progress: (@Sendable (ScanProgress) -> Void)?
    ) async throws -> LocationIndex {
        var index = LocationIndex()
        for file in files { index.add(FileKey(name: file.name, size: file.size), folder: URL(fileURLWithPath: file.folder)) }
        index.unreadFolders = unread
        index.unreadRoots = unreadRoots
        return index
    }
}

/// A throwaway temp tree: a card with dated files plus an empty destination.
private struct Fixture {
    let root: URL
    let card: URL
    let destination: URL

    init(days: [(day: String, files: [(name: String, size: Int)])]) throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("copier-tests-\(UUID().uuidString)")
        card = root.appendingPathComponent("card")
        destination = root.appendingPathComponent("destination")
        let dcim = card.appendingPathComponent("DCIM/100TEST")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = .current

        for group in days {
            for (offset, file) in group.files.enumerated() {
                let url = dcim.appendingPathComponent(file.name)
                let data = Data(repeating: UInt8(offset % 251), count: file.size)
                try data.write(to: url)
                if let date = formatter.date(from: "\(group.day) 10:0\(offset % 10)") {
                    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
                }
            }
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private func makeModel(
    _ fixture: Fixture,
    sources: [any BackupIndexSource] = [],
    freeBytes: Int64 = 1 << 40,
    transfer: (any FileTransferring)? = nil
) -> BackupModel {
    let suite = InMemoryDefaults()
    let settings = SettingsStore(defaults: suite)
    settings.selectedDestination = fixture.destination.path
    let model = BackupModel(
        dependencies: BackupDependencies(
            volumes: VolumeLister(diskInfo: NoDisks(), fixtureCard: fixture.card),
            settings: settings,
            transfer: transfer ?? TransferService(freeSpace: FakeFreeSpace(free: freeBytes)),
            sources: { _ in sources },
            freeSpace: FakeFreeSpace(free: freeBytes),
            eject: { _ in }
        )
    )
    return model
}

/// Wait until the model leaves the scanning phase (or the copy finishes).
@MainActor
private func wait(for model: BackupModel, until condition: @MainActor (BackupModel) -> Bool) async throws {
    for _ in 0..<600 {
        if condition(model) { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("Timed out waiting for the model")
}

@MainActor
private func isReview(_ model: BackupModel) -> Bool {
    if case .review = model.phase { return true }
    return false
}

@MainActor
private func isReady(_ model: BackupModel) -> Bool {
    if case .ready = model.phase { return true }
    return false
}

@MainActor
private func isDone(_ model: BackupModel) -> Bool {
    if case .done = model.phase { return true }
    return false
}

// MARK: - Tests

@MainActor
@Suite("BackupModel")
struct BackupModelTests {
    private static let twoDays: [(day: String, files: [(name: String, size: Int)])] = [
        ("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 2000), ("NOTES.TXT", 10)]),
        ("2026-09-19", [("IMG_0003.JPG", 3000), ("IMG_0004.JPG", 4000)]),
    ]

    @Test("A card that appears is scanned and lands on review")
    func scanReachesReview() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)

        #expect(isReview(model) == false)
        await model.refreshCards()
        #expect(model.cards.count == 1)
        // A card that appears is offered, not scanned.
        #expect(isReady(model))
        #expect(model.scan == nil)
        #expect(model.days.isEmpty)

        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.days.count == 2)
        // Four media files are new, the .TXT is listed as "other" and stays unticked.
        #expect(model.tickedCount == 4)
        #expect(model.tickedBytes == 10000)
        #expect(model.days.flatMap(\.files).contains { $0.reason == .other })
    }

    @Test("Ticking files and days changes the count and the total")
    func tickingChangesTotals() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let firstDay = model.days[0]
        model.setTicked(day: firstDay, false)
        #expect(model.tickedCount == 2)
        #expect(model.tickedBytes == 7000)
        #expect(model.isTicked(day: firstDay) == false)

        // The "other" file can be included by hand.
        let other = try #require(model.days.flatMap(\.files).first { $0.reason == .other })
        model.setTicked(other, true)
        #expect(model.tickedCount == 3)
        #expect(model.tickedBytes == 7010)

        model.setTicked(day: firstDay, true)
        #expect(model.tickedCount == 5)
    }

    @Test("Folder targets drive the plan")
    func folderTargetsDrivePlan() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.setTitle("Wedding", for: model.days[0])
        let existing = fixture.destination.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        model.setExistingFolder(existing, for: model.days[1])

        let plan = model.plan
        #expect(plan.folders.count == 2)
        #expect(plan.folders[0].url.lastPathComponent == "2026.09.18 - Wedding")
        #expect(plan.folders[0].isNew)
        #expect(plan.folders[1].url == existing)
        #expect(plan.folders[1].isNew == false)
        #expect(plan.fileCount == 4)
        #expect(plan.totalBytes == 10000)
    }

    @Test("One folder takes everything ticked, dated after the first ticked day")
    func oneFolder() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        // Only the 19th belongs to this one, so it is no suggestion for both days.
        let existing = fixture.destination.appendingPathComponent("2026.09.19 - Birds")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.folderCount == 2)
        model.sharesFolder = true
        #expect(model.dependencies.settings.sharesFolder)
        #expect(model.folderCount == 1)
        #expect(model.nameText(for: .shared) == "2026.09.18 - ")
        #expect(model.awaitsTitle(for: .shared))
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18"])
        #expect(model.plan.fileCount == 4)

        // With only the 19th left, its own folder is the suggestion.
        model.setTicked(day: model.days[0], false)
        #expect(model.nameText(for: .shared) == "2026.09.19 - Birds")
        #expect(model.isExistingFolder(for: .shared))
        #expect(model.plan.folders.map(\.url) == [existing])

        // A typed name stays, whatever is ticked.
        model.setName("Iceland/Trip", for: .shared)
        model.setTickedAll(true)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["Iceland-Trip"])
        #expect(!model.isExistingFolder(for: .shared))
        // An empty field falls back to the suggestion.
        model.setName("", for: .shared)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18"])

        model.sharesFolder = false
        #expect(model.plan.folders.count == 2)
    }

    @Test("A name typed for a day finds the folder that exists, in any case")
    func typedNames() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let trip = fixture.destination.appendingPathComponent("Trip")
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let key = ShootKey(day: model.days[0].day)
        #expect(model.nameText(for: key) == "2026.09.18 - ")
        model.setName("trip", for: key)
        #expect(model.nameText(for: key) == "trip")
        #expect(model.target(for: key) == .existing(trip))
        model.setName("2026.09.18 - Wedding", for: key)
        #expect(model.plan.folders[0].url.lastPathComponent == "2026.09.18 - Wedding")
        // The date alone, without its dangling separator.
        model.setName("2026.09.18 - ", for: key)
        #expect(model.plan.folders[0].url.lastPathComponent == "2026.09.18")
        // Two days with the same name share the folder.
        for day in model.days { model.setName("Both", for: ShootKey(day: day.day)) }
        #expect(model.folderCount == 1)
        #expect(model.plan.folders.map(\.files.count) == [4])
    }

    @Test("A backup of some days returns to the list with the rest, unticked")
    func returnsToTheRest() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.setTicked(day: model.days[1], false)
        model.startBackup()
        try await wait(for: model, until: { $0.finishedCopy != nil })

        #expect(isReview(model))
        #expect(model.finishedCopy?.files == 2)
        #expect(model.finishedCopy?.folders.map(\.lastPathComponent) == ["2026.09.18"])
        #expect(model.rows.map(\.id) == ["2026-09-19"])
        #expect(model.backedUpRows.map(\.id) == ["2026-09-18"])
        #expect(model.days[0].backedUpNote == "All 2 files backed up in destination › 2026.09.18 · 1 other")
        #expect(model.tickedCount == 0)

        // The last day ends on the done screen.
        model.setTickedAll(true)
        #expect(model.tickedCount == 2)
        model.startBackup()
        try await wait(for: model, until: isDone)
        #expect(model.result?.folders.map(\.lastPathComponent) == ["2026.09.19"])
    }

    @Test("A RAW and its JPEG are one picture")
    func pictures() {
        let files = ["A.CR3", "A.JPG", "B.JPG", "B.XMP"].map {
            ReviewFile(file: MediaFile(name: $0, url: URL(fileURLWithPath: "/card/\($0)"), relativePath: $0, size: 1, isMedia: $0 != "B.XMP"), reason: .new)
        }
        #expect(ReviewDay(day: nil, files: files).pictures.map(\.name) == ["A.CR3", "B.JPG"])
    }

    @Test("new days right after the last backup start in its folder")
    func continuesLastBackup() async throws {
        let fixture = try Fixture(days: [
            ("2026-09-18", [("IMG_0001.JPG", 1000)]),
            ("2026-09-19", [("IMG_0002.JPG", 1000)]),
            ("2026-09-22", [("IMG_0003.JPG", 1000)]),
            ("2026-09-26", [("IMG_0004.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library/2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let trip = fixture.destination.appendingPathComponent("2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        let source = FilesBackedUp(folder: library, names: ["IMG_0001.JPG"])

        let model = makeModel(fixture, sources: [source])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        // 19th and 22nd are at most three days apart; the 26th is not.
        #expect(model.target(for: model.days[1]) == .existing(trip))
        #expect(model.target(for: model.days[2]) == .existing(trip))
        #expect(model.target(for: model.days[3]) == .new(title: ""))
        #expect(model.continuedDayIDs == ["2026-09-19", "2026-09-22"])
        #expect(model.plan.folders.first { $0.url == trip }?.files.count == 2)
    }

    @Test("without the last backup's folder at the destination nothing continues")
    func noContinuationWithoutFolder() async throws {
        let fixture = try Fixture(days: [
            ("2026-09-18", [("IMG_0001.JPG", 1000)]),
            ("2026-09-19", [("IMG_0002.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library/2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let model = makeModel(fixture, sources: [FilesBackedUp(folder: library, names: ["IMG_0001.JPG"])])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.target(for: model.days[1]) == .new(title: ""))
        #expect(model.continuedDayIDs.isEmpty)
    }

    @Test("a scan ticks everything new, also what is older than the last backup")
    func ticksEverythingNew() async throws {
        let fixture = try Fixture(days: [
            ("2026-09-17", [("IMG_0001.JPG", 1000)]),
            ("2026-09-18", [("IMG_0002.JPG", 1000), ("IMG_0005.JPG", 1000)]),
            ("2026-09-19", [("IMG_0003.JPG", 1000), ("IMG_0004.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library/2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let model = makeModel(fixture, sources: [FilesBackedUp(folder: library, names: ["IMG_0002.JPG"])])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.tickedCount == 4)
        #expect(model.isAllTicked)
        #expect(model.days.allSatisfy { model.isFullyTicked(day: $0) })
        #expect(!model.isTicked(model.days[1].files[0]))
        #expect(model.rows.map(\.id) == ["2026-09-19", "2026-09-18", "2026-09-17"])

        // Leaving one photo out leaves the day partly ticked.
        model.setTicked(model.days[2].files[0], false)
        #expect(!model.isAllTicked)
        #expect(model.isTicked(day: model.days[2]))
        #expect(!model.isFullyTicked(day: model.days[2]))
    }

    @Test("the rest of the day the last backup stopped in continues its folder")
    func continuesLastBackupDay() async throws {
        let fixture = try Fixture(days: [
            // 10:00 new but older than the backup, 10:01 backed up, 10:02 new.
            ("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 1000), ("IMG_0003.JPG", 1000)]),
            ("2026-09-19", [("IMG_0004.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        // The last backup went to a trip folder that started earlier.
        let library = fixture.root.appendingPathComponent("library/2026.09.16 - Trip")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let trip = fixture.destination.appendingPathComponent("2026.09.16 - Trip")
        try FileManager.default.createDirectory(at: trip, withIntermediateDirectories: true)
        let model = makeModel(fixture, sources: [FilesBackedUp(folder: library, names: ["IMG_0002.JPG"])])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let lastDay = model.days[0]
        #expect(model.target(for: lastDay) == .existing(trip))
        #expect(model.continuedDayIDs == ["2026-09-18", "2026-09-19"])
    }

    @Test("Camera subfolders split the jobs per camera folder")
    func cameraSubfolders() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.cameraSubfolders = true
        let plan = model.plan
        #expect(plan.jobs.allSatisfy { $0.destinationFolder.lastPathComponent == "Unknown" })
    }

    @Test("Select all ticks every photo and video, deselect all none")
    func selectAll() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.setTickedAll(false)
        #expect(model.tickedCount == 0)
        #expect(!model.isAllTicked)

        model.setTickedAll(true)
        #expect(model.tickedCount == 4)
        #expect(model.isAllTicked)

        model.setTickedAll(true, includingOther: true)
        #expect(model.tickedCount == 5)
    }

    @Test("Select all leaves backed-up files unticked")
    func selectAllSkipsBackedUp() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library/2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let source = FilesBackedUp(folder: library, names: ["IMG_0001.JPG", "IMG_0002.JPG"])
        let model = makeModel(fixture, sources: [source])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let backedUp = model.days.flatMap(\.files).filter { $0.reason == .backedUp }
        #expect(backedUp.count == 2)

        model.setTickedAll(false)
        model.setTickedAll(true)
        #expect(model.isAllTicked)
        #expect(model.tickedCount == 2)
        #expect(backedUp.allSatisfy { !model.isTicked($0) })

        // A backed-up file ticked by hand keeps the button on "Deselect all", which clears it too.
        model.setTicked(backedUp[0], true)
        #expect(model.isAllTicked)
        model.setTickedAll(false)
        #expect(model.tickedCount == 0)
    }

    @Test("Select all is hidden when everything is backed up")
    func selectAllHiddenWhenAllBackedUp() async throws {
        let fixture = try Fixture(days: [("2026-09-18", [("IMG_0001.JPG", 1000)])])
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let model = makeModel(fixture, sources: [EverythingBackedUp(folder: library)])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.hasNothingNew)
        model.setTickedAll(true)
        #expect(model.tickedCount == 0)
    }

    @Test("A destination without room blocks the backup")
    func insufficientSpaceBlocks() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture, freeBytes: 500)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.startBackup()
        try await wait(for: model, until: { $0.shortfall != nil })
        let shortfall = try #require(model.shortfall)
        #expect(shortfall.requiredBytes == 10000)
        #expect(shortfall.shortfallBytes == 9500)
        #expect(isReview(model))
    }

    @Test("A card that is fully backed up shows the empty state but stays reviewable")
    func allBackedUp() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [EverythingBackedUp(folder: fixture.destination)])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.hasNothingNew)
        #expect(model.tickedCount == 0)
        #expect(model.days.flatMap(\.files).allSatisfy { $0.reason != .new })
        #expect(model.reviewSubtitle == "nothing new")
        #expect(model.nothingNewTitle == "Every photo is backed up")
        #expect(model.nothingNewCounts == "4 JPGs from 2 days")
        #expect(model.rawOnlyNote == nil)
        #expect(model.rows.isEmpty)
        #expect(model.backedUpRows.count == 2)
    }

    @Test("a camera's own files are not counted as backed up")
    func cameraFilesAreNotBackedUp() async throws {
        let fixture = try Fixture(days: Self.twoDays + [("2026-10-28", [("M3169.CTG", 10)])])
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [EverythingBackedUp(folder: fixture.destination)])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.hasNothingNew)
        #expect(model.nothingNewCounts == "4 JPGs from 2 days")
        #expect(model.backedUpDays.map(\.id) == ["2026-09-19", "2026-09-18"])
        #expect(model.backedUpRows.count == 2)
        #expect(model.otherRows.map(\.id) == ["2026-10-28"])
    }

    @Test("a card without photos does not claim that they are backed up")
    func cardWithoutPhotos() async throws {
        let fixture = try Fixture(days: [("2026-10-28", [("M3169.CTG", 10)])])
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [EverythingBackedUp(folder: fixture.destination)])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.nothingNewTitle == "No photos on this card")
        #expect(model.nothingNewCounts == nil)
    }

    @Test("JPGs left out for their RAWs are listed with the folder of the RAWs, and come back with the switch")
    func nothingNewWithRawsOnly() async throws {
        let fixture = try Fixture(days: [("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 2000), ("IMG_0003.CR3", 30)])])
        defer { fixture.remove() }
        let folder = fixture.destination.appendingPathComponent("2026.09.18 - Trip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let raws = Holding(files: [("IMG_0001.CR3", 90, folder.path), ("IMG_0002.CR3", 90, folder.path), ("IMG_0003.CR3", 30, folder.path)])
        let model = makeModel(fixture, sources: [raws])
        model.includesJPGsOfRaws = false
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.hasNothingNew)
        #expect(model.nothingNewCounts?.hasPrefix("1 RAW and 2 JPGs from ") == true)
        #expect(model.rawOnlyNote == "For the JPGs, only the RAWs are backed up.")
        let day = try #require(model.backedUpDays.first)
        #expect(model.backedUpNote(for: day) == "1 RAW, 2 JPGs · RAW only")
        #expect(model.backupFolders(for: day).map(\.url.path) == [folder.path])
        #expect(model.backupFolders(for: day).map(\.place) == ["destination"])
        #expect(model.backupFolders(for: day).map(\.isOpenable) == [true])

        model.includesJPGsOfRaws = true
        #expect(!model.hasNothingNew && model.tickedCount == 2)
        model.includesJPGsOfRaws = false
        #expect(model.hasNothingNew && model.tickedCount == 0)
    }

    @Test("A backup copies the ticked files and finishes")
    func backupCopiesFiles() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.setTitle("Wedding", for: model.days[0])
        model.startBackup()
        try await wait(for: model, until: isDone)

        let result = try #require(model.result)
        #expect(result.failures.isEmpty)
        #expect(result.folders.count == 2)
        let copied = fixture.destination.appendingPathComponent("2026.09.18 - Wedding/IMG_0001.JPG")
        #expect(FileManager.default.fileExists(atPath: copied.path))
    }

    @Test("Pulling the card during a backup fails the run")
    func cardRemovedDuringCopy() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let transfer = GatedTransfer()
        let model = makeModel(fixture, transfer: transfer)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.startBackup()
        try await wait(for: model, until: { $0.isCopying })
        model.volumeUnmounted(fixture.card)

        if case let .failed(error) = model.phase {
            #expect(error == .cardRemoved(volume: fixture.card))
        } else {
            Issue.record("Expected the failed phase, got \(model.phase)")
        }
    }

    @Test("A folder with the same date is preselected as an existing target")
    func preselectsSameDayFolder() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let existing = fixture.destination.appendingPathComponent("2026.09.18 - Already there")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.target(for: model.days[0]) == .existing(existing))
        #expect(model.target(for: model.days[1]) == .new(title: ""))
        let place = try #require(model.reachableDestinations.first)
        #expect(model.sameDayFolders(for: [model.days[0].day], at: place) == ["2026.09.18 - Already there"])
    }

    @Test("switching the destination keeps the folder names already typed")
    func switchingDestinationKeepsTitles() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let other = fixture.root.appendingPathComponent("other")
        let existing = other.appendingPathComponent("2026.09.19 - Already there")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.setTitle("Wedding", for: model.days[0])
        model.setDestination(other)
        try await wait(for: model, until: { $0.existingFolderNames.contains(existing.lastPathComponent) })

        #expect(model.target(for: model.days[0]) == .new(title: "Wedding"))
        // A day without a typed name still picks up the new destination's same-day folder.
        #expect(model.target(for: model.days[1]) == .existing(existing))

        // A name typed in the field stays too.
        model.setName("Trip", for: ShootKey(day: model.days[1].day))
        model.setDestination(fixture.destination)
        try await wait(for: model, until: { $0.existingFolderNames.isEmpty })
        #expect(model.target(for: model.days[1]) == .named("Trip"))
    }

    /// Two days on the card; the RAWs of the 18th are at a second destination.
    private func twoPlaces(isMounted: Bool = true) async throws -> (Fixture, BackupModel, nas: URL, folder: URL) {
        let fixture = try Fixture(days: Self.twoDays)
        let nas = fixture.root.appendingPathComponent("nas")
        let folder = nas.appendingPathComponent("2026.09.17 - Trip")
        if isMounted { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let raws = Holding(files: [("IMG_0001.CR3", 90, folder.path + "/EOS R5"), ("IMG_0002.CR3", 90, folder.path + "/EOS R5")])
        let model = makeModel(fixture, sources: [raws])
        model.dependencies.settings.transferDestinations = [fixture.destination.path, nas.path]
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)
        return (fixture, model, nas, folder)
    }

    @Test("JPGs go to the folder that holds their RAWs, also at another destination")
    func jpgsFollowRaws() async throws {
        let (fixture, model, _, folder) = try await twoPlaces()
        defer { fixture.remove() }
        let first = ShootKey(day: model.days[0].day), second = ShootKey(day: model.days[1].day)

        // JPGs of backed-up RAWs are ticked by default.
        #expect(model.includesJPGsOfRaws && model.hasJPGsOfRaws)
        #expect(model.tickedCount == 4)
        #expect(model.target(for: first) == .existing(folder))
        #expect(model.rawFolder(for: first) == folder)
        #expect(model.target(for: second) == .new(title: ""))
        #expect(model.placeName(for: first) == "nas")
        #expect(model.placeName(for: second) == "destination")
        #expect(model.bytesPerPlace.map(\.place) == ["destination", "nas"])
        #expect(model.bytesPerPlace.map(\.bytes) == [7000, 3000])
        // One folder for everything stays at the selected destination.
        model.setTicked(day: model.days[1], false)
        model.sharesFolder = true
        #expect(model.plan.folders.map(\.url) == [fixture.destination.appendingPathComponent("2026.09.18")])
        model.sharesFolder = false
        model.setTickedAll(true)

        model.startBackup()
        try await wait(for: model, until: isDone)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("IMG_0001.JPG").path))
        #expect(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("2026.09.19/IMG_0003.JPG").path))
    }

    @Test("without the JPGs of backed-up RAWs their days fold away, and come back ticked")
    func leavesOutJPGsOfRaws() async throws {
        let (fixture, model, _, folder) = try await twoPlaces()
        defer { fixture.remove() }
        let second = ShootKey(day: model.days[1].day)
        model.setExistingFolder(folder, for: second)

        model.includesJPGsOfRaws = false
        #expect(model.dependencies.settings.includesJPGsOfRaws == false)
        #expect(model.tickedCount == 2 && model.isAllTicked)
        #expect(model.rows.map(\.id) == ["2026-09-19"])
        #expect(model.rawBackedUpRows.map(\.id) == ["2026-09-18"])
        #expect(model.backedUpRows.isEmpty)
        #expect(model.reviewSubtitle == "2 new")
        #expect(model.plan.fileCount == 2)
        // A folder picked by hand survives the switch.
        #expect(model.target(for: second) == .existing(folder))

        model.includesJPGsOfRaws = true
        #expect(model.tickedCount == 4)
        #expect(model.rows.count == 2 && model.rawBackedUpRows.isEmpty)
    }

    @Test("ticking a day that was left out picks its JPGs, not the sidecars next to them")
    func ticksLeftOutJPGs() async throws {
        let (fixture, model, _, _) = try await twoPlaces()
        defer { fixture.remove() }
        model.includesJPGsOfRaws = false
        let day = try #require(model.rawBackedUpRows.first?.group)
        #expect(day.otherCount == 1 && !model.isTicked(day: day))
        model.setTicked(day: day, true)
        #expect(model.isFullyTicked(day: day))
        #expect(model.plan.fileCount == 4)
    }

    @Test("a new folder can go to another destination, and a picked one stays when the destination changes")
    func newFolderElsewhere() async throws {
        let (fixture, model, nas, folder) = try await twoPlaces()
        defer { fixture.remove() }
        let first = ShootKey(day: model.days[0].day), second = ShootKey(day: model.days[1].day)

        model.setNewFolder(dated: second.day, at: nas, for: second)
        #expect(model.awaitsTitle(for: second))
        model.setName("2026.09.19 - Bern", for: second)
        #expect(model.placeName(for: second) == "nas")
        // Renaming keeps the place the field showed.
        model.setName("2026.09.18 - Paris", for: first)
        #expect(Set(model.plan.folders.map(\.url)) == [
            nas.appendingPathComponent("2026.09.18 - Paris"), nas.appendingPathComponent("2026.09.19 - Bern"),
        ])

        model.setExistingFolder(folder, for: second)
        model.setDestination(nas)
        try await wait(for: model, until: { $0.destinations.first?.url.path == nas.path })
        #expect(model.target(for: second) == .existing(folder))
    }

    @Test("a day with a folder at another destination goes there, the selected one comes first")
    func sameDayElsewhere() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let nas = fixture.root.appendingPathComponent("nas")
        for path in ["nas/2026.09.18 - Walk", "nas/2026.09.19 - NAS", "destination/2026.09.19 - Here"] {
            try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let model = makeModel(fixture)
        model.dependencies.settings.transferDestinations = [nas.path]
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18 - Walk", "2026.09.19 - Here"])
    }

    @Test("a destination that is not mounted is named, its days get a new folder")
    func missedDestination() async throws {
        let (fixture, model, nas, folder) = try await twoPlaces(isMounted: false)
        defer { fixture.remove() }
        #expect(model.missedDestinations.map(\.destination.url.path) == [nas.path])
        #expect(model.missedDestinations.map(\.days) == [1])
        #expect(model.target(for: model.days[0]) == .new(title: ""))

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model.refreshDestinationInfo()
        try await wait(for: model, until: { $0.missedDestinations.isEmpty })
        #expect(model.target(for: model.days[0]) == .existing(folder))
    }

    @Test("NAS folders match their mounted share, names stay short")
    func destinationNames() {
        let adventure = BackupDestination(url: URL(fileURLWithPath: "/Volumes/yannick/Photos/2026/Adventure"), isNetwork: true)
        #expect(adventure.holds(URL(fileURLWithPath: "/yannick/Photos/2026/Adventure/2026.10.31 - Bern")))
        #expect(adventure.holds(URL(fileURLWithPath: "/Volumes/yannick/Photos/2026/Adventure/2026.10.31 - Bern")))
        #expect(!adventure.holds(URL(fileURLWithPath: "/yannick/Photos/2026/Work/2026.10.31 - Bern")))
        #expect(adventure.shortName == "NAS" && adventure.name == "NAS · Adventure")
        #expect(BackupDestination(url: URL(fileURLWithPath: "/Volumes/SSD-1")).name == "SSD-1")
        #expect(BackupDestination(url: URL(fileURLWithPath: "/Volumes/SSD-1/Photos")).name == "SSD-1 · Photos")
        #expect(BackupDestination(url: URL(fileURLWithPath: "/Users/me/Desktop")).name == "Desktop")
    }

    @Test("a folder sorted on the card becomes its own block, named after it")
    func cardFolderSplitsAndNames() async throws {
        let fixture = try Fixture(days: [
            ("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 1000), ("IMG_0003.JPG", 1000), ("IMG_0004.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        // Minutes apart, so only the folder tells the two shoots apart.
        let camera = fixture.card.appendingPathComponent("DCIM/100TEST")
        let sorted = fixture.card.appendingPathComponent("DCIM/100CANON/Isa & Spencer")
        try FileManager.default.createDirectory(at: sorted, withIntermediateDirectories: true)
        for name in ["IMG_0003.JPG", "IMG_0004.JPG"] {
            try FileManager.default.moveItem(at: camera.appendingPathComponent(name), to: sorted.appendingPathComponent(name))
        }
        let existing = fixture.destination.appendingPathComponent("2026.09.18 - Isa & Spencer")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let day = try #require(model.days.first)
        #expect(model.isSplit(day))
        #expect(model.target(for: ShootKey(day: day.day, block: 0)) == .new(title: ""))
        // A folder with exactly that name is already there, so the block goes into it.
        #expect(model.target(for: ShootKey(day: day.day, block: 1)) == .existing(existing))
        #expect(model.plan.folders.map(\.files.count) == [2, 2])
    }

    @Test("an XMP edited later stays with its photo in the card folder's folder")
    func sidecarStaysWithPhoto() async throws {
        let fixture = try Fixture(days: [("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 1000)])])
        defer { fixture.remove() }
        let camera = fixture.card.appendingPathComponent("DCIM/100TEST")
        let sorted = fixture.card.appendingPathComponent("DCIM/100CANON/Isa & Spencer")
        try FileManager.default.createDirectory(at: sorted, withIntermediateDirectories: true)
        for name in ["IMG_0001.JPG", "IMG_0002.JPG"] {
            try FileManager.default.moveItem(at: camera.appendingPathComponent(name), to: sorted.appendingPathComponent(name))
        }
        let xmp = sorted.appendingPathComponent("IMG_0001.xmp")
        try Data("<x/>".utf8).write(to: xmp)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let edited = try #require(formatter.date(from: "2026-10-20 09:00"))
        try FileManager.default.setAttributes([.modificationDate: edited], ofItemAtPath: xmp.path)

        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.days.map(\.id) == ["2026-09-18"])
        let day = try #require(model.days.first)
        #expect(day.files.contains { $0.file.name == "IMG_0001.xmp" })
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18 - Isa & Spencer"])
        #expect(model.plan.folders.map(\.files.count) == [3])
    }

    @Test("splitting a day gives each time block its own folder, merging puts it back")
    func splitAndMergeDay() async throws {
        let fixture = try Fixture(days: [
            ("2026-09-18", [("IMG_0001.JPG", 1000), ("IMG_0002.JPG", 1000), ("IMG_0003.JPG", 1000), ("IMG_0004.JPG", 1000)]),
        ])
        defer { fixture.remove() }
        // Morning and afternoon shoots, hours apart.
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for name in ["IMG_0003.JPG", "IMG_0004.JPG"] {
            let date = try #require(formatter.date(from: "2026-09-18 15:00"))
            try FileManager.default.setAttributes(
                [.modificationDate: date],
                ofItemAtPath: fixture.card.appendingPathComponent("DCIM/100TEST/\(name)").path
            )
        }

        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let day = try #require(model.days.first)
        #expect(model.canSplit(day))
        model.setTitle("Wedding", for: day)
        model.split(day)

        // The first block keeps the day's name, the second starts untitled.
        let morning = ShootKey(day: day.day, block: 0)
        let afternoon = ShootKey(day: day.day, block: 1)
        #expect(model.target(for: morning) == .new(title: "Wedding"))
        model.setTitle("Brunch", for: afternoon)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18 - Wedding", "2026.09.18 - Brunch"])
        #expect(model.plan.folders.map(\.files.count) == [2, 2])

        // The same name for both blocks puts them back into one folder.
        model.setTitle("Wedding", for: afternoon)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18 - Wedding"])

        model.setTitle("Brunch", for: afternoon)
        model.merge(day)
        #expect(model.isSplit(day) == false)
        #expect(model.plan.folders.map(\.url.lastPathComponent) == ["2026.09.18 - Wedding"])
        #expect(model.plan.fileCount == 4)
    }

    @Test("folders that could not be read are reported, their photos look new")
    func unreadFoldersAreReported() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [Holding(files: [], unread: ["/photo/Moon + Drone", "/photo/Trip"])])
        #expect(model.unreadNotes.isEmpty)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.failedSources.isEmpty)
        #expect(model.unreadNotes == ["2 folders on Fake NAS could not be read, e.g. Moon + Drone."])
    }

    @Test("a location whose own folder could not be read counts as not checked and blocks the backup")
    func unreadRootBlocksBackup() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [Holding(files: [], unread: ["/photo/2026"], unreadRoots: ["/photo/2026"])])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.failedSources.map(\.errorDescription) == ["/photo/2026 could not be read"])
        // One banner, not two.
        #expect(model.unreadNotes.isEmpty)
        #expect(model.unreadLocation?.name == "Fake NAS")
        model.startBackup()
        try await Task.sleep(for: .milliseconds(200))
        #expect(isReview(model))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test("a check path that is not mounted is reported instead of silently skipped")
    func unreachableCheckPathIsReported() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let missing = CheckPath(path: fixture.root.appendingPathComponent("not-mounted").path)
        let model = makeModel(fixture, sources: [LocalPathSource(missing)])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.failedSources.count == 1)
        #expect(model.failedSources[0].succeeded == false)
        // Everything still counts as new, but the banner explains why.
        #expect(model.tickedCount == 4)
    }

    @Test("cards cannot be switched while a backup is running")
    func cardSelectionRefusedDuringCopy() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let transfer = GatedTransfer()
        let model = makeModel(fixture, transfer: transfer)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        let card = try #require(model.selectedCard)
        model.startBackup()
        try await wait(for: model, until: { $0.isCopying })

        let other = RemovableVolume(name: "Other", url: fixture.root.appendingPathComponent("other"))
        model.select(other)
        #expect(model.selectedCard?.url == card.url)
        #expect(model.isCopying)

        transfer.release()
        try await wait(for: model, until: isDone)
        #expect(model.result?.failures.isEmpty == true)
    }

    @Test("camera subfolders still report the day folder on the done screen")
    func doneScreenShowsDayFolder() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.cameraSubfolders = true
        model.setTitle("Wedding", for: model.days[0])
        model.setTitle("Brunch", for: model.days[1])
        model.startBackup()
        try await wait(for: model, until: isDone)

        let folders = try #require(model.result?.folders)
        #expect(folders.map(\.lastPathComponent) == ["2026.09.18 - Wedding", "2026.09.19 - Brunch"])
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.destination.appendingPathComponent("2026.09.18 - Wedding/Unknown/IMG_0001.JPG").path
            )
        )
    }

    @Test("inserting a card never starts a scan on its own")
    func insertingACardDoesNotScan() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()

        #expect(isReady(model))
        #expect(model.canScan)
        // Give an accidental auto-scan time to show up.
        try await Task.sleep(for: .milliseconds(120))
        #expect(isReady(model))
        #expect(model.scan == nil)
    }

    @Test("a deselected location is skipped by the next scan")
    func disabledLocationIsSkipped() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let library = fixture.root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let source = EverythingBackedUp(folder: library)

        let model = makeModel(fixture, sources: [source])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)
        #expect(model.tickedCount == 0) // everything was found in the source

        let location = LocationStatus(
            sourceName: source.name,
            displayName: source.name,
            detail: library.path,
            isNAS: false,
            isFallback: false,
            reachable: true
        )
        model.toggleLocation(location)
        #expect(model.isDisabled(location))

        model.startScan()
        try await wait(for: model, until: { model in
            if case .review = model.phase { return model.tickedCount > 0 }
            return false
        })
        #expect(model.scan?.sources.isEmpty == true)
        #expect(model.tickedCount == 4) // nothing was checked, so everything is new
    }

    @Test("one sentence names the locations, the fallback only while the NAS is away")
    func locationsSummary() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture, sources: [])
        #expect(model.locationsSummary == "No duplicate check, every file will look new")

        model.dependencies.settings.synologyHost = "10.0.0.1"
        model.dependencies.settings.synologyFolders = ["/photo"]
        model.dependencies.settings.checkPaths = [
            CheckPath(path: "/Users/me/Desktop"), CheckPath(path: "/Volumes/photo/2026", fallbackOnly: true),
        ]
        model.reloadLocations()
        #expect(model.shownLocations.map(\.shortName) == ["NAS", "Desktop"])
        #expect(model.locationsSummary == "Checks NAS and Desktop for duplicates")

        model.toggleLocation(model.shownLocations[1])
        #expect(model.shownLocations.count == 2)
        #expect(model.locationsSummary == "Checks NAS for duplicates")

        // Without the NAS the scan takes the fallback, so it shows up.
        model.toggleLocation(model.shownLocations[0])
        #expect(model.locationsSummary == "Checks 2026 for duplicates")

        var away = model.locations
        away[0].reachable = false
        #expect(BackupModel.shown(away, without: []).map(\.shortName) == ["NAS", "Desktop", "2026"])
    }

    @Test("after a failure the card goes back to ready, not straight into a scan")
    func retryReturnsToReady() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let transfer = GatedTransfer()
        let model = makeModel(fixture, transfer: transfer)
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        model.startBackup()
        try await wait(for: model, until: { $0.isCopying })
        model.volumeUnmounted(fixture.card)
        await model.refreshCards()
        model.retry()

        #expect(isReady(model))
        #expect(model.scan == nil)
    }

    @Test("backed-up places rank by file count and use the pill's name")
    func backedUpPlaces() {
        let files = ["A.JPG", "B.JPG", "C.JPG"].map {
            MediaFile(name: $0, url: URL(fileURLWithPath: "/card/\($0)"), relativePath: $0, size: 1, isMedia: true)
        }
        var nas = LocationIndex()
        for file in files { nas.add(FileKey(file), folder: URL(fileURLWithPath: "/photo/2026/2026.09.18 - Trip/R5")) }
        var ssd = LocationIndex()
        ssd.add(FileKey(files[0]), folder: URL(fileURLWithPath: "/Volumes/SSD/2026.09.18 - Old"))
        let places = BackedUpPlace.places(
            of: files,
            in: [
                SourceResult(name: "Synology API", kind: .api, index: nas, succeeded: true),
                SourceResult(name: "SSD", kind: .local, index: ssd, succeeded: true),
            ],
            names: ["Synology API": "nas.local"]
        )
        #expect(places.map(\.location) == ["nas.local", "SSD"])
        #expect(places.map(\.folder.lastPathComponent) == ["2026.09.18 - Trip", "2026.09.18 - Old"])
        #expect(places.map(\.count) == [3, 1])

        let day = ReviewDay(day: nil, files: files.map { ReviewFile(file: $0, reason: .backedUp) }, places: places)
        #expect(day.backedUpNote == "All 3 files backed up in nas.local › 2026.09.18 - Trip +1")
    }

    @Test("days with nothing new are listed apart and unticked")
    func backedUpDaysSortLast() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        // The 18th is already on the "NAS", the 19th is not.
        let library = fixture.root.appendingPathComponent("library/2026.09.18 - Trip/X100VI")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let source = FilesBackedUp(folder: library, names: ["IMG_0001.JPG", "IMG_0002.JPG"])

        let model = makeModel(fixture, sources: [source])
        await model.refreshCards()
        model.startScan()
        try await wait(for: model, until: isReview)

        #expect(model.days.map(\.id) == ["2026-09-18", "2026-09-19"])
        #expect(model.rows.map(\.id) == ["2026-09-19"])
        let settled = try #require(model.backedUpRows.first).group
        #expect(!model.isTicked(day: settled))
        // Where: the location and the dated folder above the camera subfolder.
        #expect(settled.backedUpNote == "All 2 files backed up in Fake NAS › 2026.09.18 - Trip · 1 other")
        #expect(settled.countsNote == "2 backed up · 1 other")

        // It can still be copied again.
        model.setTicked(day: settled, true)
        #expect(model.plan.fileCount == 5)
    }

    @Test("a volume that holds a check location or destination is not a card")
    func configuredVolumesAreNotCards() async throws {
        let volume = RemovableVolume(name: "YANU-SSD-1", url: URL(fileURLWithPath: "/Volumes/YANU-SSD-1"))
        let other = RemovableVolume(name: "SONY_A7IV", url: URL(fileURLWithPath: "/Volumes/SONY_A7IV"))

        // Exact match, a folder inside it, and a trailing slash all disqualify it.
        #expect(BackupModel.isCard(volume, excluding: ["/Volumes/YANU-SSD-1"]) == false)
        #expect(BackupModel.isCard(volume, excluding: ["/Volumes/YANU-SSD-1/Photos/2026"]) == false)
        #expect(BackupModel.isCard(volume, excluding: ["/Volumes/YANU-SSD-1/"]) == false)
        // A different volume, and a similarly named one, stay cards.
        #expect(BackupModel.isCard(other, excluding: ["/Volumes/YANU-SSD-1/Photos"]))
        #expect(BackupModel.isCard(volume, excluding: ["/Volumes/YANU-SSD-10/Photos"]))
        #expect(BackupModel.isCard(other, excluding: []))
    }

    @Test("adding the card's volume as a check path removes it from the card list")
    func configuredCardDisappears() async throws {
        let fixture = try Fixture(days: Self.twoDays)
        defer { fixture.remove() }
        let model = makeModel(fixture)
        await model.refreshCards()
        #expect(model.cards.count == 1)
        #expect(isReady(model))

        // The user makes the card's own folder a destination.
        model.dependencies.settings.transferDestinations = [fixture.card.appendingPathComponent("DCIM").path]
        await model.refreshCards()

        #expect(model.cards.isEmpty)
        #expect(model.selectedCard == nil)
        if case .waiting = model.phase {} else { Issue.record("expected waiting, got \(model.phase)") }
    }
}
