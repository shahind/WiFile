import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WiFileCore

/// One file or folder shown in the shared-folder pane.
struct FileItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDir: Bool
    let size: Int64
    let modified: Date
    let kind: String
    var id: URL { url }
}

struct PeerInfo: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Everything the UI shows, fed by the engine's callbacks (which arrive on background threads).
@MainActor
final class AppModel: ObservableObject {
    let node: WiFileNode
    let root: URL

    @Published var peers: [PeerInfo] = []
    @Published var status = SyncStatus(busy: true, text: "Starting…", pending: 0)
    @Published var myName: String
    @Published var inboundBlocked = false

    // Files pane
    @Published var folder: URL
    @Published var items: [FileItem] = []
    @Published var selection = Set<URL>()
    @Published var sortOrder = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)]
    @Published var viewMode: String

    // Chat
    @Published var messages: [ChatMessage] = []
    @Published var recipient: String? = nil   // nil = everyone
    @Published var chatInputFocused = false

    private var reloadPending = false

    init(node: WiFileNode) {
        self.node = node
        root = URL(fileURLWithPath: node.config.sharedDir, isDirectory: true).standardizedFileURL
        folder = root
        myName = node.name
        viewMode = node.settings.viewMode ?? "list"
        messages = node.chat.loadHistory()
        status = node.sync.currentStatus

        node.discovery.peersChanged = { [weak self] in Task { @MainActor in self?.refreshPeers() } }
        node.sync.statusChanged = { [weak self] st in Task { @MainActor in self?.status = st } }
        node.sync.itemChanged = { [weak self] _, _, _ in Task { @MainActor in self?.scheduleReload() } }
        node.connector.inboundBlocked = { [weak self] in Task { @MainActor in self?.inboundBlocked = true } }
        node.chat.messageReceived = { [weak self] m in Task { @MainActor in self?.received(m) } }
        node.chat.messageUpdated = { [weak self] _ in Task { @MainActor in self?.objectWillChange.send() } }
        node.chat.messageDeleted = { [weak self] id in Task { @MainActor in self?.messages.removeAll { $0.id == id } } }
        refreshPeers()
        reload()
    }

    // MARK: peers

    func refreshPeers() {
        peers = node.peers.map { PeerInfo(id: $0.id, name: $0.name) }
        if let r = recipient, !peers.contains(where: { $0.id == r }) { recipient = nil }
    }

    func rename(_ name: String) {
        node.rename(name)
        myName = node.name
    }

    // MARK: files

    var breadcrumb: [URL] {
        var list: [URL] = []
        var u = folder
        while u.path.count >= root.path.count {
            list.insert(u, at: 0)
            if u.path == root.path { break }
            u = u.deletingLastPathComponent()
        }
        return list
    }

    func title(for url: URL) -> String { url.path == root.path ? "WiFile" : url.lastPathComponent }

    func open(folder url: URL) {
        folder = url.standardizedFileURL
        selection = []
        reload()
    }

    func goUp() {
        guard folder.path != root.path else { return }
        open(folder: folder.deletingLastPathComponent())
    }

    func scheduleReload() {
        if reloadPending { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.reloadPending = false
            self?.reload()
        }
    }

    func reload() {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: folder.path, isDirectory: &isDir) || !isDir.boolValue {
            // The folder we were looking at vanished (e.g. deleted on another machine).
            if folder.path != root.path { folder = root; return reload() }
            items = []
            return
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey, .isSymbolicLinkKey]
        let urls = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        items = urls.compactMap { u in
            let name = u.lastPathComponent
            if PathUtil.isIgnored(name) { return nil }
            let v = try? u.resourceValues(forKeys: Set(keys))
            return FileItem(url: u.standardizedFileURL, name: name, isDir: v?.isDirectory ?? false,
                            size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate ?? .distantPast,
                            kind: v?.localizedTypeDescription ?? "")
        }
        sortItems()
        selection = selection.filter { s in items.contains { $0.url == s } }
        node.sync.requestScan()
    }

    func sortItems() {
        // Folders first, then the chosen column order.
        items.sort { a, b in
            if a.isDir != b.isDir { return a.isDir }
            for c in sortOrder {
                switch c.compare(a, b) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return false
        }
    }

    func setViewMode(_ m: String) {
        viewMode = m
        node.settings.viewMode = m
        node.settings.save()
    }

    func openItem(_ item: FileItem) {
        if item.isDir { open(folder: item.url) } else { NSWorkspace.shared.open(item.url) }
    }

    func revealInFinder(_ urls: [URL]) {
        if urls.isEmpty { NSWorkspace.shared.open(folder) } else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func newFolder() {
        let url = URL(fileURLWithPath: PathUtil.uniquePath(folder.path, "New Folder"))
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            reload()
            selection = [url.standardizedFileURL]
        } catch { showError("Could not create the folder", error) }
    }

    func renameItem(_ item: FileItem, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != item.name else { return }
        guard PathUtil.isSafeName(name) else {
            showMessage("That name can't be used", "Names must also work on Windows PCs, so they can't contain \\ / : * ? \" < > | or end with a dot or space.")
            return
        }
        let dest = item.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            if dest.path.lowercased() == item.url.path.lowercased() {
                // Case-only rename on a case-insensitive volume: go through a temporary name.
                let tmp = item.url.deletingLastPathComponent().appendingPathComponent(".wifile-rename-" + UUID().uuidString)
                try FileManager.default.moveItem(at: item.url, to: tmp)
                try FileManager.default.moveItem(at: tmp, to: dest)
            } else {
                try FileManager.default.moveItem(at: item.url, to: dest)
            }
            reload()
            selection = [dest.standardizedFileURL]
        } catch { showError("Could not rename \(item.name)", error) }
    }

    func trash(_ urls: [URL]) {
        for u in urls {
            do { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            catch { showError("Could not move \(u.lastPathComponent) to the Trash", error) }
        }
        reload()
    }

    /// Copies (or moves, within the shared folder) files into a folder of the share.
    func importFiles(_ urls: [URL], into dest: URL? = nil) {
        let target = dest ?? folder
        let fm = FileManager.default
        for src in urls {
            let s = src.standardizedFileURL
            if s.deletingLastPathComponent().path == target.path { continue } // dropped onto its own folder
            if target.path == s.path || target.path.hasPrefix(s.path + "/") { continue } // into itself
            let name = PathUtil.isSafeName(s.lastPathComponent) ? s.lastPathComponent : PathUtil.safeFileName(s.lastPathComponent)
            let to = URL(fileURLWithPath: PathUtil.uniquePath(target.path, name))
            do {
                if s.path.hasPrefix(root.path + "/") { try fm.moveItem(at: s, to: to) } // reorganising inside the share
                else { try fm.copyItem(at: s, to: to) }
            } catch { showError("Could not copy \(s.lastPathComponent)", error) }
        }
        reload()
    }

    func copySelection() {
        let urls = Array(selection)
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
    }

    /// Paste files, or an image / text from the clipboard as a new file.
    func paste() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            importFiles(urls)
            return
        }
        let stamp = Self.stamp()
        if let png = Self.pastedImagePNG(pb) {
            let url = URL(fileURLWithPath: PathUtil.uniquePath(folder.path, "Pasted image \(stamp).png"))
            try? png.write(to: url)
        } else if let text = pb.string(forType: .string), !text.isEmpty {
            let url = URL(fileURLWithPath: PathUtil.uniquePath(folder.path, "Pasted text \(stamp).txt"))
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        reload()
    }

    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f.string(from: Date())
    }

    static func pastedImagePNG(_ pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png) { return png }
        guard let img = NSImage(pasteboard: pb), let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: chat

    private func received(_ m: ChatMessage) {
        messages.append(m)
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
            Notifier.post(title: m.fromName ?? "WiFile", body: m.isFile ? "Sent \(m.fileName ?? "a file")" : (m.text ?? ""))
        }
    }

    func sendText(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        messages.append(node.chat.sendText(t, to: recipient))
    }

    /// Sends files; folders travel as a zip.
    func sendFiles(_ urls: [URL]) {
        let to = recipient
        for u in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let dir = (node.config.dataDir as NSString).appendingPathComponent("sent")
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let zip = PathUtil.uniquePath(dir, u.lastPathComponent + ".zip")
                Task.detached {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", u.path, zip]
                    try? p.run()
                    p.waitUntilExit()
                    await MainActor.run {
                        if p.terminationStatus == 0 { self.messages.append(self.node.chat.sendFile(zip, to: to)) }
                        else { self.showMessage("Could not send \(u.lastPathComponent)", "Zipping the folder failed.") }
                    }
                }
            } else {
                messages.append(node.chat.sendFile(u.path, to: to))
            }
        }
    }

    /// Sends files or an image from the clipboard. Returns false if there was nothing to send.
    func sendPasteboard() -> Bool {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            sendFiles(urls)
            return true
        }
        if pb.string(forType: .string) == nil, let png = Self.pastedImagePNG(pb) {
            let dir = (node.config.dataDir as NSString).appendingPathComponent("sent")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let file = PathUtil.uniquePath(dir, "Screenshot \(Self.stamp()).png")
            try? png.write(to: URL(fileURLWithPath: file))
            sendFiles([URL(fileURLWithPath: file)])
            return true
        }
        return false
    }

    func deleteMessage(_ m: ChatMessage, everyone: Bool) {
        node.chat.delete(m, everyone: everyone)
    }

    func recipientName(_ id: String?) -> String {
        guard let id else { return "Everyone" }
        return peers.first { $0.id == id }?.name ?? "Everyone"
    }

    // MARK: errors

    func showError(_ title: String, _ error: Error) { showMessage(title, error.localizedDescription) }

    func showMessage(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = .warning
        a.runModal()
    }
}
