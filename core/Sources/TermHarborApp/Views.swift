import AppKit

/// 原型中的整行按钮：无边框、悬停高亮、可键盘聚焦。
final class RowButton: NSButton {
    var hoverColor = Theme.hover
    var selectedColor: NSColor?
    var trailingHint: String? { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?

    convenience init(title: NSAttributedString, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        attributedTitle = title
        self.target = target
        self.action = action
        isBordered = false
        alignment = .left
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .default
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if let selectedColor { selectedColor.setFill(); bounds.fill() } else if hovering && isEnabled { hoverColor.setFill(); bounds.fill() }
        super.draw(dirtyRect)
        if let hint = trailingHint, hovering {
            let attrs: [NSAttributedString.Key: Any] = [.font: Theme.bodyFont, .foregroundColor: Theme.muted]
            let size = hint.size(withAttributes: attrs)
            hint.draw(at: NSPoint(x: bounds.maxX - size.width - 18, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        }
    }

    /// 图标固定置中于 30pt 处，名称从 52pt 开始，不同宽度的图标（✳ / ›_）也对齐。
    static func profileTitle(glyph: String, color: NSColor, name: String, font: NSFont = Theme.rowFont) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .center, location: 30), NSTextTab(textAlignment: .left, location: 52)]
        style.lineBreakMode = .byTruncatingTail
        let s = NSMutableAttributedString(string: "\t")
        s.append(NSAttributedString(string: glyph, attributes: [.font: Theme.glyphFont, .foregroundColor: color]))
        s.append(NSAttributedString(string: "\t" + name, attributes: [.font: font, .foregroundColor: Theme.fg]))
        s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
        return s
    }

    static func plainTitle(_ text: String, font: NSFont = Theme.rowFont, color: NSColor = Theme.fg, indent: CGFloat = 19) -> NSAttributedString {
        let pad = NSMutableParagraphStyle()
        pad.firstLineHeadIndent = indent
        pad.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: pad])
    }
}

/// 原型的主按钮（薄荷色）与普通文字按钮。
func formButton(_ title: String, primary: Bool, target: AnyObject, action: Selector) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.cornerRadius = 4
    button.translatesAutoresizingMaskIntoConstraints = false
    let color = primary ? Theme.mintInk : Theme.fg
    button.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: primary ? .semibold : .regular), .foregroundColor: color])
    if primary { button.layer?.backgroundColor = Theme.mint.cgColor }
    button.heightAnchor.constraint(equalToConstant: 30).isActive = true
    button.widthAnchor.constraint(greaterThanOrEqualToConstant: primary ? 72 : 44).isActive = true
    return button
}

/// 标题栏右侧的小图标按钮（⚙ / ×）。
func titlebarButton(_ symbol: String, tooltip: String, target: AnyObject, action: Selector) -> NSViewController {
    let button = NSButton(title: symbol, target: target, action: action)
    button.isBordered = false
    button.attributedTitle = NSAttributedString(string: symbol, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: Theme.muted])
    button.toolTip = tooltip
    button.setAccessibilityLabel(tooltip)
    button.frame = NSRect(x: 0, y: 0, width: 34, height: 28)
    let controller = NSTitlebarAccessoryViewController()
    controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 28))
    button.frame.origin = NSPoint(x: 0, y: 0)
    controller.view.addSubview(button)
    controller.layoutAttribute = .trailing
    return controller
}

/// 统一的窗口外观：深色、透明标题栏、标题居中。
func styleWindow(_ window: NSWindow, title: String) {
    window.appearance = Theme.dark
    window.title = title
    window.titlebarAppearsTransparent = true
    window.backgroundColor = Theme.side
    window.isReleasedWhenClosed = false
}

/// 输入框：原型中的深色单行框。
func formField(_ placeholder: String) -> NSTextField {
    let field = NSTextField(string: "")
    field.placeholderString = placeholder
    field.font = NSFont.systemFont(ofSize: 13)
    field.textColor = Theme.fg
    field.backgroundColor = Theme.field
    field.drawsBackground = true
    field.isBezeled = true
    field.bezelStyle = .squareBezel
    field.focusRingType = .default
    field.translatesAutoresizingMaskIntoConstraints = false
    field.heightAnchor.constraint(equalToConstant: 30).isActive = true
    return field
}
