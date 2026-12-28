import CopierCore
import SwiftUI

/// Names the folder a day, or everything ticked, goes into. The field holds the whole
/// name: a new one starts with the date and waits for a title, a folder that already
/// exists says so. The chevron lists both.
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

            if exists {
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

/// The menu: a new folder dated after the first or last day, or one that exists.
private struct FolderChoices: View {
    let model: BackupModel
    let key: ShootKey
    let days: [Day?]
    let editTitle: () -> Void

    var body: some View {
        let choices = model.folderChoices(for: days)
        Section("New folder") {
            ForEach(prefixes, id: \.self) { prefix in
                Button("\(prefix)…") {
                    model.setName(prefix, for: key)
                    editTitle()
                }
            }
        }
        if !choices.sameDay.isEmpty {
            Section("Same day") { folders(choices.sameDay) }
        }
        if !choices.others.isEmpty {
            Section("Existing in \(model.destination?.lastPathComponent ?? "destination")") { folders(choices.others) }
        }
        Divider()
        Button("Choose another folder…") {
            if let url = FolderPanel.chooseFolder(title: "Choose a folder", start: model.destination) {
                model.setExistingFolder(url, for: key)
            }
        }
    }

    private func folders(_ names: [String]) -> some View {
        ForEach(names, id: \.self) { name in
            Button(name) { model.setName(name, for: key) }
        }
    }

    private var prefixes: [String] {
        guard let first = days.first, let last = days.last else { return [] }
        return (first == last ? [first] : [first, last]).map(model.newFolderPrefix(for:))
    }
}
