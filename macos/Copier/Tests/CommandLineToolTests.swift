import CopierCore
import Foundation
import Testing

private struct NoDisks: DiskInfoProviding {
    func diskInfo(forMountPath path: String) async -> DiskInfo? { nil }
}

private final class FakeKeychain: KeychainBackend, @unchecked Sendable {
    var stored: String?
    func value(service: String, account: String) -> String? { stored }
    func set(_ value: String?, service: String, account: String) throws { stored = value }
}

/// A card with files on three days, a destination, and the command line tool on top.
@MainActor
private final class Fixture {
    let root: URL
    let settings = SettingsStore(defaults: InMemoryDefaults())
    let keychain = FakeKeychain()
    var output: [String] = []
    var notes: [String] = []

    var card: URL { root.appendingPathComponent("card") }
    var destination: URL { root.appendingPathComponent("destination") }
    var log: URL { root.appendingPathComponent("transfers.tsv") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("copier-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try write("card/DCIM/100TEST/A.JPG", size: 10, at: "2026-11-01 10:00")
        try write("card/DCIM/100TEST/B.JPG", size: 20, at: "2026-11-05 09:00")
        try write("card/DCIM/100TEST/C.MOV", size: 30, at: "2026-11-05 15:00")
        try write("card/DCIM/100TEST/D.JPG", size: 40, at: "2026-11-06 09:00")
        settings.transferDestinations = [destination.path]
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ path: String, size: Int, at date: String = "2026-11-01 10:00") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: size).write(to: url)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        try FileManager.default.setAttributes([.modificationDate: formatter.date(from: date)!], ofItemAtPath: url.path)
    }

    /// Runs a command on fresh output and returns its exit code.
    func run(_ arguments: String...) async -> Int32 {
        output = []
        notes = []
        let log = TransferLog(fileURL: log)
        let tool = CommandLineTool(
            dependencies: BackupDependencies(
                volumes: VolumeLister(diskInfo: NoDisks(), fixtureCard: card),
                settings: settings,
                transfer: TransferService(log: log),
                // No folder cache: it would land in the real caches folder.
                sources: { settings in settings.checkPaths.map { LocalPathSource($0) } }
            ),
            log: log,
            keychain: KeychainStore(service: "copier.tests.\(UUID().uuidString)", backend: keychain),
            output: { [unowned self] in output.append($0) },
            note: { [unowned self] in notes.append($0) }
        )
        return await tool.run(arguments)
    }

    func json() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(output.joined().utf8)) as? [String: Any])
    }

    /// Relative paths of every file under `folder`, sorted.
    func files(in folder: String = "destination") async throws -> [String] {
        try await FolderSync.walk(root.appendingPathComponent(folder)).map(\.relativePath).sorted()
    }
}

@MainActor
@Suite("CommandLineTool")
struct CommandLineToolTests {
    @Test("A backup without --run copies nothing")
    func previewOnly() async throws {
        let fixture = try Fixture()
        #expect(await fixture.run("backup", "--title", "Trip", "--json") == 0)
        let plan = try fixture.json()
        #expect(plan["files"] as? Int == 4)
        #expect(plan["ran"] as? Bool == false)
        #expect(try await fixture.files().isEmpty)
    }

    @Test("Titles, joined days and exclusions decide what goes where")
    func backupRuns() async throws {
        let fixture = try Fixture()
        #expect(await fixture.run(
            "backup", "--title", "2026-11-05=Trip", "--join", "2026-11-05,2026-11-06", "--exclude", "*.mov", "--run"
        ) == 0)
        #expect(try await fixture.files() == ["2026.11.01/A.JPG", "2026.11.05 - Trip/B.JPG", "2026.11.05 - Trip/D.JPG"])
        #expect(await fixture.run("log", "--last", "2") == 0)
        #expect(fixture.output.count == 2)
    }

    @Test("--name takes the folder name as it is and also finds an existing folder")
    func folderName() async throws {
        let fixture = try Fixture()
        try fixture.write("destination/Old/x.jpg", size: 1)
        #expect(await fixture.run(
            "backup", "--join", "2026-11-05,2026-11-06", "--name", "2026-11-05=Iceland", "--name", "2026-11-01=old", "--run"
        ) == 0)
        #expect(try await fixture.files() == ["Iceland/B.JPG", "Iceland/C.MOV", "Iceland/D.JPG", "Old/A.JPG", "Old/x.jpg"])
    }

    @Test("JPGs follow their RAWs to another destination, --to and --no-jpgs-of-raws change that")
    func jpgsOfRaws() async throws {
        let fixture = try Fixture()
        try fixture.write("nas/2026.11.01 - Walk/A.CR3", size: 500)
        let nas = fixture.root.appendingPathComponent("nas").path
        fixture.settings.transferDestinations = [fixture.destination.path, nas]
        fixture.settings.checkPaths = [CheckPath(path: nas)]

        #expect(await fixture.run("backup", "--no-jpgs-of-raws", "--json") == 0)
        #expect(try fixture.json()["files"] as? Int == 3)
        #expect(fixture.settings.includesJPGsOfRaws)
        #expect(await fixture.run("settings", "set", "jpgs-of-raws", "off") == 0)
        #expect(await fixture.run("backup", "--json") == 0)
        #expect(try fixture.json()["files"] as? Int == 3)
        #expect(await fixture.run("settings", "set", "jpgs-of-raws", "on") == 0)
        #expect(await fixture.run("backup", "--to", "destination", "--json") == 0)
        let folders = try #require(try fixture.json()["folders"] as? [[String: Any]])
        #expect(folders.allSatisfy { ($0["path"] as? String)?.hasPrefix(fixture.destination.path) == true })

        #expect(await fixture.run("scan") == 0)
        #expect(fixture.output.contains { $0.contains("2026.11.01 - Walk  in \(nas)") })
        #expect(await fixture.run("backup", "--run") == 0)
        #expect(try await fixture.files(in: "nas") == ["2026.11.01 - Walk/A.CR3", "2026.11.01 - Walk/A.JPG"])
        #expect(try await fixture.files().count == 3)
    }

    @Test("A split day takes one folder per block")
    func splitDay() async throws {
        let fixture = try Fixture()
        #expect(await fixture.run(
            "backup", "--days", "2026-11-05", "--split", "2026-11-05",
            "--title=2026-11-05#1=Morning", "--title=2026-11-05#2=Evening", "--run"
        ) == 0)
        #expect(try await fixture.files() == ["2026.11.05 - Evening/C.MOV", "2026.11.05 - Morning/B.JPG"])
    }

    @Test("--folder adds to an existing folder and refuses one that does not exist")
    func existingFolder() async throws {
        let fixture = try Fixture()
        try fixture.write("destination/Old/x.jpg", size: 1)
        #expect(await fixture.run("backup", "--none", "--include", "D.*", "--folder", "Nope", "--run") == 1)
        #expect(await fixture.run("backup", "--none", "--include", "D.*", "--folder", "Old", "--run") == 0)
        #expect(try await fixture.files() == ["Old/D.JPG", "Old/x.jpg"])
    }

    @Test("Nothing is copied while a check location can't be read, unless it is skipped")
    func uncheckedLocation() async throws {
        let fixture = try Fixture()
        fixture.settings.checkPaths = [CheckPath(path: fixture.root.appendingPathComponent("gone").path)]
        #expect(await fixture.run("backup", "--run") == 1)
        #expect(try await fixture.files().isEmpty)
        #expect(await fixture.run("backup", "--skip", "gone", "--run") == 0)
        #expect(try await fixture.files().count == 4)
    }

    @Test("A NAS without a readable login counts as unchecked")
    func nasWithoutLogin() async throws {
        let fixture = try Fixture()
        fixture.settings.synologyHost = "nas"
        fixture.settings.synologyFolders = ["/photo"]
        #expect(await fixture.run("backup", "--run") == 1)
        #expect(fixture.notes.last?.contains("--skip \"nas\"") == true)
        #expect(try await fixture.files().isEmpty)
    }

    @Test("One-off choices do not change the saved settings")
    func keepsSettings() async throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("other"), withIntermediateDirectories: true)
        let other = fixture.root.appendingPathComponent("other").path
        #expect(await fixture.run("backup", "--to", other, "--camera-subfolders", "--run") == 0)
        #expect(await fixture.run("sync", fixture.card.path, "--to", other, "--append-name", "--run") == 0)
        #expect(fixture.settings.transferDestinations == [fixture.destination.path])
        #expect(fixture.settings.selectedDestination == nil)
        #expect(fixture.settings.cameraSubfolders == false)
        #expect(fixture.settings.syncTarget == nil)
        #expect(fixture.settings.syncAppendSourceName == false)
    }

    @Test("Sync overwrites a file with another size only with --replace")
    func syncReplace() async throws {
        let fixture = try Fixture()
        try fixture.write("source/new.jpg", size: 1)
        try fixture.write("source/edited.jpg", size: 5)
        try fixture.write("destination/edited.jpg", size: 3)
        let source = fixture.root.appendingPathComponent("source").path
        func editedSize() throws -> Int? {
            let path = fixture.destination.appendingPathComponent("edited.jpg").path
            return try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int
        }

        #expect(await fixture.run("sync", source, "--to", "destination") == 0)
        #expect(try await fixture.files() == ["edited.jpg"])
        #expect(await fixture.run("sync", source, "--to", "destination", "--run") == 0)
        #expect(try await fixture.files() == ["edited.jpg", "new.jpg"])
        #expect(try editedSize() == 3)
        #expect(await fixture.run("sync", source, "--to", "destination", "--replace", "--run") == 0)
        #expect(try editedSize() == 5)
    }

    @Test("A typo is an error, not another backup")
    func wrongUsage() async throws {
        let fixture = try Fixture()
        #expect(await fixture.run("backup", "--titel", "x", "--run") == 2)
        #expect(await fixture.run("backup", "--all", "--none") == 2)
        #expect(await fixture.run("backup", "--days", "2020-01-01", "--run") == 1)
        #expect(await fixture.run("backp") == 2)
        #expect(try await fixture.files().isEmpty)
    }

    @Test("A password is only taken as a 1Password reference and never printed")
    func password() async throws {
        let fixture = try Fixture()
        #expect(await fixture.run("settings", "set", "nas-password", "hunter2") == 2)
        #expect(await fixture.run("settings", "set", "nas-password", "op://vault/nas/password") == 0)
        #expect(fixture.settings.synologyPassword == "op://vault/nas/password")
        #expect(await fixture.run("settings", "--json") == 0)
        #expect(!fixture.output.joined().contains("op://"))
        #expect(await fixture.run("nas", "remove") == 0)
        #expect(fixture.settings.synologyPassword == nil)
    }

    @Test("Lists in the settings can be edited")
    func settingsLists() async throws {
        let fixture = try Fixture()
        let path = fixture.card.path
        #expect(await fixture.run("settings", "add", "check-path", path, "--fallback") == 0)
        #expect(fixture.settings.checkPaths.map(\.fallbackOnly) == [true])
        #expect(await fixture.run("settings", "remove", "check-path", path) == 0)
        #expect(fixture.settings.checkPaths.isEmpty)
        #expect(await fixture.run("settings", "set", "destination", path) == 0)
        #expect(fixture.settings.selectedDestination == CommandLineTool.url(path).path)
    }
}
