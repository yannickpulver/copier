import AppKit
import CopierCore
import SwiftUI
import UserNotifications

@main
struct CopierApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var backup: BackupModel
    @State private var sync: SyncModel
    @State private var settings: SettingsModel
    @State private var router: AppRouter
    @State private var updater = Updater()

    init() {
        let store = Self.settingsStore
        let effects = LiveBackupEffects()
        let backup = BackupModel(
            dependencies: BackupDependencies(
                volumes: VolumeLister(fixtureCard: Self.fixtureCard),
                settings: store,
                transfer: TransferService(log: Self.transferLog)
            ),
            effects: effects
        )
        let router = AppRouter()
        _backup = State(initialValue: backup)
        _router = State(initialValue: router)
        Task { await VolumeWatcher.run(backup: backup, router: router, store: store) }
        _sync = State(initialValue: SyncModel(settings: store, log: Self.transferLog))
        _settings = State(initialValue: SettingsModel(store: store))
    }

    var body: some Scene {
        Window("Copier", id: "main") {
            RootView(backup: backup, sync: sync, settings: settings, router: router, updater: updater)
                .frame(minWidth: 920, minHeight: 460)
                .onChange(of: settings.appearance, initial: true) { _, appearance in
                    NSApp.appearance = appearance.nsAppearance
                }
                // Settings changes (locations, NAS) must show up in the pills.
                .onChange(of: settings.locationsRevision) { _, _ in
                    backup.reloadLocations()
                    // A volume that just became a check location or destination is no
                    // longer a card, so the list has to be filtered again.
                    Task {
                        await backup.refreshCards()
                        await backup.checkLocations()
                    }
                }
        }
        .defaultSize(width: 1040, height: 560)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .appSettings) {
                SettingsCommand(router: router)
            }
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .toolbar) {
                Button("Scan Card") { backup.startScan() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!backup.canScan)
                Button("Scan Without Duplicate Check") { backup.startScan(skipCheck: true) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!backup.canScan)
            }
        }
    }

    /// `COPIER_DEFAULTS_SUITE` keeps a debug test run out of the real settings.
    static let settingsStore: SettingsStore = {
        #if DEBUG
            SettingsStore(defaults: DebugSupport.defaults)
        #else
            SettingsStore()
        #endif
    }()

    /// Every copied file, in `~/Library/Logs/Copier/transfers.tsv`
    /// (`COPIER_TRANSFER_LOG=<file>` in debug builds, so test runs stay out of it).
    static let transferLog: TransferLog = {
        #if DEBUG
            if let path = ProcessInfo.processInfo.environment["COPIER_TRANSFER_LOG"], !path.isEmpty {
                return TransferLog(fileURL: URL(fileURLWithPath: path))
            }
        #endif
        return TransferLog()
    }()

    /// In debug builds the repo's `dev-fixtures/test-sd` (or `COPIER_FIXTURE_CARD`)
    /// shows up as a card, so the app is usable without hardware.
    private static var fixtureCard: URL? {
        #if DEBUG
            if let path = ProcessInfo.processInfo.environment["COPIER_FIXTURE_CARD"], !path.isEmpty {
                return URL(fileURLWithPath: path)
            }
            // …/macos/Copier.app → repo root is three levels up from the build products dir,
            // so fall back to walking up from the source location recorded at compile time.
            var directory = URL(fileURLWithPath: #filePath)
            for _ in 0..<6 {
                directory = directory.deletingLastPathComponent()
                let candidate = directory.appendingPathComponent("dev-fixtures/test-sd")
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
        #endif
        return nil
    }
}

/// ⌘, shows Settings inside the main window, and reopens the window when it was closed.
private struct SettingsCommand: View {
    var router: AppRouter
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            router.openSettings()
            openWindow(id: "main")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

extension Appearance {
    /// `nil` follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Dock tile badge and the completion notification.
@MainActor
final class LiveBackupEffects: BackupEffects {
    private var askedForPermission = false

    func setDockProgress(_ fraction: Double?) {
        guard let fraction else {
            NSApp?.dockTile.badgeLabel = nil
            return
        }
        NSApp?.dockTile.badgeLabel = "\(Int((fraction * 100).rounded()))%"
    }

    func backupFinished(files: Int, failures: Int) {
        requestPermissionIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = failures == 0 ? "Backup finished" : "Backup finished with errors"
        content.body = failures == 0
            ? "\(files) file\(files == 1 ? "" : "s") backed up and verified."
            : "\(files - failures) of \(files) files copied, \(failures) failed."
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Asked lazily, the first time a backup finishes.
    private func requestPermissionIfNeeded() {
        guard !askedForPermission else { return }
        askedForPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}
