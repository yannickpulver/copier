import CopierCore
import SwiftUI

/// Says in one sentence where Copier looks for existing backups. A click lists the
/// locations, each with a switch to leave it out of the next scan.
struct CheckLocationsButton: View {
    @Bindable var model: BackupModel
    var router: AppRouter
    @State private var isOpen = false
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 7) {
                StatusDot(reachable: model.shownLocations.contains { $0.reachable == nil } ? nil : !model.checkedLocations.isEmpty)
                Text(model.locationsSummary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(Theme.body)
            .foregroundStyle(isOpen || isHovered || isFocused ? .primary : .secondary)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(isOpen || isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        // It is the first control in the window, so the focus ring would show at every launch.
        .focused($isFocused)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { list }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.shownLocations) { location in
                LocationRow(
                    location: location,
                    isOn: Binding(get: { !model.isDisabled(location) }, set: { _ in model.toggleLocation(location) })
                )
            }
            if !model.shownLocations.isEmpty { Divider().padding(.vertical, 5) }
            Button(model.locations.isEmpty ? "Add location…" : "Edit locations…") {
                isOpen = false
                router.openSettings(.duplicateCheck)
            }
            .buttonStyle(.link)
            .font(Theme.secondary)
            .padding(.vertical, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 300)
        // Solid, or the glow shines through and the text gets hard to read.
        .presentationBackground(Color(nsColor: .windowBackgroundColor))
    }
}

/// One location: what it is, whether it is there, and its switch.
private struct LocationRow: View {
    let location: LocationStatus
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(location.shortName)
                    .font(Theme.bodyMedium)
                Text(state)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            Toggle(location.shortName, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
        .padding(.vertical, 6)
        .help("\(location.detail). Switched off, it is left out of the next scan.")
    }

    private var symbol: String {
        if location.isNAS { return "server.rack" }
        return location.detail.hasPrefix("/Volumes/") ? "externaldrive" : "folder"
    }

    private var state: String {
        switch location.reachable {
        case nil: "Checking…"
        case false?: "Not connected"
        case true?: location.isNAS ? location.displayName : "Connected"
        }
    }
}

/// Green when something is checked, grey when nothing is, a spinner while finding out.
private struct StatusDot: View {
    let reachable: Bool?

    var body: some View {
        switch reachable {
        case nil:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 7, height: 7)
        case true?:
            Circle().fill(Theme.success).frame(width: 7, height: 7)
        case false?:
            Circle().fill(Color.secondary.opacity(0.45)).frame(width: 7, height: 7)
        }
    }
}
