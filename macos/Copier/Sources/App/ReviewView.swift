import CopierCore
import SwiftUI

/// Screen 2 — tick the days to back up, name their folder or folders, go. The days are
/// one list, newest first, with everything new ticked; where it goes is at the bottom.
struct ReviewView: View {
    @Bindable var model: BackupModel
    @State private var showsBackedUp = false
    @State private var showsRawBackedUp = false

    var body: some View {
        VStack(spacing: 0) {
            banners
            if model.canSelectAll || model.hasJPGsOfRaws {
                SelectAllRow(model: model)
            }
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    if model.rows.isEmpty {
                        AllBackedUp(model: model)
                    }
                    ForEach(model.rows) { row in
                        DayRow(model: model, row: row)
                    }
                    folded(model.rawBackedUpRows, state: "already backed up as RAW", isOpen: $showsRawBackedUp)
                    folded(model.backedUpRows, state: "already backed up", isOpen: $showsBackedUp)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .frame(maxHeight: .infinity)

            if let shortfall = model.shortfall {
                InlineBanner(
                    kind: .error,
                    message: "Not enough space on \(shortfall.destination.lastPathComponent): \(Format.bytes(shortfall.shortfallBytes)) short of the \(Format.bytes(shortfall.requiredBytes)) needed."
                )
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            BottomBar(model: model)
        }
    }

    @ViewBuilder private func folded(_ rows: [ReviewRow], state: String, isOpen: Binding<Bool>) -> some View {
        if !rows.isEmpty {
            FoldToggle(
                text: "\(rows.count) day\(rows.count == 1 ? "" : "s") \(state) · \(FoldToggle.files(rows.reduce(0) { $0 + $1.group.defaultFiles.count }))",
                isOpen: isOpen
            )
            .padding(.horizontal, 12)
            if isOpen.wrappedValue {
                ForEach(rows) { row in
                    DayRow(model: model, row: row)
                }
            }
        }
    }

    @ViewBuilder private var banners: some View {
        if model.finishedCopy != nil || !model.failedSources.isEmpty || !model.unreadNotes.isEmpty || model.locations.isEmpty
            || !model.missedDestinations.isEmpty {
            VStack(spacing: 8) {
                if let copy = model.finishedCopy {
                    InlineBanner(
                        kind: .success,
                        message: "\(Format.count(copy.files)) file\(copy.files == 1 ? "" : "s") backed up to \(copy.folders.count == 1 ? copy.folders[0].lastPathComponent : "\(copy.folders.count) folders")",
                        actions: [
                            .init(title: "Show in Finder") { FolderPanel.reveal(copy.folders) },
                            .init(title: "Eject card") { model.ejectCard() },
                        ]
                    )
                }
                ForEach(model.failedSources, id: \.name) { source in
                    InlineBanner(
                        kind: .warning,
                        message: "\(problem(source)). Photos stored there look new.",
                        actions: [.init(title: "Retry") { model.startScan() }]
                    )
                }
                ForEach(model.unreadNotes, id: \.self) { note in
                    InlineBanner(
                        kind: .warning,
                        message: "\(note) Photos stored there look new.",
                        actions: [.init(title: "Retry") { model.startScan() }]
                    )
                }
                ForEach(model.missedDestinations, id: \.destination.id) { missed in
                    InlineBanner(
                        kind: .warning,
                        message: "\(missed.destination.name) is not connected. \(missed.days) day\(missed.days == 1 ? " has its" : "s have their") RAWs there.",
                        actions: [.init(title: "Retry") { model.refreshDestinationInfo() }]
                    )
                }
                if model.locations.isEmpty {
                    InlineBanner(kind: .warning, message: "There are no check locations, so every file looks new.")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
        }
    }

    /// `YANU-SSD-1 is not connected`, or why a location that is there could not be read.
    private func problem(_ source: SourceResult) -> String {
        guard let reason = source.errorDescription, !reason.hasSuffix("is not available") else {
            return "\(source.name) is not connected"
        }
        return "\(source.name) was not checked: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)"
    }
}

/// Shown instead of days when the card holds nothing new: says so plainly and offers the eject.
private struct AllBackedUp: View {
    let model: BackupModel

    var body: some View {
        let files = model.days.reduce(0) { $0 + $1.files.count }
        let days = model.days.filter { $0.day != nil }.count
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(Theme.success)
            VStack(spacing: 4) {
                Text("Everything is backed up")
                    .font(.system(size: 20, weight: .semibold))
                Text("All \(Format.count(files)) files\(days > 1 ? " from \(days) days" : "") on this card are already in your backups\(model.rawBackedUpRows.isEmpty ? "" : ", some only as RAW").")
                    .font(Theme.secondary)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("Eject card") { model.ejectCard() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, 4)
            Text("To copy files again, tick a day under “already backed up”.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 60)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Days

/// A checkbox with a dash for "some of it".
private struct TriStateCheckbox: View {
    let isAny: Bool
    let isAll: Bool
    let label: String
    let set: (Bool) -> Void

    var body: some View {
        Toggle(sources: [isAny, isAll].map { value in Binding(get: { value }, set: { set($0) }) }, isOn: \.self) {
            Text(label)
        }
        .toggleStyle(.checkbox)
        .labelsHidden()
        .accessibilityLabel(label)
    }
}

/// `☑ Select all … 3 of 10 days`.
private struct SelectAllRow: View {
    @Bindable var model: BackupModel

    var body: some View {
        let days = Set(model.rows.map(\.group.id))
        let ticked = Set(model.rows.filter { model.isTicked(day: $0.group) }.map(\.group.id))
        HStack(spacing: 12) {
            TriStateCheckbox(isAny: model.tickedCount > 0, isAll: model.isAllTicked, label: "Select all") {
                model.setTickedAll($0)
            }
            Text("Select all")
                .font(Theme.body)
                .onTapGesture { model.setTickedAll(!model.isAllTicked) }
            Spacer()
            if model.hasJPGsOfRaws {
                Toggle("Include JPGs of backed-up RAWs", isOn: $model.includesJPGsOfRaws)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(Theme.secondary)
                    .fixedSize()
                    .padding(.trailing, 14)
                    .help("Also copy JPGs when the RAW of the same photo is already backed up")
            }
            Text("\(ticked.count) of \(days.count) day\(days.count == 1 ? "" : "s")")
                .font(Theme.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.leading, 24)
        .padding(.trailing, 58)
        .padding(.vertical, 9)
    }
}

/// One day: checkbox, date, pictures, its folder when every day gets its own, and how
/// much there is. The chevron opens its photos.
private struct DayRow: View {
    @Bindable var model: BackupModel
    let row: ReviewRow

    private var day: ReviewDay { row.group }
    /// A day with nothing to copy: greyed until it is ticked.
    private var isBackedUp: Bool { day.newFiles.isEmpty }

    var body: some View {
        let isOn = model.isTicked(day: day)
        let isOpen = model.openRowID == row.id
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                TriStateCheckbox(isAny: isOn, isAll: model.isFullyTicked(day: day), label: "Include \(Format.day(day.day))") {
                    model.setTicked(day: day, $0)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(Format.shortDay(day.day))
                        .font(Theme.bodySemibold)
                    Text(row.cardFolder ?? Format.timeRange(day.files.map(\.file)))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .lineLimit(1)
                .frame(width: 92, alignment: .leading)
                .help([row.cardFolder, day.countsNote].compactMap(\.self).joined(separator: " · "))

                PictureRow(files: isOpen ? [] : day.pictures)

                if isOn, !model.sharesFolder {
                    FolderField(model: model, key: row.key, days: [day.day])
                        // Wider windows get longer names and more pictures.
                        .containerRelativeFrame(.horizontal) { width, _ in min(330, max(252, width * 0.35)) }
                }

                amount(isOn: isOn)
                    .frame(width: 62, alignment: .trailing)

                Button {
                    withAnimation(.snappy(duration: 0.2)) { model.openRowID = isOpen ? nil : row.id }
                } label: {
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "Hide photos" : "Show photos")
                .help(isOpen ? "Hide photos" : "Show photos")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(.rect)
            .onTapGesture { model.setTicked(day: day, !isOn) }

            if isOpen {
                PhotoGrid(model: model, day: day)
                    .padding(.leading, 40)
                    .padding(.trailing, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
            }
        }
        .background(isOn ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 8))
        .opacity(isBackedUp && !isOn ? 0.6 : 1)
    }

    /// What of the day gets copied, or would be when it is ticked.
    private func amount(isOn: Bool) -> some View {
        let files = isOn ? day.files.filter(model.isTicked) : day.defaultFiles
        return VStack(alignment: .trailing, spacing: 1) {
            Text("\(Format.count(files.count)) file\(files.count == 1 ? "" : "s")")
                .font(Theme.secondary)
            Text(Format.bytes(files.reduce(0) { $0 + $1.file.size }))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .monospacedDigit()
    }
}

/// As many pictures as fit, spread over the day.
private struct PictureRow: View {
    let files: [MediaFile]

    private static let size = CGSize(width: 66, height: 44)
    private static let gap: CGFloat = 4

    var body: some View {
        GeometryReader { space in
            let count = Int((space.size.width + Self.gap) / (Self.size.width + Self.gap))
            let fill = (space.size.width + Self.gap) / CGFloat(max(count, 1)) - Self.gap
            HStack(spacing: Self.gap) {
                ForEach(picks(count), id: \.url) { file in
                    // A full row ends where the space does.
                    Thumbnail(file: file, size: CGSize(width: files.count < count ? Self.size.width : fill, height: Self.size.height))
                }
            }
        }
        .frame(height: Self.size.height)
    }

    private func picks(_ count: Int) -> [MediaFile] {
        guard count > 0, files.count > count else { return count > 0 ? files : [] }
        // The middle of each of `count` equal stretches: the first shot is often a test.
        return (0..<count).map { files[(2 * $0 + 1) * files.count / (2 * count)] }
    }
}

/// `› 4 days already backed up · 68 files` — folds what has nothing to copy.
private struct FoldToggle: View {
    let text: String
    @Binding var isOpen: Bool

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { isOpen.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                Text(text)
                    .font(Theme.secondary)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    static func files(_ count: Int) -> String { "\(Format.count(count)) file\(count == 1 ? "" : "s")" }
}

// MARK: - Photos of a day

/// The files of an open day. On a day with something new, the backed-up ones stay folded.
private struct PhotoGrid: View {
    @Bindable var model: BackupModel
    let day: ReviewDay
    @State private var showsBackedUp = false
    @State private var showsRawBackedUp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if day.newFiles.isEmpty {
                Text(day.backedUpNote)
                    .font(Theme.secondary)
                    .foregroundStyle(.secondary)
                    .help(day.placesDetail)
                grid(day.files)
            } else {
                grid(day.files.filter { $0.reason != .backedUp && $0.reason != .rawBackedUp })
                if day.rawBackedUpCount > 0 {
                    FoldToggle(text: "\(FoldToggle.files(day.rawBackedUpCount)) already backed up as RAW", isOpen: $showsRawBackedUp)
                    if showsRawBackedUp {
                        grid(day.files.filter { $0.reason == .rawBackedUp })
                    }
                }
                if day.backedUpCount > 0 {
                    FoldToggle(text: "\(FoldToggle.files(day.backedUpCount)) already backed up", isOpen: $showsBackedUp)
                        .help(day.placesDetail)
                    if showsBackedUp {
                        grid(day.files.filter { $0.reason == .backedUp })
                    }
                }
            }
        }
    }

    private func grid(_ files: [ReviewFile]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(files) { file in
                PhotoTile(file: file, isOn: model.isTicked(file)) { model.setTicked(file, $0) }
            }
        }
    }
}

/// One file; a click leaves it out or takes it back in.
private struct PhotoTile: View {
    let file: ReviewFile
    let isOn: Bool
    let set: (Bool) -> Void

    var body: some View {
        Button {
            set(!isOn)
        } label: {
            Thumbnail(file: file.file, size: CGSize(width: 88, height: 60))
                .overlay(alignment: .bottomLeading) { kind }
                .opacity(isOn ? 1 : 0.35)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isOn ? Color.accentColor : .white)
                        .font(.system(size: 14))
                        .shadow(radius: 1)
                        .padding(4)
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.file.name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .help(detail)
        .contextMenu {
            Button("Show in Finder") { FolderPanel.reveal([file.file.url]) }
        }
    }

    /// `RAW`, `MOV`, `XMP`: what a plain photo does not need.
    @ViewBuilder private var kind: some View {
        if file.file.kind != .photo {
            Text(file.file.kind == .raw ? "RAW" : file.file.url.pathExtension.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.black.opacity(0.55), in: .rect(cornerRadius: 3))
                .padding(4)
        }
    }

    private var detail: String {
        let time = Format.time(file.file.captureDate ?? file.file.modificationDate)
        return [file.file.name, time, Format.bytes(file.file.size), file.file.camera]
            .compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Bottom bar

/// One folder or one per day, where they go, and the primary action.
private struct BottomBar: View {
    @Bindable var model: BackupModel

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Picker("Folders", selection: $model.sharesFolder) {
                    Text("One folder").tag(true)
                    Text("One folder per day").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 8)

                if model.sharesFolder { amounts }

                Toggle("Camera subfolders", isOn: $model.cameraSubfolders)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(Theme.secondary)
                    .fixedSize()
            }

            HStack(spacing: 8) {
                if !model.sharesFolder {
                    Text("New folders in")
                        .foregroundStyle(.secondary)
                }
                destinationMenu
                if model.sharesFolder {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                if model.tickedCount == 0 {
                    Text("Tick the days you want to back up")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if model.sharesFolder {
                    FolderField(model: model, key: .shared, days: model.tickedRows.map(\.key.day), isLarge: true)
                } else {
                    amounts
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 6)
                }

                Button {
                    model.startBackup()
                } label: {
                    Text(model.tickedCount == 0 ? "Back up files" : "Back up \(Format.count(model.tickedCount)) file\(model.tickedCount == 1 ? "" : "s")")
                        .fontWeight(.semibold)
                        .fixedSize()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(model.tickedCount == 0 || model.destination == nil)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Theme.surface)
        .overlay(alignment: .top) { Divider() }
    }

    private var amounts: some View {
        Text(space)
            .font(Theme.secondary)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .help("\(model.folderCount) folder\(model.folderCount == 1 ? "" : "s")")
    }

    /// `3.03 GB of 60.6 GB free`, or `26 GB to NAS · 25.6 GB to Desktop`.
    private var space: String {
        let places = model.bytesPerPlace
        let here = model.destination.flatMap { url in model.destinations.first { $0.url.path == url.path } }
        if places.count > 1 || places.contains(where: { $0.place != here?.shortName }) {
            return places.map { "\(Format.bytes($0.bytes)) to \($0.place)" }.joined(separator: "  ·  ")
        }
        let free = model.destinationFreeBytes.map { "\(Format.bytes($0)) free" }
        let ticked = model.tickedCount == 0 ? nil : Format.bytes(model.tickedBytes)
        return [ticked, free].compactMap(\.self).joined(separator: " of ")
    }

    private var destinationMenu: some View {
        Menu {
            ForEach(model.dependencies.settings.transferDestinations, id: \.self) { path in
                Button(path) { model.setDestination(URL(fileURLWithPath: path)) }
            }
            if !model.dependencies.settings.transferDestinations.isEmpty { Divider() }
            // Always reachable, so an empty destination list is never a dead end.
            Button("Add destination…") {
                if let url = FolderPanel.chooseFolder(title: "Choose a backup destination", start: model.destination) {
                    model.setDestination(url)
                }
            }
        } label: {
            Label(model.destination?.lastPathComponent ?? "Choose a destination", systemImage: "externaldrive")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Theme.fieldBackground, in: .rect(cornerRadius: Theme.controlRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).strokeBorder(Theme.hairline))
        .help(model.destination?.path ?? "")
    }
}
