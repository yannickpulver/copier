import CopierCore
import Foundation

/// One binary for both: the app, and the `copier` command when it is started under that
/// name (Homebrew links it) or with one of its commands. Sharing the binary shares the
/// settings, the keychain permission for the NAS password, and the updates.
@main
@MainActor
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        let isLink = arguments.first.map { ($0 as NSString).lastPathComponent } == "copier"
        guard isLink || arguments.dropFirst().first.map(CommandLineTool.commands.contains) == true else {
            CopierApp.main()
            return
        }
        restartInsideBundle()
        runCommand(Array(arguments.dropFirst()))
    }

    /// Started through a link, the process has no bundle, so no settings domain and no
    /// login item. Starting the linked file itself fixes that.
    private static func restartInsideBundle() {
        guard let path = Bundle.main.executablePath, let real = realpath(path, nil) else { return }
        defer { free(real) }
        guard String(cString: real) != path else { return }
        var arguments = CommandLine.arguments.map { strdup($0) }
        arguments.append(nil)
        execv(real, arguments)
    }

    private static func runCommand(_ arguments: [String]) -> Never {
        let tool = CommandLineTool(
            dependencies: BackupDependencies(
                volumes: VolumeLister(fixtureCard: CopierApp.fixtureCard),
                settings: CopierApp.settingsStore,
                transfer: TransferService(log: CopierApp.transferLog)
            ),
            log: CopierApp.transferLog,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            output: { print($0) },
            note: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
            setLoginItem: LoginItem.set
        )
        // Ctrl-C stops a copy cleanly, without half a file left behind.
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { if !tool.interrupt() { exit(130) } } }
            source.resume()
            return source
        }
        Task {
            let code = await tool.run(arguments)
            withExtendedLifetime(signals) { exit(code) }
        }
        dispatchMain()
    }
}
