import Foundation

/// Append-only record of every file Copier copied: when, from where, to where.
///
/// One tab-separated line per file, written right after the file landed, so the log
/// stays complete even when the app quits mid-transfer:
///
///     2026-12-03T14:22:05+01:00	backup	/Volumes/SD/DCIM/100MSDCF/DSC0001.ARW	/Volumes/Photos/2026/2026.12.03/DSC0001.ARW	24117248
///
/// Opens in Numbers, greps well and needs no quoting for paths with commas.
public final class TransferLog: @unchecked Sendable {
    /// What wrote the line.
    public enum Kind: String, Sendable {
        /// SD card backup (Review → Back up).
        case backup
        /// Folder Sync.
        case sync
    }

    public static let header = "date\tkind\tsource\tdestination\tbytes\n"

    /// `~/Library/Logs/Copier/transfers.tsv`, where Console.app also finds it.
    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Copier/transfers.tsv")
    }

    public let fileURL: URL
    private let lock = NSLock()
    private let dateFormatter: ISO8601DateFormatter

    public init(fileURL: URL = TransferLog.defaultFileURL) {
        self.fileURL = fileURL
        dateFormatter = ISO8601DateFormatter()
        dateFormatter.timeZone = .current
    }

    /// Record one copied file. Never throws: a log that can't be written must not fail a copy.
    public func record(_ kind: Kind, source: URL, destination: URL, bytes: Int64, at date: Date = Date()) {
        let line = [
            dateFormatter.string(from: date),
            kind.rawValue,
            Self.clean(source.path),
            Self.clean(destination.path),
            String(bytes),
        ].joined(separator: "\t") + "\n"

        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        if !manager.fileExists(atPath: fileURL.path) {
            try? manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            manager.createFile(atPath: fileURL.path, contents: Data(Self.header.utf8))
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// Tabs and newlines would break the columns.
    private static func clean(_ path: String) -> String {
        path.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
}
