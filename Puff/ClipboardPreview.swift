import AppKit

/// メニューに出す、いまのクリップボードの中身の見た目。
enum ClipboardPreview {
    case empty
    case concealed
    case text(String)
    case image(NSImage, pixelsWide: Int, pixelsHigh: Int)
    case files([String])
    case other(String)

    private static let maxLines = 8
    private static let maxLineLength = 40
    private static let maxThumbnail = NSSize(width: 280, height: 180)

    static func read(from pasteboard: NSPasteboard) -> ClipboardPreview {
        let types = pasteboard.types ?? []
        if types.isEmpty { return .empty }
        if types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) { return .concealed }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return .files(urls.map(\.lastPathComponent))
        }
        if let text = pasteboard.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type), let rep = NSBitmapImageRep(data: data) {
                let image = NSImage(size: rep.size)
                image.addRepresentation(rep)
                return .image(image, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh)
            }
        }
        return .other(types.first?.rawValue ?? "?")
    }

    /// メニュー項目のタイトル（複数行になることがある）。
    var title: String {
        switch self {
        case .empty:
            return "クリップボードは空です"
        case .concealed:
            return "機密データ（非表示）"
        case .text(let text):
            let lines = text
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines)
            var shown = lines.prefix(Self.maxLines).map { line in
                line.count > Self.maxLineLength ? String(line.prefix(Self.maxLineLength)) + "…" : line
            }
            if lines.count > Self.maxLines {
                shown.append("…他 \(lines.count - Self.maxLines) 行")
            }
            return shown.joined(separator: "\n")
        case .image(_, let w, let h):
            return "画像 \(w)×\(h)"
        case .files(let names):
            let head = names.prefix(Self.maxLines).joined(separator: "\n")
            return names.count > Self.maxLines ? head + "\n…他 \(names.count - Self.maxLines) 件" : head
        case .other(let type):
            return "データ (\(type))"
        }
    }

    var thumbnail: NSImage? {
        guard case .image(let image, _, _) = self else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, Self.maxThumbnail.width / size.width, Self.maxThumbnail.height / size.height)
        let target = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        return NSImage(size: target, flipped: false) { rect in
            image.draw(in: rect)
            return true
        }
    }

    /// ホバー時に出す全文（長すぎる分は切る）。
    var toolTip: String? {
        guard case .text(let text) = self else { return nil }
        return text.count > 2000 ? String(text.prefix(2000)) + "…" : text
    }

    var canPaste: Bool {
        if case .empty = self { return false }
        return true
    }
}
