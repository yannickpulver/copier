@testable import CopierCore
import Foundation
import XCTest

final class TransferLogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TransferLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func lines(_ log: TransferLog) throws -> [[String]] {
        try String(contentsOf: log.fileURL, encoding: .utf8)
            .split(separator: "\n")
            .map { $0.components(separatedBy: "\t") }
    }

    func testFirstRecordWritesHeaderThenAppends() throws {
        let log = TransferLog(fileURL: root.appendingPathComponent("logs/transfers.tsv"))
        log.record(.backup, source: URL(fileURLWithPath: "/Volumes/SD/a.jpg"), destination: URL(fileURLWithPath: "/NAS/a.jpg"), bytes: 10)
        log.record(.sync, source: URL(fileURLWithPath: "/x/b\tc.mov"), destination: URL(fileURLWithPath: "/y/b.mov"), bytes: 20)

        let rows = try lines(log)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0], ["date", "kind", "source", "destination", "bytes"])
        XCTAssertEqual(Array(rows[1].dropFirst()), ["backup", "/Volumes/SD/a.jpg", "/NAS/a.jpg", "10"])
        XCTAssertEqual(Array(rows[2].dropFirst()), ["sync", "/x/b c.mov", "/y/b.mov", "20"])
        XCTAssertNotNil(ISO8601DateFormatter().date(from: rows[1][0]))
    }

    func testTransferServiceLogsFinalNameAfterCollision() async throws {
        let source = root.appendingPathComponent("card/IMG_1.JPG")
        let destination = root.appendingPathComponent("backup/2026.12.03")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: destination.appendingPathComponent("IMG_1.JPG"))

        let log = TransferLog(fileURL: root.appendingPathComponent("transfers.tsv"))
        let file = MediaFile(name: "IMG_1.JPG", url: source, relativePath: "IMG_1.JPG", size: 3, isMedia: true)
        let result = await TransferService(log: log).copy(jobs: [CopyJob(file: file, destinationFolder: destination)])

        XCTAssertTrue(result.failures.isEmpty)
        let rows = try lines(log)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1][2], source.path)
        XCTAssertEqual(rows[1][3], destination.appendingPathComponent("IMG_1_1.JPG").path)
    }

    func testFolderSyncLogsCopiedFiles() async throws {
        let sourceRoot = root.appendingPathComponent("src")
        let target = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: sourceRoot.appendingPathComponent("day"), withIntermediateDirectories: true)
        let url = sourceRoot.appendingPathComponent("day/clip.mov")
        try Data("abc".utf8).write(to: url)

        let log = TransferLog(fileURL: root.appendingPathComponent("transfers.tsv"))
        let file = SyncFile(relativePath: "day/clip.mov", url: url, name: "clip.mov", size: 3, modificationDate: nil)
        await FolderSync.copy(files: [file], destinationRoot: target, log: log)

        let rows = try lines(log)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Array(rows[1].dropFirst()), ["sync", url.path, target.appendingPathComponent("day/clip.mov").path, "3"])
    }
}
