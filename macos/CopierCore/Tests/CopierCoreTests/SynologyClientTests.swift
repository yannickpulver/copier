import Foundation
import Testing
@testable import CopierCore

/// Serves canned JSON and records every request.
final class CannedTransport: SynologyTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: [Data]]
    private(set) var requestedFolders: [String] = []
    private(set) var loginBodies: [String] = []

    /// - Parameter responses: folder path -> one JSON body per page.
    init(responses: [String: [Data]]) {
        self.responses = responses
    }

    func send(_ request: URLRequest) async throws -> Data {
        respond(to: request)
    }

    private func respond(to request: URLRequest) -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard let url = request.url else { return Self.failure }
        if url.path.hasSuffix("auth.cgi") {
            if let body = request.httpBody {
                loginBodies.append(String(decoding: body, as: UTF8.self))
            }
            return Data(#"{"success":true,"data":{"sid":"SID-1"}}"#.utf8)
        }

        let items = Self.serverQuery(of: url)
        let folder = items["folder_path"] ?? ""
        let offset = Int(items["offset"] ?? "0") ?? 0
        let limit = Int(items["limit"] ?? "0") ?? 0
        let dirsOnly = items["filetype"] == "dir"
        requestedFolders.append("\(folder)@\(offset)\(dirsOnly ? "[dirs]" : "")")

        guard let pages = responses[folder] else { return Self.emptyPage }
        let page = offset / max(limit, 1)
        return page < pages.count ? pages[page] : Self.emptyPage
    }

    /// The query as a web server reads it, which is not how `URLComponents` does: a `+` is
    /// a space, and `;` may separate fields like `&`.
    private static func serverQuery(of url: URL) -> [String: String] {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        var fields: [String: String] = [:]
        for pair in query.split(whereSeparator: { $0 == "&" || $0 == ";" }) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
            fields[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        return fields
    }

    static let failure = Data(#"{"success":false,"error":{"code":119}}"#.utf8)
    static let emptyPage = Data(#"{"success":true,"data":{"files":[]}}"#.utf8)

    static func page(files: [(String, Int, Bool)], folder: String, mtime: Int = 0) -> Data {
        let entries = files.map { name, size, isDirectory in
            """
            {"name":"\(name)","path":"\(folder)/\(name)","isdir":\(isDirectory),"additional":{"size":\(size),"time":{"mtime":\(mtime)}}}
            """
        }
        return Data(#"{"success":true,"data":{"files":[\#(entries.joined(separator: ","))]}}"#.utf8)
    }
}

@Suite("SynologyClient")
struct SynologyClientTests {
    private let config = SynologyConfig(
        host: "nas.local",
        port: 5001,
        user: "user",
        password: "secret",
        secure: true,
        folders: ["/photo"]
    )

    @Test("login posts the credentials and stores the session id")
    func login() async throws {
        let transport = CannedTransport(responses: [:])
        let client = SynologyClient(config: config, transport: transport)
        try await client.login()
        #expect(await client.isLoggedIn)
        let body = try #require(transport.loginBodies.first)
        #expect(body.contains("api=SYNO.API.Auth"))
        #expect(body.contains("method=login"))
        #expect(body.contains("passwd=secret"))
        #expect(body.contains("session=FileStation"))
    }

    @Test("a rejected login throws nasUnreachable")
    func loginFails() async {
        final class Rejecting: SynologyTransport, @unchecked Sendable {
            func send(_ request: URLRequest) async throws -> Data { CannedTransport.failure }
        }
        let client = SynologyClient(config: config, transport: Rejecting())
        await #expect(throws: BackupError.self) { try await client.login() }
    }

    @Test("indexes files by name and size across paginated folders")
    func pagination() async throws {
        let transport = CannedTransport(responses: [
            "/photo": [
                CannedTransport.page(files: [("a.jpg", 10, false), ("b.jpg", 20, false)], folder: "/photo"),
                CannedTransport.page(files: [("c.jpg", 30, false)], folder: "/photo"),
            ]
        ])
        let client = SynologyClient(config: config, transport: transport, pageSize: 2)
        try await client.login()
        let index = try await client.index(folders: ["/photo"])

        #expect(index.count == 3)
        #expect(index.folders(for: FileKey(name: "c.jpg", size: 30))?.first?.path == "/photo")
        #expect(transport.requestedFolders == ["/photo@0", "/photo@2"])
    }

    /// Every character a folder name can hold that means something in a URL, plus accents
    /// both ways, an emoji, and `:` as the NAS stores it.
    static let oddNames = [
        "2026.10.22 - Bern Walk + Martine Denny", "C++ & more", "a;b", "a=b", "50% off", "100%25", "#1", "Who?", "a, b",
        "Rock'n'Roll!", "(x) [y] {z}", "a@b$c", "~tilde ^ `tick`", "Märku", "Ma\u{308}rku 2", "Rabbit – Edited", "🌲",
        "Walk w\u{F022} Steven", "two  spaces",
    ]

    @Test("a folder is found whatever its name", arguments: oddNames)
    func oddFolderNames(name: String) async throws {
        let folder = "/photo/\(name)"
        let transport = CannedTransport(responses: [
            "/photo": [CannedTransport.page(files: [(name, 0, true)], folder: "/photo")],
            folder: [CannedTransport.page(files: [("a.jpg", 1, false)], folder: folder)],
        ])
        let client = SynologyClient(config: config, transport: transport)
        try await client.login()

        let index = try await client.index(folders: ["/photo"])
        #expect(index.folders(for: FileKey(name: "a.jpg", size: 1))?.count == 1)
        _ = try await client.listFolders(in: folder)
        #expect(transport.requestedFolders == ["/photo@0", "\(folder)@0", "\(folder)@0[dirs]"])
    }

    @Test("a folder that errors out is skipped, the walk continues")
    func skipsFailingFolder() async throws {
        let transport = CannedTransport(responses: [
            "/photo": [CannedTransport.page(files: [("broken", 0, true), ("zz", 0, true)], folder: "/photo")],
            "/photo/zz": [CannedTransport.page(files: [("a.jpg", 1, false)], folder: "/photo/zz")],
        ])
        let client = SynologyClient(config: config, transport: transport)
        try await client.login()
        let index = try await client.index(folders: ["/photo"])
        #expect(index.count == 1)
        #expect(index.folders(for: FileKey(name: "a.jpg", size: 1))?.first?.path == "/photo/zz")
    }

    @Test("an unchanged folder with subfolders only fetches those")
    func cachedParent() async throws {
        let directory = try TempDirectory()
        let cacheFile = directory.url.appendingPathComponent("cache.json")
        let transport = CannedTransport(responses: [
            "/photo": [CannedTransport.page(files: [("2026.09.18", 0, true)], folder: "/photo", mtime: 100)],
            "/photo/2026.09.18": [CannedTransport.page(files: [("Sony", 0, true)], folder: "/photo/2026.09.18", mtime: 100)],
            "/photo/2026.09.18/Sony": [CannedTransport.page(files: [("a.jpg", 1, false)], folder: "/photo/2026.09.18/Sony", mtime: 100)],
        ])
        let client = SynologyClient(config: config, transport: transport)
        try await client.login()

        _ = try await client.index(folders: ["/photo"], cacheFile: cacheFile)
        let index = try await client.index(folders: ["/photo"], cacheFile: cacheFile)

        #expect(index.count == 1)
        #expect(transport.requestedFolders == [
            "/photo@0", "/photo/2026.09.18@0", "/photo/2026.09.18/Sony@0",
            "/photo@0", "/photo/2026.09.18@0[dirs]",
        ])
    }

    @Test("an unchanged folder without subfolders is not requested again")
    func cachedFolder() async throws {
        let directory = try TempDirectory()
        let cacheFile = directory.url.appendingPathComponent("cache.json")
        let shoot = CannedTransport.page(files: [("a.jpg", 1, false)], folder: "/photo/2026.09.18", mtime: 100)
        let transport = CannedTransport(responses: [
            "/photo": [CannedTransport.page(files: [("2026.09.18", 0, true)], folder: "/photo", mtime: 100)],
            "/photo/2026.09.18": [shoot],
        ])
        let client = SynologyClient(config: config, transport: transport)
        try await client.login()

        _ = try await client.index(folders: ["/photo"], cacheFile: cacheFile)
        let index = try await client.index(folders: ["/photo"], cacheFile: cacheFile)

        #expect(index.folders(for: FileKey(name: "a.jpg", size: 1))?.first?.path == "/photo/2026.09.18")
        #expect(transport.requestedFolders == [
            "/photo@0", "/photo/2026.09.18@0",
            "/photo@0",
        ])
    }
}
