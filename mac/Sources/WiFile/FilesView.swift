import AppKit
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers
import WiFileCore

/// The shared folder: a Finder-like browser of ~/WiFile with drag and drop in and out.
struct FilesView: View {
    @EnvironmentObject var model: AppModel
    @State private var renaming: FileItem?
    @State private var newName = ""
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                if model.viewMode == "icons" { iconGrid } else { table }
                if model.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 34)).foregroundStyle(.tertiary)
                        Text("Drop files here to share them with every device on this network")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }
                    .padding(40)
                    .allowsHitTesting(false)
                }
            }
            .overlay(dropTargeted ? RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 3).padding(2) : nil)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                loadURLs(providers) { model.importFiles($0) }
                return true
            }
        }
        .sheet(item: $renaming) { item in
            RenameSheet(title: "Rename “\(item.name)”", name: $newName) {
                model.renameItem(item, to: newName)
                renaming = nil
            } cancel: { renaming = nil }
        }
    }

    // MARK: toolbar with a clickable path

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { model.goUp() } label: { Image(systemName: "chevron.left") }
                .disabled(model.folder.path == model.root.path)
                .help("Up one folder")
            HStack(spacing: 2) {
                ForEach(Array(model.breadcrumb.enumerated()), id: \.element) { i, url in
                    if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                    Button(model.title(for: url)) { model.open(folder: url) }
                        .buttonStyle(.plain)
                        .font(i == model.breadcrumb.count - 1 ? .headline : .body)
                        .foregroundStyle(i == model.breadcrumb.count - 1 ? .primary : .secondary)
                        .onDrop(of: [.fileURL], isTargeted: nil) { p in loadURLs(p) { model.importFiles($0, into: url) }; return true }
                }
            }
            .lineLimit(1)
            Spacer()
            Button { model.newFolder() } label: { Image(systemName: "folder.badge.plus") }.help("New folder")
            Button { model.paste() } label: { Image(systemName: "doc.on.clipboard") }
                .help("Paste (⌘V) — files, or an image/text from the clipboard")
            Picker("", selection: Binding(get: { model.viewMode }, set: { model.setViewMode($0) })) {
                Image(systemName: "list.bullet").tag("list")
                Image(systemName: "square.grid.2x2").tag("icons")
            }
            .pickerStyle(.segmented)
            .frame(width: 80)
            .help("View")
            Button { model.revealInFinder([]) } label: { Image(systemName: "macwindow") }.help("Open in Finder")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    // MARK: list

    private var table: some View {
        Table(of: FileItem.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 18, height: 18)
                    Text(item.name).lineLimit(1)
                }
            }
            .width(min: 160, ideal: 280)
            TableColumn("Date Modified", value: \.modified) { item in
                Text(item.modified, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 150)
            TableColumn("Size", value: \.size) { item in
                Text(item.isDir ? "--" : PathUtil.formatSize(item.size)).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 70)
            TableColumn("Kind", value: \.kind) { item in Text(item.kind).foregroundStyle(.secondary) }
                .width(min: 60, ideal: 100)
        } rows: {
            ForEach(model.items) { item in
                TableRow(item).itemProvider { NSItemProvider(contentsOf: item.url) }
            }
        }
        .onChange(of: model.sortOrder) { _ in model.sortItems() }
        .contextMenu(forSelectionType: URL.self) { urls in
            contextMenu(for: urls)
        } primaryAction: { urls in
            if let u = urls.first, let item = model.items.first(where: { $0.url == u }) { model.openItem(item) }
        }
    }

    // MARK: icons

    private var iconGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                ForEach(model.items) { item in
                    IconCell(item: item, selected: model.selection.contains(item.url))
                        .onTapGesture(count: 2) { model.openItem(item) }
                        .simultaneousGesture(TapGesture().onEnded {
                            if NSEvent.modifierFlags.contains(.command) {
                                if model.selection.contains(item.url) { model.selection.remove(item.url) } else { model.selection.insert(item.url) }
                            } else { model.selection = [item.url] }
                        })
                        .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
                        .contextMenu { contextMenu(for: model.selection.contains(item.url) ? model.selection : [item.url]) }
                        .onDrop(of: [.fileURL], isTargeted: nil) { p in
                            guard item.isDir else { return false }
                            loadURLs(p) { model.importFiles($0, into: item.url) }
                            return true
                        }
                }
            }
            .padding(12)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onTapGesture { model.selection = [] }
        .contextMenu { contextMenu(for: []) }
    }

    // MARK: context menu

    @ViewBuilder
    private func contextMenu(for urls: Set<URL>) -> some View {
        let items = model.items.filter { urls.contains($0.url) }
        if items.isEmpty {
            Button("New Folder") { model.newFolder() }
            Button("Paste") { model.paste() }
            Divider()
            Button("Open in Finder") { model.revealInFinder([]) }
        } else {
            Button("Open") { items.forEach(model.openItem) }
            Button("Show in Finder") { model.revealInFinder(items.map(\.url)) }
            Divider()
            if items.count == 1 {
                Button("Rename…") { newName = items[0].name; renaming = items[0] }
            }
            Button("Copy") { model.selection = urls; model.copySelection() }
            Button("Move to Trash") { model.trash(items.map(\.url)) }
            Divider()
            Button("New Folder") { model.newFolder() }
        }
    }
}

struct IconCell: View {
    let item: FileItem
    let selected: Bool
    @State private var thumb: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            Image(nsImage: thumb ?? NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
            Text(item.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
                .background(selected ? RoundedRectangle(cornerRadius: 4).fill(Color.accentColor) : nil)
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .frame(width: 100, height: 104)
        .padding(4)
        .background(selected ? RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15)) : nil)
        .contentShape(Rectangle())
        .task(id: item.modified) { await loadThumbnail() }
    }

    private func loadThumbnail() async {
        guard !item.isDir else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 64, height: 64), scale: scale, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            thumb = rep.nsImage
        }
    }
}

struct RenameSheet: View {
    let title: String
    @Binding var name: String
    let commit: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("Name", text: $name).frame(width: 300).onSubmit(commit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Rename", action: commit).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// Resolves dropped item providers to file URLs (on the main thread).
func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
    let group = DispatchGroup()
    var urls: [URL] = []
    let lock = NSLock()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let url { lock.lock(); urls.append(url); lock.unlock() }
            group.leave()
        }
    }
    group.notify(queue: .main) { if !urls.isEmpty { done(urls) } }
}
