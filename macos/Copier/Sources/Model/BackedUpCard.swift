import CopierCore
import Foundation

/// A folder that holds a day's photos.
struct BackupFolder: Identifiable, Sendable, Equatable {
    var url: URL
    /// `NAS` or `Desktop`.
    var place: String?
    /// `false` for a folder the NAS reports but this Mac has no path to.
    var isOpenable: Bool

    var id: URL { url }
}

/// What the screen for a card without anything new says.
extension BackupModel {
    /// The days with photos or videos, newest first. A camera's own files are left out: they
    /// are not backed up, so they must not be counted as if they were.
    var backedUpDays: [ReviewDay] {
        days.reversed().filter { !Self.backedUpFiles($0).isEmpty }
    }

    /// `Every photo is backed up`, naming only what the card holds.
    var nothingNewTitle: String {
        let kinds = Set(backedUpDays.flatMap(Self.backedUpFiles).map(\.file.kind))
        switch (kinds.contains(.photo) || kinds.contains(.raw), kinds.contains(.video)) {
        case (true, true): return "Every photo and video is backed up"
        case (true, false): return "Every photo is backed up"
        case (false, true): return "Every video is backed up"
        case (false, false): return "No photos on this card"
        }
    }

    /// `211 RAWs and 2'034 JPGs from 10 days`; `nil` for a card without photos.
    var nothingNewCounts: String? {
        let days = backedUpDays
        guard let first = days.first else { return nil }
        let counts = Self.counts(days.flatMap(Self.backedUpFiles))
        guard !counts.isEmpty else { return nil }
        let list = counts.formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
        if days.count == 1 { return first.day == nil ? list : "\(list) from \(Format.day(first.day))" }
        return "\(list) from \(days.count) days"
    }

    /// Says when JPGs are only safe through their RAWs.
    var rawOnlyNote: String? {
        let files = backedUpDays.flatMap(Self.backedUpFiles)
        let left = files.count { $0.reason == .rawBackedUp }
        guard left > 0 else { return nil }
        let name = Self.photoName(files)
        if left == files.count(where: { $0.file.kind == .photo }) { return "For the \(name)s, only the RAWs are backed up." }
        return "For \(Format.count(left)) \(name)\(left == 1 ? "" : "s"), only the RAW is backed up."
    }

    /// `219 JPGs · RAW only`.
    func backedUpNote(for day: ReviewDay) -> String {
        let files = Self.backedUpFiles(day)
        let counts = Self.counts(files).joined(separator: ", ")
        let left = files.count { $0.reason == .rawBackedUp }
        guard left > 0 else { return counts }
        let isAll = left == files.count { $0.file.kind == .photo }
        return counts + (isAll ? " · RAW only" : " · \(Format.count(left)) RAW only")
    }

    /// The folders that hold a day's photos, or the RAWs of its JPGs, most files first.
    func backupFolders(for day: ReviewDay) -> [BackupFolder] {
        var counts: [URL: Int] = [:]
        // The same folder can be found through the NAS and through its mount.
        for place in day.places { counts[reachable(place.folder) ?? place.folder, default: 0] += place.count }
        for file in day.files where file.reason == .rawBackedUp {
            for folder in Set((scan?.rawFolders[file.id] ?? []).map { reachable($0) ?? $0 }) { counts[folder, default: 0] += 1 }
        }
        return counts
            .map { url, count in (count, backupFolder(url)) }
            .sorted { ($0.0, $0.1.isOpenable ? 1 : 0, $1.1.url.path) > ($1.0, $1.1.isOpenable ? 1 : 0, $0.1.url.path) }
            .map(\.1)
    }

    private func backupFolder(_ url: URL) -> BackupFolder {
        let path = url.standardizedFileURL.path
        let local = locations.first { location in
            let own = URL(fileURLWithPath: location.detail).standardizedFileURL.path
            return !location.isNAS && (path == own || path.hasPrefix(own + "/"))
        }
        let place = destinations.first { $0.holds(url) }?.shortName
            ?? local?.shortName
            ?? (locations.contains(where: \.isNAS) ? "NAS" : nil)
        return BackupFolder(url: url, place: place, isOpenable: local != nil || reachable(url) != nil)
    }

    private static func backedUpFiles(_ day: ReviewDay) -> [ReviewFile] {
        day.files.filter { $0.reason == .backedUp || $0.reason == .rawBackedUp }
    }

    /// `["211 RAWs", "2'034 JPGs", "1 video"]`, leaving out what is zero.
    private static func counts(_ files: [ReviewFile]) -> [String] {
        [(FileKind.raw, "RAW"), (.photo, photoName(files)), (.video, "video")].compactMap { kind, name in
            let count = files.count { $0.file.kind == kind }
            return count == 0 ? nil : "\(Format.count(count)) \(name)\(count == 1 ? "" : "s")"
        }
    }

    /// `JPG`, or `photo` when other formats such as HEIC are among them.
    private static func photoName(_ files: [ReviewFile]) -> String {
        files.allSatisfy { $0.file.kind != .photo || [".jpg", ".jpeg"].contains($0.file.fileExtension) } ? "JPG" : "photo"
    }
}
