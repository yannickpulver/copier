import CopierCore
import Foundation

/// The `copier` command. It drives the same models as the windows, so a backup from the
/// command line picks the same files and folders as one from the app.
@MainActor
final class CommandLineTool {
    static let commands: Set<String> = [
        "cards", "locations", "folders", "scan", "backup", "sync", "eject", "settings", "nas", "log",
        "version", "--version", "help", "--help", "-h",
    ]

    let dependencies: BackupDependencies
    let log: TransferLog
    let keychain: KeychainStore
    let version: String
    /// Results, on stdout.
    let output: (String) -> Void
    /// Warnings and progress, on stderr.
    let note: (String) -> Void
    /// Registers or removes the login item.
    let setLoginItem: (Bool) -> Void
    /// Set while something runs that can be stopped.
    var cancelWork: (() -> Void)?

    var settings: SettingsStore { dependencies.settings }

    init(
        dependencies: BackupDependencies,
        log: TransferLog,
        keychain: KeychainStore = KeychainStore(),
        version: String = "dev",
        output: @escaping (String) -> Void,
        note: @escaping (String) -> Void,
        setLoginItem: @escaping (Bool) -> Void = { _ in }
    ) {
        self.dependencies = dependencies
        self.log = log
        self.keychain = keychain
        self.version = version
        self.output = output
        self.note = note
        self.setLoginItem = setLoginItem
    }

    /// Runs one command and returns the exit code: 0 done, 1 failed, 2 wrong usage, 130 cancelled.
    func run(_ arguments: [String]) async -> Int32 {
        let command = arguments.first ?? "help"
        let rest = Array(arguments.dropFirst())
        if rest.contains("--help") || rest.contains("-h") {
            output(Self.help)
            return 0
        }
        do {
            switch command {
            case "cards": try await cards(rest)
            case "locations": try await locations(rest)
            case "folders": try folders(rest)
            case "scan": try await scan(rest)
            case "backup": try await backup(rest)
            case "sync": try await sync(rest)
            case "eject": try await eject(rest)
            case "settings": try changeSettings(rest)
            case "nas": try await nas(rest)
            case "log": try showLog(rest)
            case "version", "--version": output(version)
            case "help", "--help", "-h": output(Self.help)
            default: throw CLIError.usage("Unknown command \"\(command)\".")
            }
            return 0
        } catch let error as CLIError {
            note("error: \(error.message)")
            return error.code
        } catch {
            note("error: \(error.localizedDescription)")
            return 1
        }
    }

    /// Ctrl-C: stop the running work cleanly. `false` when nothing is running.
    func interrupt() -> Bool {
        guard let cancelWork else { return false }
        cancelWork()
        return true
    }

    // MARK: - Output

    func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Local time, so a date reads the same as the day it is listed under.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        output(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    /// Runs `work` and reports `status` every ten seconds, so a long copy shows life
    /// without flooding a log.
    func withProgress(_ status: @escaping () -> String?, cancel: @escaping () -> Void, _ work: () async -> Void) async {
        cancelWork = cancel
        let ticker = Task {
            while (try? await Task.sleep(for: .seconds(10))) != nil {
                if let line = status() { note(line) }
            }
        }
        await work()
        ticker.cancel()
        cancelWork = nil
    }

    static func files(_ count: Int) -> String { "\(count) file\(count == 1 ? "" : "s")" }

    // MARK: - Paths

    static func url(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    }

    static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// A folder by path, or a saved destination by the name of its last folder.
    func destination(_ value: String) throws -> URL {
        if !value.contains("/") {
            let named = settings.transferDestinations.filter { ($0 as NSString).lastPathComponent == value }
            if named.count == 1 { return URL(fileURLWithPath: named[0]) }
            if named.count > 1 {
                throw CLIError(message: "Several destinations are called \"\(value)\": \(named.joined(separator: ", ")).")
            }
        }
        return Self.url(value)
    }

    // MARK: - Cards

    private struct CardOutput: Encodable {
        var name: String
        var path: String
        var totalBytes: Int64
        var freeBytes: Int64
    }

    func makeModel(destination: URL? = nil) -> BackupModel {
        BackupModel(dependencies: dependencies, destination: destination, remembersChoices: false)
    }

    /// The card called `name`, any folder at that path, or the only card that is inserted.
    func card(_ name: String?, in model: BackupModel) async throws -> RemovableVolume {
        await model.refreshCards()
        let cards = model.cards
        guard let name else {
            if cards.count == 1 { return cards[0] }
            if cards.isEmpty { throw CLIError(message: "No card is inserted.") }
            throw CLIError(message: "Several cards are inserted, name one: \(cards.map(\.name).joined(separator: ", ")).")
        }
        let url = Self.url(name)
        if let card = cards.first(where: { $0.name == name || $0.url.standardizedFileURL.path == url.path }) { return card }
        // A copied card or any other folder works too; it just can't be ejected.
        if Self.isFolder(url) { return RemovableVolume(name: url.lastPathComponent, url: url, isFixture: true) }
        throw CLIError(message: "No card or folder \"\(name)\".")
    }

    private func cards(_ raw: [String]) async throws {
        let arguments = try Arguments(raw)
        try arguments.expect(atMost: 0)
        let model = makeModel()
        await model.refreshCards()
        if arguments.has("json") {
            return try printJSON(model.cards.map {
                CardOutput(name: $0.name, path: $0.url.path, totalBytes: $0.totalBytes, freeBytes: $0.freeBytes)
            })
        }
        if model.cards.isEmpty { return output("No card is inserted.") }
        for card in model.cards {
            output("\(card.name)  \(card.url.path)  \(Format.bytes(card.totalBytes - card.freeBytes)) used")
        }
    }

    private func eject(_ raw: [String]) async throws {
        let arguments = try Arguments(raw)
        try arguments.expect(atMost: 1)
        try await eject(card(arguments.positionals.first, in: makeModel()))
    }

    func eject(_ card: RemovableVolume) async throws {
        guard !card.isFixture else { throw CLIError(message: "\(card.url.path) is not a card, so it can't be ejected.") }
        let eject = dependencies.eject
        try await Task.detached { try eject(card.url) }.value
        note("Ejected \(card.name).")
    }

    // MARK: - Locations

    private struct LocationsOutput: Encodable {
        struct Location: Encodable {
            var name: String
            var detail: String
            var fallbackOnly: Bool
            var reachable: Bool
        }

        struct Destination: Encodable {
            var path: String
            var available: Bool
            var selected: Bool
            var freeBytes: Int64?
        }

        var checkLocations: [Location]
        var destinations: [Destination]
    }

    private func locations(_ raw: [String]) async throws {
        let arguments = try Arguments(raw)
        try arguments.expect(atMost: 0)
        let model = makeModel()
        await model.checkLocations()
        let result = LocationsOutput(
            checkLocations: model.locations.map {
                .init(name: $0.displayName, detail: $0.detail, fallbackOnly: $0.isFallback, reachable: $0.reachable ?? false)
            },
            destinations: settings.transferDestinations.map { path in
                let url = URL(fileURLWithPath: path)
                let available = Self.isFolder(url)
                return .init(
                    path: path,
                    available: available,
                    selected: path == model.destination?.path,
                    freeBytes: available ? dependencies.freeSpace.freeBytes(at: url) : nil
                )
            }
        )
        if arguments.has("json") { return try printJSON(result) }
        output("Checked for existing backups:")
        for location in result.checkLocations {
            let state = location.reachable ? "ok" : "not reachable"
            output("  \(location.name)  \(location.detail)  \(state)\(location.fallbackOnly ? "  (only when the NAS is offline)" : "")")
        }
        output("Back up to:")
        for destination in result.destinations {
            let state = destination.freeBytes.map { "\(Format.bytes($0)) free" } ?? "not available"
            output("  \(destination.path)  \(state)\(destination.selected ? "  (default)" : "")")
        }
    }

    /// The folders a backup can be added to.
    private func folders(_ raw: [String]) throws {
        let arguments = try Arguments(raw)
        try arguments.expect(atMost: 1)
        guard let folder = try arguments.positionals.first.map(destination) ?? makeModel().destination else {
            throw CLIError(message: "No destination is set.")
        }
        guard Self.isFolder(folder) else { throw CLIError(message: "\(folder.path) is not available.") }
        let names = dependencies.existingFolders(folder)
        if arguments.has("json") { return try printJSON(names) }
        names.forEach(output)
    }

    // MARK: - Log

    private func showLog(_ raw: [String]) throws {
        let arguments = try Arguments(raw, options: ["last"])
        try arguments.expect(atMost: 0)
        guard let count = Int(arguments.last("last") ?? "20"), count > 0 else {
            throw CLIError.usage("--last needs a number.")
        }
        let text = (try? String(contentsOf: log.fileURL, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").dropFirst().suffix(count)
        guard arguments.has("json") else {
            note(log.fileURL.path)
            return lines.forEach { output(String($0)) }
        }
        let columns = TransferLog.header.split(whereSeparator: \.isWhitespace).map(String.init)
        try printJSON(lines.map { line in
            Dictionary(zip(columns, line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init))) { first, _ in first }
        })
    }
}
