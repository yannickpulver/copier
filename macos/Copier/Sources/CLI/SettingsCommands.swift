import CopierCore
import Foundation

/// `settings` and `nas`: the Settings screens.
extension CommandLineTool {
    /// Keeps commands that don't need the NAS password from asking for the keychain.
    private struct NoKeychain: KeychainBackend {
        func value(service: String, account: String) -> String? { nil }
        func set(_ value: String?, service: String, account: String) throws {}
    }

    private struct SettingsOutput: Encodable {
        struct NAS: Encodable {
            var host: String?
            var port: Int
            var user: String?
            var https: Bool
            var folders: [String]
        }

        var destination: String?
        var destinations: [String]
        var checkPaths: [CheckPath]
        var dateFormat: String
        var separator: String
        var cameraSubfolders: Bool
        var jpgsOfRaws: Bool
        var syncTarget: String?
        var syncAppendName: Bool
        var appearance: String
        var openOnCardInsert: Bool
        var nas: NAS
    }

    func changeSettings(_ raw: [String]) throws {
        let arguments = try Arguments(raw, flags: ["fallback"])
        let words = arguments.positionals
        switch (words.first, words.count) {
        case (nil, _):
            try showSettings(asJSON: arguments.has("json"))
        case ("set", 3):
            try set(words[1], to: words[2])
            note("Saved.")
        case ("add", 3), ("remove", 3):
            try edit(words[1], words[2], add: words[0] == "add", fallback: arguments.has("fallback"))
            note("Saved.")
        default:
            throw CLIError.usage("Use `settings`, `settings set <key> <value>` or `settings add|remove <list> <value>`.")
        }
    }

    private func showSettings(asJSON: Bool) throws {
        let result = SettingsOutput(
            destination: makeModel().destination?.path,
            destinations: settings.transferDestinations,
            checkPaths: settings.checkPaths,
            dateFormat: settings.dateFormat,
            separator: settings.folderSeparator,
            cameraSubfolders: settings.cameraSubfolders,
            jpgsOfRaws: settings.includesJPGsOfRaws,
            syncTarget: settings.syncTarget,
            syncAppendName: settings.syncAppendSourceName,
            appearance: settings.appearance,
            openOnCardInsert: settings.openOnCardInsert,
            nas: .init(
                host: settings.synologyHost,
                port: settings.synologyPort,
                user: settings.synologyUser,
                https: settings.synologySecure,
                folders: settings.synologyFolders
            )
        )
        if asJSON { return try printJSON(result) }
        output("""
            destination          \(result.destination ?? "-")
            destinations         \(result.destinations.joined(separator: ", "))
            check-paths          \(result.checkPaths.map { $0.path + ($0.fallbackOnly ? " (fallback)" : "") }.joined(separator: ", "))
            date-format          \(result.dateFormat)
            separator            "\(result.separator)"
            camera-subfolders    \(result.cameraSubfolders)
            jpgs-of-raws         \(result.jpgsOfRaws)
            sync-target          \(result.syncTarget ?? "-")
            sync-append-name     \(result.syncAppendName)
            appearance           \(result.appearance)
            open-on-card-insert  \(result.openOnCardInsert)
            nas-host             \(result.nas.host ?? "-")
            nas-port             \(result.nas.port)
            nas-user             \(result.nas.user ?? "-")
            nas-https            \(result.nas.https)
            nas-folders          \(result.nas.folders.joined(separator: ", "))
            """)
    }

    private func set(_ key: String, to value: String) throws {
        func flag() throws -> Bool {
            switch value {
            case "true", "on", "yes": return true
            case "false", "off", "no": return false
            default: throw CLIError.usage("\(key) is true or false.")
            }
        }
        switch key {
        case "destination":
            let url = try folder(value)
            let model = SettingsModel(store: settings, keychain: KeychainStore(backend: NoKeychain()))
            model.addDestination(url)
            model.selectedDestination = url.path
        case "date-format": settings.dateFormat = value
        case "separator": settings.folderSeparator = value
        case "camera-subfolders": settings.cameraSubfolders = try flag()
        case "jpgs-of-raws": settings.includesJPGsOfRaws = try flag()
        case "sync-target": settings.syncTarget = try destination(value).path
        case "sync-append-name": settings.syncAppendSourceName = try flag()
        case "appearance":
            guard Appearance(rawValue: value) != nil else { throw CLIError.usage("appearance is system, light or dark.") }
            settings.appearance = value
        case "open-on-card-insert":
            settings.openOnCardInsert = try flag()
            setLoginItem(settings.openOnCardInsert)
        case "nas-host": settings.synologyHost = value
        case "nas-port":
            guard let port = Int(value), (1...65535).contains(port) else { throw CLIError.usage("nas-port is a number.") }
            settings.synologyPort = port
        case "nas-user": settings.synologyUser = value
        case "nas-https": settings.synologySecure = try flag()
        case "nas-password": try setPassword(value)
        default: throw CLIError.usage("Unknown setting \"\(key)\".")
        }
    }

    /// A password on the command line ends up in the shell history, so only a 1Password
    /// reference is taken from there.
    private func setPassword(_ value: String) throws {
        var password = value
        if value == "-" {
            password = readLine() ?? ""
        } else if !CredentialResolver.isReference(value) {
            throw CLIError.usage("Give nas-password an op:// reference, or - to read it from stdin.")
        }
        guard !password.isEmpty else { throw CLIError(message: "The password is empty.") }
        SettingsModel(store: settings, keychain: keychain).synologyPassword = password
    }

    private func edit(_ list: String, _ value: String, add: Bool, fallback: Bool) throws {
        let model = SettingsModel(store: settings, keychain: KeychainStore(backend: NoKeychain()))
        func index(in values: [String]) throws -> IndexSet {
            guard let index = values.firstIndex(where: { $0 == value || $0 == Self.url(value).path }) else {
                throw CLIError(message: "\"\(value)\" is not in the list: \(values.joined(separator: ", ")).")
            }
            return IndexSet(integer: index)
        }
        switch (list, add) {
        case ("destination", true): model.addDestination(try folder(value))
        case ("destination", false): model.removeDestinations(at: try index(in: model.destinations))
        case ("check-path", true):
            let url = try folder(value)
            model.addCheckPath(url)
            if let index = model.checkPaths.firstIndex(where: { $0.path == url.path }) {
                model.setFallbackOnly(fallback, at: index)
            }
        case ("check-path", false): model.removeCheckPaths(at: try index(in: model.checkPaths.map(\.path)))
        case ("nas-folder", true): model.addSynologyFolder(value)
        case ("nas-folder", false): model.removeSynologyFolders(at: try index(in: model.synologyFolders))
        default: throw CLIError.usage("The lists are destination, check-path and nas-folder.")
        }
    }

    private func folder(_ path: String) throws -> URL {
        let url = try destination(path)
        guard Self.isFolder(url) else { throw CLIError(message: "\(url.path) is not a folder.") }
        return url
    }

    // MARK: - NAS

    /// `nas test`, `nas folders [path]` and `nas remove`.
    func nas(_ raw: [String]) async throws {
        let arguments = try Arguments(raw)
        try arguments.expect(atMost: 2)
        let words = arguments.positionals
        let model = SettingsModel(store: settings, keychain: keychain)
        switch (words.first, words.count) {
        case ("test", 1), ("folders", _):
            switch await model.browseFolders(in: words.count == 2 ? words[1] : nil) {
            case let .failed(reason): throw CLIError(message: reason)
            case let .folders(folders):
                if words[0] == "test" { return output("Connected. Shares: \(folders.joined(separator: ", "))") }
                if arguments.has("json") { return try printJSON(folders) }
                folders.forEach(output)
            }
        case ("remove", 1):
            model.removeNAS()
            note("Removed the NAS login and folders from Copier.")
        default: throw CLIError.usage("Use `nas test`, `nas folders [path]` or `nas remove`.")
        }
    }
}
