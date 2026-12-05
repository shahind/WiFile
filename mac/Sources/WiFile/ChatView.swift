import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WiFileCore

/// Chat with everyone or one device: text, links, images and any file (folders are zipped).
struct ChatView: View {
    @EnvironmentObject var model: AppModel
    @State private var input = ""
    @State private var renamingMe = false
    @State private var newName = ""
    @State private var dropTargeted = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            messageList
            Divider()
            composer
        }
        .overlay(dropTargeted ? RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 3).padding(2) : nil)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { p in loadURLs(p) { model.sendFiles($0) }; return true }
        .onChange(of: inputFocused) { model.chatInputFocused = $0 }
        .sheet(isPresented: $renamingMe) {
            RenameSheet(title: "Your name, as other devices see it", name: $newName) {
                model.rename(newName); renamingMe = false
            } cancel: { renamingMe = false }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { newName = model.myName; renamingMe = true } label: {
                Label(model.myName, systemImage: "person.crop.circle").lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help("Change my name")
            Spacer()
            Text(model.peers.isEmpty ? "No one else online" : "\(model.peers.count) online")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.messages.isEmpty {
                        Text("Messages and files you send appear on the other devices right away. Received files are saved in Downloads › WiFile.")
                            .font(.callout).foregroundStyle(.secondary).padding(.top, 30).frame(maxWidth: .infinity)
                            .multilineTextAlignment(.center)
                    }
                    ForEach(model.messages) { m in
                        MessageRow(message: m).id(m.id)
                    }
                }
                .padding(10)
            }
            .onChange(of: model.messages.count) { _ in
                if let last = model.messages.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            .onAppear { if let last = model.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var composer: some View {
        VStack(spacing: 6) {
            HStack {
                Text("To:").foregroundStyle(.secondary)
                Picker("", selection: $model.recipient) {
                    Text("Everyone").tag(String?.none)
                    ForEach(model.peers) { p in Text(p.name).tag(String?.some(p.id)) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            .font(.callout)
            HStack(alignment: .bottom, spacing: 6) {
                Button { pickFiles() } label: { Image(systemName: "paperclip").font(.system(size: 15)) }
                    .buttonStyle(.borderless).help("Send files or folders")
                TextField("Message \(model.recipientName(model.recipient))", text: $input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($inputFocused)
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                    .onSubmit(send)
                Button(action: send) { Image(systemName: "paperplane.fill").font(.system(size: 15)) }
                    .buttonStyle(.borderless)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Send (Return)")
            }
        }
        .padding(10)
    }

    private func send() {
        model.sendText(input)
        input = ""
        inputFocused = true
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.title = "Send files"
        panel.prompt = "Send"
        if panel.runModal() == .OK { model.sendFiles(panel.urls) }
    }
}

struct MessageRow: View {
    @EnvironmentObject var model: AppModel
    let message: ChatMessage

    static let imageExt: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "heic", "webp", "ico"]

    var body: some View {
        let m = message
        VStack(alignment: m.outgoing ? .trailing : .leading, spacing: 3) {
            Text(header).font(.caption).foregroundStyle(.secondary)
            Group {
                if m.isFile { fileBody } else { textBody }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(m.outgoing ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.14)))
            .contextMenu { menu }
        }
        .frame(maxWidth: .infinity, alignment: m.outgoing ? .trailing : .leading)
    }

    private var header: String {
        let m = message
        let who = m.outgoing ? "You → \(m.to == nil ? "Everyone" : (m.toName ?? "?"))"
            : (m.fromName ?? "Unknown") + (m.to == nil ? "" : " → you")
        let when = m.date.formatted(Calendar.current.isDateInToday(m.date) ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute())
        let st = m.status ?? ""
        return who + "  ·  " + when + (st.isEmpty ? "" : "  ·  " + st)
    }

    private var textBody: some View {
        Text(linkified(message.text ?? ""))
            .textSelection(.enabled)
            .frame(maxWidth: 420, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var fileBody: some View {
        let m = message
        let path = m.localPath ?? ""
        let ext = ((m.fileName ?? "") as NSString).pathExtension.lowercased()
        return Button { open() } label: {
            VStack(alignment: .leading, spacing: 6) {
                if Self.imageExt.contains(ext), let img = NSImage(contentsOfFile: path) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 260, maxHeight: 200).clipShape(RoundedRectangle(cornerRadius: 6))
                }
                HStack(spacing: 8) {
                    Image(nsImage: FileManager.default.fileExists(atPath: path) ? NSWorkspace.shared.icon(forFile: path)
                          : NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data))
                        .resizable().frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(m.fileName ?? "file").lineLimit(1)
                        Text(PathUtil.formatSize(m.fileSize)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .help("Open")
    }

    @ViewBuilder private var menu: some View {
        let m = message
        if m.isFile {
            Button("Open") { open() }
            Button("Show in Finder") { if let p = m.localPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } }
        } else {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(m.text ?? "", forType: .string)
            }
        }
        Divider()
        Button("Delete for Me") { model.deleteMessage(m, everyone: false) }
        if m.outgoing { Button("Delete for Everyone") { model.deleteMessage(m, everyone: true) } }
    }

    private func open() {
        guard let p = message.localPath, FileManager.default.fileExists(atPath: p) else {
            model.showMessage("File not found", "\(message.fileName ?? "The file") is no longer on this Mac.")
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    private func linkified(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return a }
        for match in det.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let url = match.url, let r = Range(match.range, in: s),
                  let lo = AttributedString.Index(r.lowerBound, within: a), let hi = AttributedString.Index(r.upperBound, within: a) else { continue }
            a[lo..<hi].link = url
        }
        return a
    }
}
