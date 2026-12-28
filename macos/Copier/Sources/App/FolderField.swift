import CopierCore
import SwiftUI

/// Names the folder a day, or everything ticked, goes into. The field holds the whole
/// name: a new one starts with the date and waits for a title, a folder that already
/// exists has a blue icon. The tag says which destination it is at, the chevron lists all.
struct FolderField: View {
    @Bindable var model: BackupModel
    let key: ShootKey
    /// The days that go into this folder, oldest first.
    let days: [Day?]
    var isLarge = false
    @FocusState private var isFocused: Bool

    private var font: Font { .system(size: isLarge ? 14 : 13) }

    var body: some View {
        let exists = model.isExistingFolder(for: key)
        let name = model.nameText(for: key)
        HStack(spacing: 4) {
            Image(systemName: exists ? "folder.fill" : "folder.badge.plus")
                .font(.system(size: 13))
                .foregroundStyle(exists ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 22)
                .accessibilityLabel(exists ? "Existing folder" : "New folder")

            TextField(
                model.folderName(for: model.folderDay(for: key), target: model.target(for: key)),
                text: Binding(get: { model.nameText(for: key) }, set: { model.setName($0, for: key) })
            )
            .textFieldStyle(.plain)
            .font(font)
            .focused($isFocused)
            // A field cuts a long name off mid-letter, so a label stands in until it is edited.
            .opacity(isFocused || model.awaitsTitle(for: key) ? 1 : 0)
            .overlay(alignment: .leading) {
                if !isFocused, !model.awaitsTitle(for: key) {
                    Text(name)
                        .font(font)
                        .lineLimit(1)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: isFocused) { _, isFocused in
                if isFocused, model.awaitsTitle(for: key) { moveToTitle() }
            }
            .overlay(alignment: .leading) {
                if model.awaitsTitle(for: key) {
                    HStack(spacing: 0) {
                        Text(name).hidden()
                        Text("Add title").foregroundStyle(.tertiary)
                    }
                    .font(font)
                    .lineLimit(1)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }

            if key != .shared, let place = model.placeName(for: key) {
                TagChip(text: place)
                    .fixedSize()
            } else if exists {
                TagChip(text: "Existing")
            }

            Menu {
                FolderChoices(model: model, key: key, days: days) { isFocused = true }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .accessibilityLabel("Choose folder")
        }
        .padding(.horizontal, 6)
        .frame(height: isLarge ? 34 : 30)
        .background(Theme.fieldBackground, in: .rect(cornerRadius: Theme.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .strokeBorder(isFocused ? Color.accentColor : Theme.hairline)
        )
        .help(exists ? "Adds to the existing folder \(name)" : name)
    }

    /// A focused field selects all of its text, so typing a title would replace the date.
    private func moveToTitle() {
        DispatchQueue.main.async {
            let editors = NSApp.windows.lazy.compactMap { $0.firstResponder as? NSTextView }
            editors.first { $0.isFieldEditor }?.moveToEndOfDocument(nil)
        }
    }
}

/// The menu: the folder that has the RAWs, a new folder at any destination, or one that
/// exists. One folder for everything stays at the destination shown beside it.
private struct FolderChoices: View {
    let model: BackupModel
    let key: ShootKey
    let days: [Day?]
    let editTitle: () -> Void

    private var places: [BackupDestination] {
        let all = model.reachableDestinations
        return key == .shared ? all.filter { $0.url.path == model.destination?.path } : all
    }

    var body: some View {
        let raws = model.rawFolder(for: key)
        let sameDay = places.flatMap { place in
            model.sameDayFolders(for: days, at: place).map { place.url(ofFolder: $0) }
        }.filter { $0 != raws }
        if let raws {
            Section("Has the RAWs of this day") { folder(raws) }
        }
        if !sameDay.isEmpty {
            Section("Same day") { ForEach(sameDay, id: \.self) { folder($0) } }
        }
        Section("New folder") {
            ForEach(places) { place in
                ForEach(dates, id: \.self) { day in
                    Button(key == .shared ? "\(model.newFolderPrefix(for: day))…" : "On \(place.name)") {
                        model.setNewFolder(dated: day, at: place.url, for: key)
                        editTitle()
                    }
                }
            }
        }
        Section("Existing folder") {
            ForEach(places.filter { !$0.folders.isEmpty }) { place in
                Menu(place.name) {
                    ForEach(place.folders.sorted(by: >), id: \.self) { name in
                        Button(name) { model.setExistingFolder(place.url(ofFolder: name), for: key) }
                    }
                }
            }
        }
        Divider()
        Button("Choose another folder…") {
            if let url = FolderPanel.chooseFolder(title: "Choose a folder", start: model.destination) {
                model.setExistingFolder(url, for: key)
            }
        }
    }

    private func folder(_ url: URL) -> some View {
        let isOn = model.target(for: key) == .existing(url)
        return Toggle(url.lastPathComponent, isOn: Binding(get: { isOn }, set: { _ in model.setExistingFolder(url, for: key) }))
    }

    /// The first day, and the last one when several go into the folder.
    private var dates: [Day?] {
        guard let first = days.first, let last = days.last else { return [] }
        return first == last ? [first] : [first, last]
    }
}
