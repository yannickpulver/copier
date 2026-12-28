import CopierCore
import SwiftUI

/// Between card insert and review: what Copier is doing right now and the fast-scan
/// escape hatch.
struct ScanningView: View {
    @Bindable var model: BackupModel
    let event: ScanEvent?

    var body: some View {
        CardStage(title: phaseTitle, subtitle: detail) {
            GlowingCard(isScanning: true)
        } detail: {
            HStack(spacing: 10) {
                Button("Cancel") { model.cancel() }
                Button("Skip duplicate check") { model.startScan(skipCheck: true) }
                    .help("Treat every file as new and only read capture dates — much faster, but nothing is deduplicated.")
            }
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .padding(.top, 8)
        }
    }

    private var phaseTitle: String {
        switch event?.phase {
        case .sources: return "Checking existing backups"
        case .metadata: return "Reading capture dates"
        default: return "Scanning card"
        }
    }

    private var detail: String {
        guard let event else { return "Reading the card…" }
        switch event.phase {
        case .card:
            return "\(Format.count(event.count)) files · \(event.detail)"
        case .sources:
            return event.detail
        case .metadata:
            if let total = event.total, total > 0 {
                return "\(Format.count(event.count)) of \(Format.count(total))"
            }
            return event.detail
        }
    }
}
