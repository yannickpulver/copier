import CopierCore
import SwiftUI

/// A card is inserted but nothing has been scanned yet: pick the check locations,
/// then start the scan. Scanning never starts on its own.
struct ReadyView: View {
    @Bindable var model: BackupModel
    var router: AppRouter
    /// Lets the card drop into place when the screen appears.
    @State private var isInserted = false
    @FocusState private var isScanFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var card: RemovableVolume? { model.selectedCard }

    var body: some View {
        CardStage(title: card?.name ?? "Card", subtitle: capacity) {
            GlowingCard()
                .offset(y: isInserted ? 0 : -70)
                .opacity(isInserted ? 1 : 0)
        } detail: {
            CheckLocationsButton(model: model, router: router)

            HStack(spacing: 10) {
                Button("Scan card") { model.startScan() }
                    .buttonStyle(.neutralProminent)
                    .keyboardShortcut(.defaultAction)
                    // Takes the focus, or the ring would jump to the sidebar button. As the
                    // filled default button it needs no ring of its own.
                    .focused($isScanFocused)
                    .focusEffectDisabled()

                Menu("More") {
                    Button("Scan without duplicate check") { model.startScan(skipCheck: true) }
                    Button("Eject card") { model.ejectCard() }
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .fixedSize()
                .help("A fast scan treats every file as new and only reads capture dates.")
            }
            .controlSize(.large)
            .buttonBorderShape(.capsule)
        }
        .onAppear {
            isScanFocused = true
            withAnimation(reduceMotion ? nil : .spring(duration: 0.5, bounce: 0.25)) { isInserted = true }
        }
    }

    /// `64 GB · 12.3 GB free`, when the volume reports its capacity.
    private var capacity: String? {
        guard let card, card.totalBytes > 0 else { return nil }
        var parts = [Format.bytes(card.totalBytes)]
        if card.freeBytes > 0 {
            parts.append("\(Format.bytes(card.totalBytes - card.freeBytes)) used")
            parts.append("\(Format.bytes(card.freeBytes)) free")
        }
        return parts.joined(separator: " · ")
    }
}
