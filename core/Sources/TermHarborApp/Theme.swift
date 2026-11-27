import AppKit
import TermHarborCore

/// 与 archive/ui-demo/style.css 一致的深色色板与字体。
enum Theme {
    static func hex(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255, alpha: 1)
    }

    static let side = hex(0x181e24)
    static let surface = hex(0x1b2127)
    static let field = hex(0x14191e)
    static let fg = hex(0xe1e8ea)
    static let muted = hex(0x9aa8b0)
    static let line = hex(0x313a42)
    static let sel = hex(0x24433f)
    static let hover = hex(0x232a31)
    static let mint = hex(0x8bdac0)
    static let mintInk = hex(0x173e35)
    static let claude = hex(0xedaa83)
    static let codex = hex(0x92b6ee)
    static let wait = hex(0xd9b76d)
    static let danger = hex(0xe58a7f)

    static let rowFont = NSFont.systemFont(ofSize: 15)
    static let bodyFont = NSFont.systemFont(ofSize: 13)
    static let smallFont = NSFont.systemFont(ofSize: 12)
    static let tinyFont = NSFont.systemFont(ofSize: 11)
    static let glyphFont = NSFont(name: "Menlo", size: 18) ?? .monospacedSystemFont(ofSize: 18, weight: .regular)

    /// 配置图标：与原型相同的 ✳ / ›_ / ∕。
    static func glyph(for cli: CLIKind) -> (String, NSColor) {
        switch cli {
        case .claudeCode: ("✳", claude)
        case .codex: ("›_", codex)
        case .grok: ("∕", fg)
        }
    }

    static let dark = NSAppearance(named: .darkAqua)
}

extension NSTextField {
    static func label(_ text: String, font: NSFont = Theme.bodyFont, color: NSColor = Theme.fg) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }
}

extension NSView {
    /// 1 像素分隔线。
    static func separator() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = Theme.line.cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return view
    }

    func pin(to other: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom),
        ])
    }
}
