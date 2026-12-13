import AppKit
import CoreGraphics

/// 最前面のアプリに ⌘V を送ってペーストさせる。
/// キーイベントの送信には「アクセシビリティ」の許可が要る。
enum Paster {
    static var isTrusted: Bool { CGPreflightPostEventAccess() }

    static func paste() {
        guard isTrusted else {
            log.info("paste: accessibility not granted, asking")
            requestAccess()
            return
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyV: CGKeyCode = 9  // kVK_ANSI_V
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: keyDown)
            event?.flags = .maskCommand
            event?.post(tap: .cgAnnotatedSessionEventTap)
        }
    }

    /// 許可ダイアログを出し（初回のみ出る）、システム設定のアクセシビリティ画面を開く。
    static func requestAccess() {
        if CGRequestPostEventAccess() { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
