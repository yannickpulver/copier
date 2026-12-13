import AppKit
import CopierCore
import ServiceManagement

/// Mount, unmount and rename notifications drive the card list. They are watched for the
/// whole life of the app, not of the window: with "Open when an SD card is inserted"
/// a mounted card brings the closed window back.
@MainActor
enum VolumeWatcher {
    static func run(backup: BackupModel, router: AppRouter, store: SettingsStore) async {
        let center = NSWorkspace.shared.notificationCenter
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await note in center.notifications(named: NSWorkspace.didMountNotification) {
                    let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                    await mounted(url, backup: backup, router: router, store: store)
                }
            }
            group.addTask {
                for await _ in center.notifications(named: NSWorkspace.didRenameVolumeNotification) {
                    await backup.refreshCards()
                }
            }
            group.addTask {
                for await note in center.notifications(named: NSWorkspace.didUnmountNotification) {
                    let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                    await backup.handleUnmount(url)
                }
            }
        }
    }

    private static func mounted(_ url: URL?, backup: BackupModel, router: AppRouter, store: SettingsStore) async {
        await backup.refreshCards()
        guard store.openOnCardInsert, let url,
              backup.cards.contains(where: { $0.url.path == url.path })
        else { return }
        router.showMainWindow()
    }
}

/// Keeps Copier running in the background when "Open when an SD card is inserted" is on.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Only the launch event carries this, so it is read before anything else runs.
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            let isMain = (note.object as? NSWindow)?.identifier?.rawValue == "main"
            MainActor.assumeIsolated {
                // Waiting in the background: no Dock icon, no menu bar.
                if isMain, Self.staysInBackground { NSApp.setActivationPolicy(.accessory) }
            }
        }
        // At login Copier only waits for a card.
        if launchedAtLogin, Self.staysInBackground {
            Task { NSApp.windows.first { $0.identifier?.rawValue == "main" }?.close() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Self.staysInBackground
    }

    private static var staysInBackground: Bool { CopierApp.settingsStore.openOnCardInsert }
}

/// Copier as a login item, so it is waiting when a card goes in after a restart.
enum LoginItem {
    static func set(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled, service.status != .enabled {
                try service.register()
            } else if !enabled, service.status == .enabled {
                try service.unregister()
            }
        } catch {
            NSLog("Copier: login item \(enabled ? "register" : "unregister") failed: \(error)")
        }
    }
}
