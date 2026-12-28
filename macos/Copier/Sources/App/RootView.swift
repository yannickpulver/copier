import AppKit
import CopierCore
import SwiftUI

/// Sidebar sections.
enum Screen: Hashable {
    case backup
    case folderSync
    case settings
}

/// Which screen the main window shows. Lets any screen, and the ⌘, menu item, open
/// Settings, optionally scrolled to a chapter.
@MainActor
@Observable
final class AppRouter {
    var screen: Screen = .backup
    /// The chapter Settings should scroll to; cleared once it has.
    var settingsChapter: SettingsChapter?
    /// Opens the main window, also after it was closed. Set once the window has shown.
    @ObservationIgnored var openMainWindow: (() -> Void)?

    func openSettings(_ chapter: SettingsChapter? = nil) {
        settingsChapter = chapter
        screen = .settings
    }

    /// Brings the main window to the front, back from the background if it was closed.
    func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        openMainWindow?()
        NSApp.activate()
    }
}

/// NavigationSplitView shell: 200 pt sidebar, one detail view per screen.
struct RootView: View {
    @Bindable var backup: BackupModel
    @Bindable var sync: SyncModel
    var settings: SettingsModel
    @Bindable var router: AppRouter
    var updater: Updater
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            Sidebar(backup: backup, router: router)
                .navigationSplitViewColumnWidth(200)
        } detail: {
            switch router.screen {
            case .backup:
                BackupScreen(model: backup, router: router)
            case .folderSync:
                FolderSyncView(model: sync)
            case .settings:
                SettingsView(model: settings, router: router, updater: updater)
            }
        }
        .task {
            await backup.refreshCards()
            await backup.checkLocations()
        }
        .onAppear {
            router.openMainWindow = { [openWindow] in openWindow(id: "main") }
            // Back from the background (no Dock icon) when the window reopens.
            NSApp.setActivationPolicy(.regular)
        }
        .modifier(DebugSnapshotModifier(model: backup, sync: sync, router: router))
    }
}

/// Debug builds write window snapshots; release builds do nothing at all.
private struct DebugSnapshotModifier: ViewModifier {
    let model: BackupModel
    let sync: SyncModel
    let router: AppRouter

    func body(content: Content) -> some View {
        #if DEBUG
            content.debugSnapshots(model: model, sync: sync, router: router)
        #else
            content
        #endif
    }
}

private enum SidebarItem: Hashable {
    case backup
    case card(URL)
    case folderSync
}

private struct Sidebar: View {
    @Bindable var backup: BackupModel
    @Bindable var router: AppRouter

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            List(selection: selection) {
                Label("SD Backup", systemImage: "sdcard")
                    .tag(SidebarItem.backup)
                ForEach(backup.cards) { card in
                    CardRow(card: card)
                        .tag(SidebarItem.card(card.url))
                        // Switching cards mid-copy would cancel the transfer.
                        .selectionDisabled(isLocked(card))
                        .opacity(isLocked(card) ? 0.5 : 1)
                        .help(isLocked(card) ? "Finish or cancel the backup before switching cards." : "")
                }
                Label("Folder Sync", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    .tag(SidebarItem.folderSync)
            }
            .listStyle(.sidebar)

            Divider()
            Button {
                router.openSettings()
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "gearshape")
                    Text("Settings")
                    Spacer()
                    Text("⌘,")
                }
                .font(Theme.secondary)
                .foregroundStyle(isOnSettings ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background {
                    // The same rounded grey as the card rows, since this row is no list row.
                    if isOnSettings {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.08))
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
    }

    private var isOnSettings: Bool { router.screen == .settings }

    private func isLocked(_ card: RemovableVolume) -> Bool {
        backup.isCopying && backup.selectedCard?.url != card.url
    }

    /// The row to highlight: the open card stands for SD Backup when there is one.
    private var selection: Binding<SidebarItem?> {
        Binding {
            switch router.screen {
            case .backup: backup.selectedCard.map { .card($0.url) } ?? .backup
            case .folderSync: .folderSync
            case .settings: nil
            }
        } set: { item in
            switch item {
            case .backup: router.screen = .backup
            case .folderSync: router.screen = .folderSync
            case let .card(url):
                router.screen = .backup
                if let card = backup.cards.first(where: { $0.url == url }) { backup.select(card) }
            case nil: break
            }
        }
    }
}

/// An inserted card, indented below SD Backup.
private struct CardRow: View {
    let card: RemovableVolume

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(card.name)
                .font(Theme.secondary)
                .lineLimit(1)
            if card.totalBytes > 0 {
                Text(Format.bytes(card.totalBytes))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.leading, 29)
        .padding(.vertical, 2)
    }
}

/// Picks the view for the current phase; its title and detail go into the window's title bar.
private struct BackupScreen: View {
    @Bindable var model: BackupModel
    var router: AppRouter

    var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .waiting:
                WaitingView(model: model, router: router)
            case .ready:
                ReadyView(model: model, router: router)
            case let .scanning(event):
                ScanningView(model: model, event: event)
            case .review:
                ReviewView(model: model)
            case .copying:
                CopyingView(model: model)
            case .done:
                DoneView(model: model)
            case let .failed(error):
                FailedView(model: model, error: error)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            // Behind all screens that have it, so it keeps moving from one to the next.
            if let glowLevel {
                CardGlow(style: .rising(level: glowLevel))
                    .ignoresSafeArea()
            }
        }
        // No bar or line across the glow; the other screens keep the system's title bar.
        .toolbarBackgroundVisibility(glowLevel == nil ? .automatic : .hidden, for: .windowToolbar)
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar {
            if case .review = model.phase {
                ToolbarItem(placement: .primaryAction) {
                    Button("Rescan") { model.startScan() }
                        .disabled(!model.canScan)
                        .help("Scan the card again (⌘R).")
                }
            }
        }
    }

    /// The glow rises with every step and is gone once there are days to look at.
    private var glowLevel: Double? {
        switch model.phase {
        case .waiting: 0.42
        case .ready: 0.5
        case .scanning: 0.66
        case .review where model.hasNothingNew && !model.showsBackedUpDays: 0.5
        default: nil
        }
    }

    private var title: String {
        switch model.phase {
        case .waiting: return "Waiting for card"
        case .ready: return "Card inserted"
        case .scanning: return "Scanning"
        case .review: return "Review"
        case .copying: return "Backing up"
        case .done: return "Done"
        case .failed: return "Backup stopped"
        }
    }

    private var subtitle: String {
        let card = model.selectedCard?.name ?? "Card"
        switch model.phase {
        case .waiting: return "No card connected"
        case .ready: return "Not scanned yet"
        case .scanning, .failed: return card
        case .review: return "\(card) · \(model.reviewSubtitle)"
        case .copying: return "\(card) → \(model.destination.map(Format.destinationLabel) ?? "")"
        case .done: return model.finishedAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
        }
    }
}
