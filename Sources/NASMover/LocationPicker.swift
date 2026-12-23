import SwiftUI

/// Pick a NAS and a share, then browse folders.
/// - Single mode (`checked == nil`): the folder you're looking at is the selection.
/// - Checkbox mode: tick any folders (across different places); clicking a name opens it.
///   Ticked folders can also be deleted (moved to that share's recycle bin).
struct LocationPicker: View {
    let title: String
    @Binding var location: Location?
    var checked: Binding<[Location]>? = nil
    var defaultHost: HostID = .qnap
    /// Only `defaultHost` can be chosen (the NAS switch is hidden).
    var lockHost = false

    @EnvironmentObject var shares: ShareStore
    @State private var host: HostID = .qnap
    @State private var folders: [String] = []
    @State private var loading = false
    @State private var error: String?
    @State private var filter = ""
    @State private var pendingDelete: [Location] = []
    @State private var deleting = false
    @State private var notice: String?
    @State private var sizeOwner = UUID().uuidString
    @State private var newFolderName = ""
    @State private var askingNewFolder = false

    private var multi: Bool { checked != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if !lockHost {
                Picker("NAS", selection: $host) {
                    ForEach(HostID.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Picker("Share", selection: shareBinding) {
                Text("Choose a share…").tag(Share?.none)
                ForEach(shares.list(host)) { s in Text(s.name).tag(Share?.some(s)) }
            }
            .labelsHidden()
            // macOS keeps a menu Picker's old items when only the list changes (selection stays nil),
            // so switching NAS showed the other box's shares. Rebuild it whenever the list changes.
            .id(shareMenuID)

            if let loc = location, loc.host == host {
                HStack(spacing: 6) {
                    Button { location = loc.parent } label: { Image(systemName: "chevron.left") }
                        .disabled(loc.parent == nil)
                        .help("Up one folder")
                    if multi && !loc.rel.isEmpty {
                        Toggle("", isOn: isChecked(loc)).toggleStyle(.checkbox).labelsHidden()
                            .help("Select this folder")
                    }
                    Text(loc.breadcrumb)
                        .font(.callout.weight(.medium))
                        .lineLimit(2)
                        .truncationMode(.head)
                        .textSelection(.enabled)
                    Spacer()
                    Button { newFolderName = ""; askingNewFolder = true } label: { Image(systemName: "folder.badge.plus") }
                        .help("New folder here")
                        .disabled(inRecycle(loc) || loading)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(multi ? 0.06 : 0.12)))

                HStack {
                    TextField("Filter folders", text: $filter).textFieldStyle(.roundedBorder)
                    if multi && !filteredFolders.isEmpty {
                        Button(allShownChecked(loc) ? "Clear All" : "Select All") { toggleAll(loc) }
                            .controlSize(.small)
                    }
                }

                ZStack {
                    List(filteredFolders, id: \.self) { name in
                        HStack(spacing: 8) {
                            if multi {
                                Toggle("", isOn: isChecked(loc.child(name))).toggleStyle(.checkbox).labelsHidden()
                            }
                            Button { location = loc.child(name); filter = "" } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                                    Text(name)
                                    Spacer()
                                    FolderSizeText(parent: loc, name: name)
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Open \(name)")
                        }
                        .contextMenu {
                            if multi && !inRecycle(loc) {
                                Button("Delete…", role: .destructive) { pendingDelete = [loc.child(name)] }
                            }
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(minHeight: 200)
                    if loading || deleting { ProgressView() }
                    else if let error { Text(error).foregroundStyle(.red).padding() }
                    else if folders.isEmpty { Text("No subfolders").foregroundStyle(.secondary) }
                }

                if let notice {
                    Label(notice, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                }
                if let checked, !checked.wrappedValue.isEmpty {
                    SelectedChips(items: checked, onDelete: deleting ? nil : {
                        // A ticked folder inside another ticked folder goes along with it.
                        let all = checked.wrappedValue.filter { !inRecycle($0) }
                        pendingDelete = all.filter { l in
                            !all.contains { $0 != l && $0.host == l.host && $0.share == l.share && l.rel.hasPrefix($0.rel + "/") }
                        }
                    })
                }
            } else {
                Text("Choose a share to browse.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 200, maxHeight: 400)
                    .background(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            }
        }
        .onAppear { host = location?.host ?? defaultHost }
        .onChange(of: host) { _, h in if location != nil && location?.host != h { location = nil } }
        .onChange(of: location) { _, l in if let l, l.host != host { host = l.host } }
        .task(id: location) { await load() }
        .alert("New folder in \(location?.displayName ?? "")", isPresented: $askingNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") { Task { await createFolder() } }
                .disabled(!validFolderName)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(multi ? "It's created on the \(host.name) right away." : "It's created on the \(host.name) right away and opened, ready to use.")
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })) {
            let items = pendingDelete
            Button("Move to Recycle Bin", role: .destructive) { Task { await delete(items) } }
        } message: {
            Text(deleteMessage)
        }
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete “\(pendingDelete[0].displayName)”?" : "Delete \(pendingDelete.count) folders?"
    }

    private var deleteMessage: String {
        let shown = pendingDelete.prefix(8).map { "• " + $0.breadcrumb }.joined(separator: "\n")
        let more = pendingDelete.count > 8 ? "\n…and \(pendingDelete.count - 8) more" : ""
        var shares: [Share] = []
        for l in pendingDelete where !shares.contains(l.share) { shares.append(l.share) }
        let notes = shares.map { shares.count == 1 ? "They move to \($0.binName) right away.\n\n\($0.binNote)" : "\($0.host.name) › \($0.name): \($0.binName). \($0.binNote)" }
        return shown + more + "\n\n" + notes.joined(separator: "\n\n")
    }

    private func inRecycle(_ l: Location) -> Bool {
        l.rel.split(separator: "/").first.map(String.init) == Share.recycleFolder
    }

    /// Ticked folders can sit in different places, so recycle them one parent folder at a time.
    private func delete(_ items: [Location]) async {
        deleting = true
        error = nil
        notice = nil
        var groups: [Location: [String]] = [:]
        for l in items { if let p = l.parent { groups[p, default: []].append(l.displayName) } }
        var done = 0
        var failures: [String] = []
        for (parent, names) in groups {
            do {
                _ = try await NAS.moveToRecycle(parent, names)
                done += names.count
                let gone = names.map { parent.child($0) }
                checked?.wrappedValue.removeAll { l in
                    gone.contains { $0.share == l.share && (l.rel == $0.rel || l.rel.hasPrefix($0.rel + "/")) }
                }
            } catch {
                failures.append("\(parent.breadcrumb): \(error.localizedDescription)")
            }
        }
        for parent in groups.keys { SizeCache.shared.invalidate(parent) }
        if done > 0 { notice = "Moved \(done) folder\(done == 1 ? "" : "s") to the recycle bin." }
        await load()
        if !failures.isEmpty { error = "Couldn't delete everything — " + failures.joined(separator: "; ") }
        deleting = false
    }

    private var filteredFolders: [String] {
        filter.isEmpty ? folders : folders.filter { $0.localizedCaseInsensitiveContains(filter) }
    }

    private var shareMenuID: String { host.rawValue + "|" + shares.list(host).map(\.id).joined(separator: "|") }

    private var shareBinding: Binding<Share?> {
        Binding(
            get: { location?.host == host ? location?.share : nil },
            set: { s in location = s.map { Location(share: $0) } }
        )
    }

    private func isChecked(_ l: Location) -> Binding<Bool> {
        Binding(
            get: { checked?.wrappedValue.contains(l) ?? false },
            set: { on in
                guard let checked else { return }
                if on {
                    if !checked.wrappedValue.contains(l) { checked.wrappedValue.append(l) }
                } else {
                    checked.wrappedValue.removeAll { $0 == l }
                }
            }
        )
    }

    private func allShownChecked(_ loc: Location) -> Bool {
        guard let checked else { return false }
        return filteredFolders.allSatisfy { checked.wrappedValue.contains(loc.child($0)) }
    }

    private func toggleAll(_ loc: Location) {
        guard let checked else { return }
        let items = filteredFolders.map { loc.child($0) }
        if allShownChecked(loc) {
            checked.wrappedValue.removeAll { items.contains($0) }
        } else {
            for i in items where !checked.wrappedValue.contains(i) { checked.wrappedValue.append(i) }
        }
    }

    private var validFolderName: Bool {
        let n = newFolderName.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && !n.contains("/") && !n.hasPrefix(".") && n != Share.recycleFolder && !folders.contains(n)
    }

    private func createFolder() async {
        guard let loc = location, validFolderName else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        do {
            let made = try await NAS.makeFolder(loc, name)
            if multi {
                await load()
                notice = "Created \(name)"
            } else {
                location = made
                filter = ""
            }
        } catch {
            self.error = "Couldn't create \(name): \(error.localizedDescription)"
        }
    }

    private func load() async {
        guard let loc = location else { folders = []; return }
        loading = true
        error = nil
        if !deleting { notice = nil }
        do {
            folders = try await NAS.folders(loc)
            SizeCache.shared.request(sizeOwner, loc, folders)
        } catch {
            folders = []
            self.error = error.localizedDescription
        }
        loading = false
    }
}

/// The ticked folders, each removable.
struct SelectedChips: View {
    @Binding var items: [Location]
    /// When set, shows a Delete… button for the ticked folders.
    var onDelete: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(items.count) selected").font(.caption.weight(.semibold))
                Spacer()
                if let onDelete {
                    Button("Delete…", role: .destructive, action: onDelete).controlSize(.small)
                        .help("Move the ticked folders to the recycle bin")
                }
                Button("Clear") { items.removeAll() }.controlSize(.small).buttonStyle(.link)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(items, id: \.self) { l in
                        HStack(spacing: 6) {
                            Button { items.removeAll { $0 == l } } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                            Image(systemName: "folder.fill").foregroundStyle(.blue)
                            Text(l.breadcrumb).font(.caption).lineLimit(1).truncationMode(.head)
                        }
                    }
                }
            }
            .frame(maxHeight: 90)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12)))
    }
}
