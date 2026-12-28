import Foundation
import Testing
@testable import CopierCore

@Suite("RawMatch")
struct RawMatchTests {
    private func file(_ name: String, _ size: Int64, _ day: Int = 31, month: Int = 10) -> MediaFile {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: month, day: day, hour: 15))
        return MediaFile(name: name, url: URL(fileURLWithPath: "/card/\(name)"), relativePath: name, size: size, modificationDate: date, isMedia: true)
    }

    private func index(_ entries: [(String, Int64, String)]) -> LocationIndex {
        var index = LocationIndex()
        for (name, size, folder) in entries { index.add(FileKey(name: name, size: size), folder: URL(fileURLWithPath: folder)) }
        return index
    }

    @Test("a JPG finds the dated folder of its RAW, also inside a camera folder")
    func jpgFindsRaw() {
        let jpg = file("XT5Y7240.JPG", 20)
        let match = RawMatch(files: [jpg, file("XT5Y9999.JPG", 20)], index: index([("XT5Y7240.RAF", 45_000_000, "/nas/2026.10.31 - Bern/X-T5")]))
        #expect(match.rawFolders.mapValues { $0.map(\.path) } == [jpg.url: ["/nas/2026.10.31 - Bern"]])
        #expect(match.edited.isEmpty)
    }

    @Test("a RAW with new metadata is the same photo, one with other content is not")
    func editedRaw() {
        let small = file("A.CR3", 37_002_586), big = file("B.CR3", 37_002_586)
        let match = RawMatch(files: [small, big], index: index([
            ("A.CR3", 36_999_504, "/nas/2026.10.31"),
            ("B.CR3", 36_000_000, "/nas/2026.10.31"),
        ]))
        #expect(match.edited.mapValues { $0.map(\.path) } == [FileKey(small): ["/nas/2026.10.31"]])
        #expect(match.rawFolders.isEmpty)
    }

    @Test("a reused camera name from another time or an undated folder does not count")
    func otherTimes() {
        let files = [file("A.CR3", 1000), file("A.JPG", 20)]
        for folder in ["/nas/2026.08.01", "/nas/2026.11.02", "/nas/Exports"] {
            let match = RawMatch(files: files, index: index([("A.CR3", 1001, folder)]))
            #expect(match.edited.isEmpty && match.rawFolders.isEmpty, "\(folder)")
        }
        // A trip folder is named for its first day.
        #expect(RawMatch(files: files, index: index([("A.CR3", 1001, "/nas/2026.10.19 - Trip")])).rawFolders.count == 1)
    }

    @Test("a video or a JPG with another size never counts as edited")
    func onlyRaws() {
        let match = RawMatch(files: [file("A.JPG", 1000), file("B.MOV", 1000)], index: index([
            ("A.JPG", 1001, "/nas/2026.10.31"), ("B.MOV", 1001, "/nas/2026.10.31"),
        ]))
        #expect(match.edited.isEmpty && match.rawFolders.isEmpty)
    }

    @Test("a scan reports edited RAWs as backed up and names the folder for their JPGs")
    func scan() async throws {
        let root = try TempDirectory()
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 15))!
        func write(_ path: String, _ size: Int) throws {
            let url = root.url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try write("card/DCIM/100TEST/A.CR3", 5000)
        try write("card/DCIM/100TEST/A.JPG", 100)
        try write("card/DCIM/100TEST/B.JPG", 200)
        try write("nas/2026.10.31 - Bern/A.CR3", 4000)

        let result = try await BackupScan().run(
            card: root.url.appendingPathComponent("card"),
            sources: [LocalPathSource(CheckPath(path: root.url.appendingPathComponent("nas").path))]
        )
        #expect(result.backedUp.map(\.name) == ["A.CR3"])
        #expect(Set(result.missing.map(\.name)) == ["A.JPG", "B.JPG"])
        #expect(result.rawFolders.map(\.key.lastPathComponent) == ["A.JPG"])
        #expect(result.rawFolders.values.first?.map(\.lastPathComponent) == ["2026.10.31 - Bern"])
    }
}
