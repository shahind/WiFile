import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications
import WiFileCore

/// Command line: --profile NAME runs an isolated second instance (for testing on one Mac),
/// --minimized starts in the menu bar only.
enum Launch {
    static let args = CommandLine.arguments
    static var profile: String? {
        guard let i = args.firstIndex(of: "--profile"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    static var minimized: Bool { args.contains("--minimized") }
    static var instanceId: String { "WiFile" + (profile.map { "-" + $0 } ?? "") }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    var node: WiFileNode!
    var model: AppModel!
    var window: NSWindow!
    var statusItem: NSStatusItem!
    var lockFd: Int32 = -1
    var keyMonitor: Any?

    func applicationDidFinishLaunching(_ note: Notification) {
        let cfg = NodeConfig.default(profile: Launch.profile)
        guard acquireInstanceLock(cfg.dataDir) else {
            // Bring the running instance to the front instead.
            DistributedNotificationCenter.default().postNotificationName(.init(Launch.instanceId + ".show"), object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(forName: .init(Launch.instanceId + ".show"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showWindow() }
        }

        do {
            node = try WiFileNode(config: cfg)
            try node.start()
        } catch {
            let a = NSAlert()
            a.messageText = "WiFile could not start"
            a.informativeText = "\(error)"
            a.runModal()
            NSApp.terminate(nil)
            return
        }

        model = AppModel(node: node)
        buildMenu()
        buildWindow()
        buildStatusItem()
        installKeyMonitor()
        configureAutoStartOnFirstRun()
        Notifier.setup()

        if Launch.minimized { NSApp.setActivationPolicy(.accessory) } else { showWindow() }
        if let i = Launch.args.firstIndex(of: "--snapshot"), i + 1 < Launch.args.count {
            // Development aid: save a PNG of the window after it settles (used for README screenshots).
            let out = Launch.args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.snapshot(to: out) }
        }
    }

    private func snapshot(to path: String) {
        guard let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming]) else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func applicationWillTerminate(_ note: Notification) { node?.stop() }

    /// Closing the window keeps WiFile syncing in the menu bar; the Dock icon comes back on reopen.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: single instance

    private func acquireInstanceLock(_ dataDir: String) -> Bool {
        try? FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        lockFd = open((dataDir as NSString).appendingPathComponent("instance.lock"), O_CREAT | O_RDWR, 0o644)
        return lockFd >= 0 && flock(lockFd, LOCK_EX | LOCK_NB) == 0
    }

    // MARK: window

    private func buildWindow() {
        let host = NSHostingController(rootView: MainView().environmentObject(model))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.contentViewController = host
        window.title = "WiFile" + (Launch.profile.map { " (\($0))" } ?? "")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1060, height: 640))
        window.center()
        window.setFrameAutosaveName(Launch.instanceId + ".main")
    }

    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: menus

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu()
        app.addItem(withTitle: "About WiFile", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let login = NSMenuItem(title: "Start WiFile When I Log In", action: #selector(toggleAutoStart(_:)), keyEquivalent: "")
        login.target = self
        app.addItem(login)
        app.addItem(withTitle: "Change My Name…", action: #selector(renameMe), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide WiFile", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit WiFile", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.delegate = self
        appItem.submenu = app
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "New Folder", action: #selector(newFolder), keyEquivalent: "N").target = self
        file.addItem(withTitle: "Send Files…", action: #selector(sendFiles), keyEquivalent: "o").target = self
        file.addItem(withTitle: "Open Shared Folder in Finder", action: #selector(openShared), keyEquivalent: "").target = self
        file.addItem(withTitle: "Open Received Files", action: #selector(openReceived), keyEquivalent: "").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let winItem = NSMenuItem()
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = win
        main.addItem(winItem)
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.action == #selector(toggleAutoStart(_:)) {
            item.state = AutoStart.isOn ? .on : .off
        }
        if menu === statusItem?.menu { rebuildStatusMenu(menu) }
    }

    @objc func toggleAutoStart(_ sender: Any?) { AutoStart.set(!AutoStart.isOn) }
    @objc func renameMe() {
        showWindow()
        let a = NSAlert()
        a.messageText = "Your name, as other devices see it"
        let field = NSTextField(string: node.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: "Rename")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        if a.runModal() == .alertFirstButtonReturn { model.rename(field.stringValue) }
    }
    @objc func newFolder() { model.newFolder() }
    @objc func openShared() { NSWorkspace.shared.open(URL(fileURLWithPath: node.config.sharedDir)) }
    @objc func openReceived() {
        try? FileManager.default.createDirectory(atPath: node.config.receiveDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: node.config.receiveDir))
    }
    @objc func sendFiles() {
        showWindow()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Send"
        if panel.runModal() == .OK { model.sendFiles(panel.urls) }
    }

    // MARK: menu bar item (the "tray")

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "wifi.circle", accessibilityDescription: "WiFile") {
            img.isTemplate = true
            statusItem.button?.image = img
        }
        statusItem.button?.toolTip = "WiFile"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: "Open WiFile", action: #selector(showWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Open Shared Folder", action: #selector(openShared), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let peers = node.peers
        let head = NSMenuItem(title: peers.isEmpty ? "No other devices online" : "Online:", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for p in peers {
            let i = NSMenuItem(title: "  " + p.name, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        let st = NSMenuItem(title: node.sync.currentStatus.text, action: nil, keyEquivalent: "")
        st.isEnabled = false
        menu.addItem(st)
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Start When I Log In", action: #selector(toggleAutoStart(_:)), keyEquivalent: "")
        login.target = self
        login.state = AutoStart.isOn ? .on : .off
        menu.addItem(login)
        menu.addItem(withTitle: "Quit WiFile", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    // MARK: keyboard shortcuts for the file pane and pasting into the chat

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window, self.window.attachedSheet == nil else { return e }
            let cmd = e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            let editingText = self.window.firstResponder is NSTextView
            do {
                let m = self.model!
                if editingText {
                    // ⌘V in the chat box with files or an image on the clipboard sends them.
                    if cmd, e.charactersIgnoringModifiers == "v", m.chatInputFocused, m.sendPasteboard() { return nil }
                    return e
                }
                if cmd && e.charactersIgnoringModifiers == "v" { m.paste(); return nil }
                if cmd && e.charactersIgnoringModifiers == "c" && !m.selection.isEmpty { m.copySelection(); return nil }
                if cmd && e.keyCode == 51 && !m.selection.isEmpty { m.trash(Array(m.selection)); return nil } // ⌘⌫
                if cmd && e.keyCode == 126 { m.goUp(); return nil } // ⌘↑
                if (cmd && e.keyCode == 125) || (e.keyCode == 36 && e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty) {
                    if m.selection.count == 1, let item = m.items.first(where: { m.selection.contains($0.url) }) { m.openItem(item); return nil }
                }
                return e
            }
        }
    }

    // MARK: login item

    private func configureAutoStartOnFirstRun() {
        guard !node.settings.autoStartConfigured else { return }
        node.settings.autoStartConfigured = true
        node.settings.save()
        if Launch.profile == nil { AutoStart.set(true) }
    }
}

enum AutoStart {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { Log.error("login item", error) }
    }
}

enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil }
    static func setup() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    static func post(title: String, body: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

@main
enum Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
