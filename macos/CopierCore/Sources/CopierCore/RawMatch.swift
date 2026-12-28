import Foundation

/// Finds the RAWs behind the card's files in an index: by name, not by exact size.
///
/// Cameras start over at 0001 and reuse names, so a RAW only counts when it lies in a
/// dated folder from the days before the photo.
public struct RawMatch: Sendable {
    /// Card files whose RAW was found with another size because a photo app wrote its
    /// metadata into it, and the folder it lies in.
    public private(set) var edited: [FileKey: [URL]] = [:]
    /// The dated folders that hold the RAW of a photo on the card, by the photo's URL.
    public private(set) var rawFolders: [URL: [URL]] = [:]

    /// The most a RAW may grow or shrink and still be the same photo. Metadata takes a few
    /// kilobytes, two different photos are usually megabytes apart.
    public static let editedSizeLimit: Int64 = 64 * 1024

    /// How long after a folder's date its photos may be taken, e.g. on a trip.
    public static let folderSpan = 31

    public init(files: [MediaFile], index: LocationIndex) {
        // The card's photos and RAWs by lower-cased name without extension.
        var photos: [String: [MediaFile]] = [:]
        for file in files where Self.isPhoto(file.name) || Self.isRaw(file.name) {
            photos[Self.stem(file.name), default: []].append(file)
        }
        guard !photos.isEmpty else { return }

        var dated: [URL: (folder: URL, date: Date)?] = [:]
        func datedFolder(_ folder: URL) -> (folder: URL, date: Date)? {
            if let known = dated[folder] { return known }
            let top = Matcher.dateLevelFolder(folder)
            let found = Matcher.folderDay(top.lastPathComponent).flatMap(Self.date).map { (top, $0) }
            dated[folder] = .some(found)
            return found
        }

        for (key, folders) in index.entries where Self.isRaw(key.name) {
            guard let matches = photos[Self.stem(key.name)] else { continue }
            for file in matches {
                let near = folders.filter { datedFolder($0).map { Self.fits(file, folderDate: $0.date) } ?? false }
                guard !near.isEmpty else { continue }
                if Self.isPhoto(file.name) {
                    for folder in near.compactMap({ datedFolder($0)?.folder }) where rawFolders[file.url]?.contains(folder) != true {
                        rawFolders[file.url, default: []].append(folder)
                    }
                } else if key.name.lowercased() == file.name.lowercased(), key.size != file.size,
                          abs(key.size - file.size) <= Self.editedSizeLimit {
                    edited[FileKey(file), default: []] += near
                }
            }
        }
    }

    private static func isRaw(_ name: String) -> Bool {
        MediaExtensions.raw.contains(MediaExtensions.extension(of: name))
    }

    private static func isPhoto(_ name: String) -> Bool {
        MediaExtensions.photo.contains(MediaExtensions.extension(of: name))
    }

    private static func stem(_ name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }

    /// `yyyymmdd` as the start of that day.
    private static func date(_ day: Int) -> Date? {
        Calendar.current.date(from: DateComponents(year: day / 10_000, month: day / 100 % 100, day: day % 100))
    }

    /// `true` when the file was taken from the day before the folder's date (time zones) up
    /// to ``folderSpan`` days after it.
    private static func fits(_ file: MediaFile, folderDate: Date) -> Bool {
        guard let taken = file.captureDate ?? file.modificationDate else { return false }
        let days = taken.timeIntervalSince(folderDate) / 86_400
        return days >= -1 && days < Double(folderSpan)
    }
}
