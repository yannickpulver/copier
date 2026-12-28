import CopierCore
import Foundation

/// A saved destination, with the folders in it. A day that already has a folder at one of
/// them goes there; new folders are created at the selected one.
struct BackupDestination: Identifiable, Sendable, Equatable {
    var url: URL
    var folders: [String] = []
    var freeBytes: Int64 = 0
    /// `false` while its volume is not mounted.
    var isReachable = true
    /// A network share, such as a NAS.
    var isNetwork = false

    var id: String { url.path }

    /// `NAS`, `YANU-SSD-1` or `Desktop`: short enough for the tag in a folder field.
    var shortName: String {
        if isNetwork { return "NAS" }
        let parts = url.standardizedFileURL.pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : url.lastPathComponent
    }

    /// `NAS · Adventure`, `Desktop`: tells two destinations on one volume apart.
    var name: String {
        shortName == url.lastPathComponent ? shortName : "\(shortName) · \(url.lastPathComponent)"
    }

    func url(ofFolder folder: String) -> URL {
        url.appending(path: folder, directoryHint: .notDirectory)
    }

    /// `true` when `folder` lies directly in this destination. The NAS reports its folders
    /// without `/Volumes`, as `/photo/2026/…`.
    func holds(_ folder: URL) -> Bool {
        let parent = folder.standardizedFileURL.deletingLastPathComponent().path
        let own = url.standardizedFileURL.path
        return own == parent || own == "/Volumes" + parent
    }

    /// Reads the destinations side by side, in the given order.
    static func load(_ urls: [URL], with dependencies: BackupDependencies) async -> [BackupDestination] {
        await withTaskGroup(of: (Int, BackupDestination).self) { group in
            for (position, url) in urls.enumerated() {
                group.addTask {
                    var isFolder: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
                        return (position, BackupDestination(url: url, isReachable: false))
                    }
                    let isLocal = try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
                    return (position, BackupDestination(
                        url: url,
                        folders: dependencies.existingFolders(url),
                        freeBytes: dependencies.freeSpace.freeBytes(at: url),
                        isNetwork: isLocal == false
                    ))
                }
            }
            var loaded: [(Int, BackupDestination)] = []
            for await destination in group { loaded.append(destination) }
            return loaded.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
