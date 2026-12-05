import AppKit
import SwiftUI
import WiFileCore

/// Left: the shared folder. Right: the chat. Bottom: sync status.
struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.inboundBlocked { firewallBanner }
            HSplitView {
                FilesView().frame(minWidth: 380, idealWidth: 620)
                ChatView().frame(minWidth: 300, idealWidth: 380, maxWidth: 600)
            }
            Divider()
            statusBar
        }
        .frame(minWidth: 760, minHeight: 460)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if model.status.busy == true { ProgressView().controlSize(.small) }
            else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            Text(model.status.text).lineLimit(1).truncationMode(.middle)
            Spacer()
            Image(systemName: "wifi").foregroundStyle(model.peers.isEmpty ? Color.secondary : Color.accentColor)
            Text(peersText).lineLimit(1).foregroundStyle(.secondary).help(model.peers.map(\.name).joined(separator: "\n"))
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var peersText: String {
        switch model.peers.count {
        case 0: return "Looking for other devices…"
        case 1: return "Connected to \(model.peers[0].name)"
        default: return "Connected to \(model.peers.count) devices"
        }
    }

    private var firewallBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield").foregroundStyle(.orange)
            Text("Other devices can't connect to this Mac directly, so transfers take a detour. If the macOS firewall is on, allow incoming connections for WiFile.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Firewall Settings…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")!)
            }
            Button { model.inboundBlocked = false } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
    }
}
