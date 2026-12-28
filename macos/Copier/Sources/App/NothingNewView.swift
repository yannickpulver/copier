import CopierCore
import SwiftUI

/// Review for a card that holds nothing new: one answer and the eject. The days and the
/// folders they are in are one click away.
struct NothingNewView: View {
    @Bindable var model: BackupModel

    var body: some View {
        if model.showsBackedUpDays {
            BackedUpDays(model: model)
        } else {
            answer
        }
    }

    private var answer: some View {
        let days = model.backedUpDays.count
        return CardStage(
            title: model.nothingNewTitle,
            subtitle: [model.nothingNewCounts.map { $0 + "." }, model.rawOnlyNote].compactMap(\.self).joined(separator: "\n"),
            subtitleLines: 2
        ) {
            GlowingCard()
                .overlay(alignment: .bottomTrailing) {
                    if days > 0 { DoneBadge().offset(x: 14, y: 12) }
                }
        } detail: {
            Button("Eject card") { model.ejectCard() }
                .buttonStyle(.neutralProminent)
                .controlSize(.large)
                .padding(.top, 4)
            if days > 0 {
                DisclosureButton(title: "Show \(days) day\(days == 1 ? "" : "s")", symbol: "chevron.right", isTrailing: true) {
                    model.showsBackedUpDays = true
                }
            }
        }
    }
}

/// The check on the card. It pops in, as the scan's last step.
private struct DoneBadge: View {
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Color(red: 0.11, green: 0.05, blue: 0.02))
            .frame(width: 42, height: 42)
            .background(.white, in: .circle)
            .shadow(color: Color(red: 0.24, green: 0.05, blue: 0).opacity(0.4), radius: 7, y: 3)
            .scaleEffect(isShown ? 1 : 0.01)
            .onAppear {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.35)) { isShown = true }
            }
            .accessibilityHidden(true)
    }
}

/// `Show 10 days ›` and `‹ Hide days`.
private struct DisclosureButton: View {
    let title: String
    let symbol: String
    var isTrailing = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if !isTrailing { chevron }
                Text(title)
                if isTrailing { chevron }
            }
            .font(Theme.secondary)
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var chevron: some View {
        Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
    }
}

// MARK: - Days

/// Where every day of the card is backed up.
private struct BackedUpDays: View {
    @Bindable var model: BackupModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.onNeutral)
                    .frame(width: 36, height: 36)
                    .background(Theme.neutral, in: .circle)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.nothingNewTitle)
                        .font(.system(size: 17, weight: .semibold))
                    Text(model.nothingNewCounts ?? "")
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .lineLimit(1)
                Spacer(minLength: 12)
                Button("Eject card") { model.ejectCard() }
                    .buttonStyle(.neutralProminent)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.backedUpDays) { day in
                        if day.id != model.backedUpDays.first?.id { Divider() }
                        BackedUpDayRow(day: day, note: model.backedUpNote(for: day), folders: model.backupFolders(for: day))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                DisclosureButton(title: "Hide days", symbol: "chevron.left") { model.showsBackedUpDays = false }
                Spacer()
                if model.hasJPGsOfRaws { JPGsOfRawsToggle(model: model) }
            }
            .padding(.leading, 12)
            .padding(.trailing, 22)
            .frame(height: 54)
        }
    }
}

/// `Sun 27 Dec   219 JPGs · RAW only   📁 2026.12.27 - Birds   Desktop`. The folder opens in Finder.
private struct BackedUpDayRow: View {
    let day: ReviewDay
    let note: String
    let folders: [BackupFolder]
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            Text(Format.shortDay(day.day))
                .font(Theme.bodyMedium)
                .frame(width: 92, alignment: .leading)
            Text(note)
                .font(Theme.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 212, alignment: .leading)
                .help(note)
            if let folder = folders.first {
                Button { FolderPanel.open(folder.url) } label: { label(folder) }
                    .buttonStyle(.plain)
                    .disabled(!folder.isOpenable)
                    .onHover { isHovered = $0 && folder.isOpenable }
                    .help(folders.map(\.url.path).joined(separator: "\n"))
                    .accessibilityHint("Opens in Finder")
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(height: 38)
    }

    private func label(_ folder: BackupFolder) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Color.accentColor)
            Text(folder.url.lastPathComponent)
                .truncationMode(.middle)
            if folders.count > 1 {
                Text("+\(folders.count - 1)")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let place = folder.place { TagChip(text: place) }
        }
        .font(Theme.body)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
        .contentShape(.rect)
    }
}
