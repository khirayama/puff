import AppKit
import ServiceManagement

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private let engine = SyncEngine()
    private var statusItem: NSStatusItem!
    private var flashUntil: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        engine.onStateChange = { [weak self] in self?.updateIcon() }
        engine.onReceive = { [weak self] in self?.flash() }
        updateIcon()

        NSApp.registerForRemoteNotifications()
        engine.start()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        engine.handleRemoteNotification(userInfo)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        log.error("push registration failed, falling back to polling: \(String(describing: error), privacy: .public)")
    }

    // MARK: - アイコン

    private func updateIcon() {
        let name: String
        if let flashUntil, flashUntil > Date() {
            name = "arrow.down.doc.fill"
        } else {
            switch engine.status {
            case .idle: name = "doc.on.clipboard"
            case .syncing: name = "arrow.triangle.2.circlepath"
            case .paused: name = "pause.circle"
            case .error: name = "exclamationmark.triangle"
            }
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Puff")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    private func flash() {
        flashUntil = Date().addingTimeInterval(1.2)
        updateIcon()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
            self?.flashUntil = nil
            self?.updateIcon()
        }
    }

    // MARK: - メニュー

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(.sectionHeader(title: "クリップボード"))
        let clip = ClipboardPreview.read(from: .general)
        let preview = NSMenuItem(title: clip.title, action: clip.canPaste ? #selector(paste) : nil, keyEquivalent: clip.canPaste ? "v" : "")
        preview.target = self
        preview.image = clip.thumbnail
        preview.toolTip = clip.toolTip
        preview.isEnabled = clip.canPaste
        menu.addItem(preview)
        if clip.canPaste, !Paster.isTrusted {
            menu.addItem(item("ペーストするにはアクセシビリティを許可…", #selector(requestPasteAccess), key: ""))
        }
        menu.addItem(.separator())

        menu.addItem(disabled(statusText))
        if let sent = engine.lastSent {
            menu.addItem(disabled("↑ \(sent.preview)  ·  \(relative(sent.date))"))
        }
        if let received = engine.lastReceived {
            menu.addItem(disabled("↓ \(received.preview)  ·  \(received.deviceName ?? "?")  ·  \(relative(received.date))"))
        }
        menu.addItem(.separator())

        let auto = item("自動同期", #selector(toggleAutoSync), key: "s")
        auto.state = engine.autoSync ? .on : .off
        menu.addItem(auto)
        menu.addItem(item("このMacのクリップボードを送信", #selector(sendNow), key: "u"))
        menu.addItem(item("最新を受信", #selector(pullNow), key: "d"))
        menu.addItem(.separator())

        let login = item("ログイン時に起動", #selector(toggleLaunchAtLogin), key: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Puff を終了", #selector(quit), key: "q"))
    }

    private var statusText: String {
        switch engine.status {
        case .idle: return "同期オン"
        case .syncing: return "同期中…"
        case .paused: return "自動同期オフ"
        case .error(let message): return "⚠︎ \(message)"
        }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    @objc private func toggleAutoSync() { engine.autoSync.toggle() }
    @objc private func sendNow() { engine.sendNow() }
    @objc private func pullNow() { Task { await engine.pull() } }

    @objc private func paste() {
        // メニューが閉じて、元のアプリにキー入力が戻ってから送る。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { Paster.paste() }
    }

    @objc private func requestPasteAccess() { Paster.requestAccess() }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log.error("launch at login failed: \(String(describing: error), privacy: .public)")
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
