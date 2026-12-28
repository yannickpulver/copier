import CopierCore
import Foundation

/// `scan` and `backup`: the SD Backup screen.
extension CommandLineTool {
    // MARK: Output

    private struct Unchecked: Encodable {
        var name: String
        var reason: String
    }

    private struct FileOutput: Encodable {
        var path: String
        var bytes: Int64
        var date: Date?
        var camera: String?
        var status: String
        var selected: Bool
    }

    private struct BlockOutput: Encodable {
        /// What `--title` and `--folder` call this block, e.g. `2026-12-20#2`.
        var key: String
        var files: Int
        var from: Date?
        var to: Date?
        var cardFolder: String?
        var folder: String?
    }

    private struct DayOutput: Encodable {
        struct Place: Encodable {
            var location: String
            var folder: String
            var files: Int
        }

        var day: String
        var new: Int
        var backedUp: Int
        var other: Int
        var newBytes: Int64
        /// Files a backup would copy.
        var selected: Int
        var kinds: [String: Int]
        var from: Date?
        var to: Date?
        /// The folder a backup would use; split days have one per block instead.
        var folder: String?
        /// The destination that folder is at.
        var destination: String?
        /// JPGs left out because their RAW is backed up.
        var jpgsOfRaws: Int
        var continuesLastBackup: Bool
        var isSplit: Bool
        var blocks: [BlockOutput]
        var backedUpIn: [Place]
        var files: [FileOutput]?
    }

    private struct ScanOutput: Encodable {
        var card: String
        var destination: String?
        var new: Int
        var backedUp: Int
        var other: Int
        var unchecked: [Unchecked]
        /// Folders at the check locations that could not be read.
        var unreadFolders: [String]
        var days: [DayOutput]
    }

    private struct PlanOutput: Encodable {
        struct Folder: Encodable {
            var path: String
            var exists: Bool
            var files: Int
            var bytes: Int64
        }

        struct Failure: Encodable {
            var file: String
            var reason: String
        }

        var card: String
        var destination: String
        var freeBytes: Int64
        var files: Int
        var bytes: Int64
        var cameraSubfolders: Bool
        var folders: [Folder]
        var unchecked: [Unchecked]
        /// `false` for a preview.
        var ran: Bool
        var copied: Int?
        var failures: [Failure]?
        var cancelled: Bool?
    }

    // MARK: Commands

    private static let scanOptions: Set<String> = ["to", "skip"]
    private static let scanFlags: Set<String> = ["skip-check", "jpgs-of-raws", "no-jpgs-of-raws"]

    func scan(_ raw: [String]) async throws {
        let arguments = try Arguments(raw, options: Self.scanOptions, flags: Self.scanFlags.union(["files"]))
        let (model, card, unchecked) = try await scannedModel(arguments)
        let days = model.days.map { describe($0, in: model, withFiles: arguments.has("files")) }
        let result = ScanOutput(
            card: card.url.path,
            destination: model.destination?.path,
            new: days.reduce(0) { $0 + $1.new },
            backedUp: days.reduce(0) { $0 + $1.backedUp },
            other: days.reduce(0) { $0 + $1.other },
            unchecked: unchecked,
            unreadFolders: model.scan?.sources.flatMap(\.index.unreadFolders) ?? [],
            days: days
        )
        if arguments.has("json") { return try printJSON(result) }

        output("\(card.name): \(result.new) new, \(result.backedUp) backed up, \(result.other) other")
        for day in model.days {
            let place = day.newFiles.isEmpty ? day.backedUpNote : day.countsNote
            output("\(day.id)  \(place)  \(Format.timeRange(day.files.map(\.file)))")
            guard model.isTicked(day: day) else { continue }
            if model.isSplit(day) {
                for block in day.clusters.indices {
                    let key = ShootKey(day: day.day, block: block)
                    let name = model.folderName(for: day.day, target: model.target(for: key))
                    output("  \(day.id)#\(block + 1)  \(Self.files(day.clusters[block].files.count)) → \(name)")
                }
            } else {
                // A folder at another destination than the selected one shows where it is.
                let url = model.folderURL(for: ShootKey(day: day.day))
                let isElsewhere = url.map { !Self.isInside($0.path, model.destination?.path) } ?? false
                let place = isElsewhere ? "  in \(url?.deletingLastPathComponent().path ?? "")" : ""
                output("  → \(model.folderName(for: day))\(place)\(model.continuedDayIDs.contains(day.id) ? "  (continues the last backup)" : "")")
            }
            if arguments.has("files") {
                for file in day.files { output("    \(file.reason.rawValue)  \(file.file.relativePath)  \(Format.bytes(file.file.size))") }
            }
        }
    }

    func backup(_ raw: [String]) async throws {
        let arguments = try Arguments(
            raw,
            options: Self.scanOptions.union([
                "days", "include", "exclude", "title", "name", "folder", "join", "split", "merge", "separate",
            ]),
            flags: Self.scanFlags.union(["all", "none", "camera-subfolders", "no-camera-subfolders", "eject", "run"])
        )
        let (model, card, unchecked) = try await scannedModel(arguments)
        guard let destination = model.destination else {
            throw CLIError(message: "No destination is set, pick one with --to.")
        }
        guard Self.isFolder(destination) else {
            throw CLIError(message: "\(destination.path) is not available. Is its volume mounted?")
        }
        if arguments.has("eject"), card.isFixture {
            throw CLIError(message: "\(card.url.path) is not a card, so it can't be ejected.")
        }

        try select(arguments, in: model)
        try arrange(arguments, in: model)
        if arguments.has("camera-subfolders") { model.cameraSubfolders = true }
        if arguments.has("no-camera-subfolders") { model.cameraSubfolders = false }

        let plan = model.plan
        var result = PlanOutput(
            card: card.url.path,
            destination: destination.path,
            freeBytes: dependencies.freeSpace.freeBytes(at: destination),
            files: plan.fileCount,
            bytes: plan.totalBytes,
            cameraSubfolders: model.cameraSubfolders,
            folders: plan.folders.map {
                .init(path: $0.url.path, exists: Self.isFolder($0.url), files: $0.files.count, bytes: $0.totalBytes)
            },
            unchecked: unchecked,
            ran: false
        )

        guard arguments.has("run"), !plan.jobs.isEmpty else {
            if arguments.has("json") { return try printJSON(result) }
            if plan.jobs.isEmpty { return output("Nothing to back up.") }
            describe(result)
            return output("Preview only, nothing was copied. Add --run to copy.")
        }
        // Unchecked means unknown, not new: copying now could duplicate a whole backup.
        if !unchecked.isEmpty {
            let names = unchecked.map(\.name)
            throw CLIError(message: """
                \(names.joined(separator: ", ")) could not be checked, so files may be backed up there already. \
                Fix that, or go ahead without with \(names.map { "--skip \"\($0)\"" }.joined(separator: " ")).
                """)
        }

        if !arguments.has("json") { describe(result) }
        await withProgress({ model.progress.map { progress in
            Self.progressLine(
                files: progress.filesDone, of: progress.filesTotal, fraction: progress.fraction,
                speed: model.bytesPerSecond, left: model.secondsRemaining
            )
        } }, cancel: model.cancel) {
            model.startBackup()
            await model.settle()
        }

        if let shortfall = model.shortfall {
            throw CLIError(message: """
                Not enough space on \(shortfall.destination.path): \(Format.bytes(shortfall.requiredBytes)) needed, \
                \(Format.bytes(shortfall.freeBytes)) free. Nothing was copied.
                """)
        }
        guard let outcome = model.result else { throw CLIError(message: "The backup did not start.") }
        let done = outcome.cancelled ? (model.progress?.filesDone ?? 0) : plan.fileCount
        result.ran = true
        result.copied = max(0, done - outcome.failures.count)
        result.failures = outcome.failures.map { .init(file: $0.file, reason: $0.reason) }
        result.cancelled = outcome.cancelled
        if arguments.has("json") {
            try printJSON(result)
        } else {
            output("Copied and verified \(result.copied ?? 0) of \(Self.files(plan.fileCount)).")
        }
        for failure in outcome.failures { note("failed: \(failure.file): \(failure.reason)") }
        if outcome.cancelled { throw CLIError(message: "Cancelled.", code: 130) }
        if !outcome.failures.isEmpty {
            throw CLIError(message: "\(Self.files(outcome.failures.count)) not copied. Run the same command again to retry.")
        }
        if arguments.has("eject") { try await eject(card) }
    }

    static func progressLine(files: Int, of total: Int, fraction: Double, speed: Double, left: TimeInterval?) -> String {
        ["\(files) of \(total) files", "\(Int(fraction * 100))%", Format.speed(speed), Format.timeLeft(left)]
            .compactMap(\.self).joined(separator: " · ")
    }

    private static func isInside(_ path: String, _ folder: String?) -> Bool {
        folder.map { path.hasPrefix($0 + "/") } ?? false
    }

    private func describe(_ plan: PlanOutput) {
        let isSpread = plan.folders.contains { !Self.isInside($0.path, plan.destination) }
        output("\(Self.files(plan.files)), \(Format.bytes(plan.bytes))" + (isSpread ? "" : " → \(plan.destination) (\(Format.bytes(plan.freeBytes)) free)"))
        for folder in plan.folders {
            let name = isSpread ? folder.path : (folder.path as NSString).lastPathComponent
            output("  \(name)  \(Self.files(folder.files))  \(Format.bytes(folder.bytes))  \(folder.exists ? "existing folder" : "new folder")")
        }
        if plan.cameraSubfolders { output("  One subfolder per camera.") }
    }

    // MARK: Scan

    /// Scans the card and returns the model on its review screen, plus the locations that
    /// should have been checked but were not.
    private func scannedModel(_ arguments: Arguments) async throws -> (BackupModel, RemovableVolume, [Unchecked]) {
        try arguments.expect(atMost: 1)
        let model = makeModel(destination: try arguments.last("to").map(destination))
        let card = try await card(arguments.positionals.first, in: model)
        model.select(card)
        if arguments.has("jpgs-of-raws") { model.includesJPGsOfRaws = true }
        if arguments.has("no-jpgs-of-raws") { model.includesJPGsOfRaws = false }

        for name in arguments.all("skip") {
            let matches = model.locations.filter { $0.displayName == name || $0.sourceName == name || $0.detail == name }
            guard !matches.isEmpty else {
                throw CLIError(message: "No check location \"\(name)\". There are: \(model.locations.map(\.displayName).joined(separator: ", ")).")
            }
            for location in matches where !model.isDisabled(location) { model.toggleLocation(location) }
        }

        let skipCheck = arguments.has("skip-check")
        await withProgress({
            guard case let .scanning(event?) = model.phase else { return nil }
            return "Scanning: \(event.count) files, \(event.detail)"
        }, cancel: model.cancel) {
            model.startScan(skipCheck: skipCheck)
            await model.settle()
        }
        switch model.phase {
        case .review: break
        case let .failed(error): throw error
        default: throw CLIError(message: "Cancelled.", code: 130)
        }

        let unchecked = skipCheck ? [] : uncheckedLocations(model)
        for location in unchecked { note("warning: \(location.name) was not checked: \(location.reason)") }
        for unread in model.unreadNotes { note("warning: \(unread) Photos stored there look new.") }
        for missed in model.missedDestinations {
            note("warning: \(missed.destination.url.path) is not connected. It has the RAWs of \(missed.days) day\(missed.days == 1 ? "" : "s").")
        }
        return (model, card, unchecked)
    }

    private func uncheckedLocations(_ model: BackupModel) -> [Unchecked] {
        let sources = model.scan?.sources ?? []
        let active = model.locations.filter { !model.isDisabled($0) }
        // Fallback paths stand in for the NAS when it is offline.
        let hasFallback = active.contains { location in
            location.isFallback && sources.contains { $0.name == location.sourceName && $0.succeeded }
        }
        return active.compactMap { location in
            if location.isNAS, hasFallback { return nil }
            guard let source = sources.first(where: { $0.name == location.sourceName }) else {
                // Without a password the NAS is left out of the scan altogether.
                return location.isNAS ? Unchecked(name: location.displayName, reason: "its login could not be read") : nil
            }
            return source.succeeded ? nil : Unchecked(name: location.displayName, reason: source.errorDescription ?? "unknown error")
        }
    }

    private func describe(_ day: ReviewDay, in model: BackupModel, withFiles: Bool) -> DayOutput {
        let dates = day.files.compactMap { $0.file.captureDate ?? $0.file.modificationDate }
        let isSplit = model.isSplit(day)
        return DayOutput(
            day: day.id,
            new: day.newFiles.count,
            backedUp: day.backedUpCount,
            other: day.otherCount,
            newBytes: day.newFiles.reduce(0) { $0 + $1.file.size },
            selected: day.files.count { model.isTicked($0) },
            kinds: Dictionary(uniqueKeysWithValues: day.kindCounts.map { ($0.kind.rawValue, $0.count) }),
            from: dates.min(),
            to: dates.max(),
            folder: isSplit ? nil : model.folderName(for: day),
            destination: isSplit ? nil : model.folderURL(for: ShootKey(day: day.day))?.deletingLastPathComponent().path,
            jpgsOfRaws: day.rawBackedUpCount,
            continuesLastBackup: model.continuedDayIDs.contains(day.id),
            isSplit: isSplit,
            blocks: day.clusters.enumerated().map { block, cluster in
                BlockOutput(
                    key: "\(day.id)#\(block + 1)",
                    files: cluster.files.count,
                    from: cluster.start,
                    to: cluster.end,
                    cardFolder: cluster.title,
                    folder: isSplit
                        ? model.folderName(for: day.day, target: model.target(for: ShootKey(day: day.day, block: block)))
                        : nil
                )
            },
            backedUpIn: day.places.map { .init(location: $0.location, folder: $0.folder.path, files: $0.count) },
            files: withFiles ? day.files.map {
                FileOutput(
                    path: $0.file.relativePath,
                    bytes: $0.file.size,
                    date: $0.file.captureDate ?? $0.file.modificationDate,
                    camera: $0.file.camera,
                    status: $0.reason.rawValue,
                    selected: model.isTicked($0)
                )
            } : nil
        )
    }

    // MARK: Which files

    private func select(_ arguments: Arguments, in model: BackupModel) throws {
        let bases = [arguments.has("all"), arguments.has("none"), !arguments.all("days").isEmpty]
        guard bases.count(where: \.self) <= 1 else { throw CLIError.usage("Use only one of --all, --none and --days.") }
        if arguments.has("all") { model.setTickedAll(true, includingOther: true) }
        if arguments.has("none") { model.setTickedAll(false) }
        if !arguments.all("days").isEmpty {
            let days = try list(arguments.all("days")).map { try day($0, in: model) }
            model.setTickedAll(false)
            for day in days { model.setTicked(day: day, true) }
        }
        for (option, isOn) in [("include", true), ("exclude", false)] {
            for pattern in arguments.all(option) {
                let files = model.days.flatMap(\.files).filter { Self.matches($0.file, pattern) }
                guard !files.isEmpty else { throw CLIError(message: "No file matches \"\(pattern)\".") }
                for file in files { model.setTicked(file, isOn) }
            }
        }
    }

    /// `*.MOV`, `IMG_01*` or `DCIM/100CANON/*`: against the name or the path on the card.
    static func matches(_ file: MediaFile, _ pattern: String) -> Bool {
        [file.url.lastPathComponent, file.relativePath].contains { (path: String) in fnmatch(pattern, path, FNM_CASEFOLD) == 0 }
    }

    // MARK: Which folders

    private func arrange(_ arguments: Arguments, in model: BackupModel) throws {
        for id in list(arguments.all("merge")) { model.merge(try day(id, in: model)) }
        for id in list(arguments.all("split")) {
            let day = try day(id, in: model)
            guard model.isSplit(day) || model.canSplit(day) else {
                throw CLIError(message: "\(id) has no gap of 30 minutes to split at.")
            }
            model.split(day)
        }
        for id in list(arguments.all("separate")) { model.setTitle("", for: try day(id, in: model)) }
        /// Joined days, oldest first, under each of them.
        var joined: [ShootKey: [ShootKey]] = [:]
        for value in arguments.all("join") {
            let days = value == "all"
                ? model.days.filter { model.isTicked(day: $0) && !model.isSplit($0) }
                : try list([value]).map { try day($0, in: model) }
            if value != "all", days.count < 2 { throw CLIError.usage("--join needs at least two days.") }
            if let split = days.first(where: model.isSplit) {
                throw CLIError(message: "\(split.id) is split. Add --merge \(split.id) to join it.")
            }
            let keys = Set(days.map { ShootKey(day: $0.day) }.flatMap { joined[$0] ?? [$0] })
            let group = model.days.map { ShootKey(day: $0.day) }.filter(keys.contains)
            for key in group { joined[key] = group }
            join(group, in: model)
        }
        for value in arguments.all("title") {
            let (keys, title) = try target(value, in: model)
            for key in keys {
                let group = joined[key] ?? [key]
                // Joined days share a name, so the first of them gives the date.
                let target = group.count == 1
                    ? FolderTarget.new(title: title)
                    : .named(model.folderName(for: group[0].day, target: .new(title: title)))
                for member in group { model.setTarget(target, for: member) }
            }
        }
        for value in arguments.all("folder") {
            let (keys, name) = try target(value, in: model)
            let url = try existingFolder(name, in: model)
            for key in keys.flatMap({ joined[$0] ?? [$0] }) { model.setExistingFolder(url, for: key) }
        }
        for value in arguments.all("name") {
            let (keys, name) = try target(value, in: model)
            guard !name.isEmpty else { throw CLIError.usage("--name needs a folder name.") }
            for key in keys.flatMap({ joined[$0] ?? [$0] }) { model.setName(name, for: key) }
        }
    }

    /// Give days one folder: the first one any of them already has or is named after,
    /// otherwise a new one dated after the first day.
    private func join(_ keys: [ShootKey], in model: BackupModel) {
        guard keys.count > 1 else { return }
        let named = keys.lazy.map { model.target(for: $0) }.first { $0 != .new(title: "") }
        var target = named ?? .new(title: "")
        if case .new = target { target = .named(model.folderName(for: keys[0].day, target: target)) }
        for key in keys { model.setTarget(target, for: key) }
    }

    /// `2026-12-20=Paris`, `2026-12-20#2=Paris`, or just `Paris` for every selected day.
    private func target(_ value: String, in model: BackupModel) throws -> ([ShootKey], String) {
        guard let match = value.wholeMatch(of: /(\d{4}-\d{2}-\d{2}|unknown)(?:#(\d+))?=(.*)/) else {
            let keys = model.days.filter { model.isTicked(day: $0) }.flatMap { day -> [ShootKey] in
                guard model.isSplit(day) else { return [ShootKey(day: day.day)] }
                return day.clusters.indices.map { ShootKey(day: day.day, block: $0) }
            }
            return (keys, value)
        }
        let day = try day(String(match.1), in: model)
        guard model.isTicked(day: day) else { throw CLIError(message: "\(day.id) has no selected files, so it gets no folder.") }
        let name = String(match.3)
        guard let number = match.2.flatMap({ Int($0) }) else {
            guard !model.isSplit(day) else {
                throw CLIError(message: "\(day.id) is split. Name its blocks \(day.id)#1 to #\(day.clusters.count), or add --merge \(day.id).")
            }
            return ([ShootKey(day: day.day)], name)
        }
        guard model.isSplit(day) else { throw CLIError(message: "\(day.id) is not split. Add --split \(day.id).") }
        guard day.clusters.indices.contains(number - 1) else {
            throw CLIError(message: "\(day.id) has \(day.clusters.count) blocks, not \(number).")
        }
        return ([ShootKey(day: day.day, block: number - 1)], name)
    }

    private func existingFolder(_ name: String, in model: BackupModel) throws -> URL {
        // The selected destination is the first one.
        let url = name.hasPrefix("/") || name.hasPrefix("~")
            ? Self.url(name)
            : model.reachableDestinations.map { $0.url(ofFolder: name) }.first(where: Self.isFolder)
        guard let url, !name.isEmpty, Self.isFolder(url) else {
            throw CLIError(message: "There is no folder \"\(name)\" at a destination. Use --title for a new one.")
        }
        return url
    }

    private func day(_ id: String, in model: BackupModel) throws -> ReviewDay {
        if let day = model.day(withID: id) { return day }
        throw CLIError(message: "No files from \(id) on the card. It has: \(model.days.map(\.id).joined(separator: ", ")).")
    }

    /// Values given as `a,b` or by repeating the option.
    private func list(_ values: [String]) -> [String] {
        values.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
