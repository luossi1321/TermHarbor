import AppKit
import CoreText

/// 内嵌终端沿用 Terminal.app 当前默认描述档的外观（只读 com.apple.Terminal 偏好，不修改）。
struct TerminalLook {
    var fontName = "SF Mono"
    var fontSize: CGFloat = 12
    var background = NSColor(srgbRed: 0.13, green: 0.15, blue: 0.2, alpha: 0.95)
    var foreground = NSColor(white: 0.9, alpha: 1)
    var selection = NSColor(srgbRed: 0.2, green: 0.3, blue: 0.37, alpha: 1)
    var cursor = NSColor(white: 0.9, alpha: 1)
    var palette: [NSColor] = []

    static let current: TerminalLook = {
        registerTerminalFonts()
        var look = TerminalLook()
        guard let d = UserDefaults(suiteName: "com.apple.Terminal"),
              let name = d.string(forKey: "Default Window Settings"),
              let prof = d.dictionary(forKey: "Window Settings")?[name] as? [String: Any] else { return look }
        func color(_ k: String) -> NSColor? {
            (prof[k] as? Data).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: $0) }?.usingColorSpace(.sRGB)
        }
        if let f = (prof["Font"] as? Data).flatMap({ try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSFont.self, from: $0) }) {
            look.fontSize = f.pointSize
            // Terminal 默认字体以系统等宽字体（SF Mono）存档，名称为 .AppleSystemUIFont*；其他字体按原名。
            if !f.fontName.hasPrefix(".") { look.fontName = f.fontName }
        }
        look.background = color("BackgroundColor") ?? look.background
        look.foreground = color("TextColor") ?? look.foreground
        look.selection = color("SelectionColor") ?? look.selection
        look.cursor = color("CursorColor") ?? look.foreground
        let names = ["Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White"]
        look.palette = (names.map { "ANSI\($0)Color" } + names.map { "ANSIBright\($0)Color" }).compactMap(color)
        return look
    }()

    var font: NSFont {
        NSFont(name: fontName, size: fontSize) ?? NSFont(name: "SFMono-Regular", size: fontSize)
            ?? .monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    /// SF Mono 只随 Terminal.app 提供：仅在本进程内注册，不安装到系统。
    static func registerTerminalFonts() {
        let dir = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app/Contents/Resources/Fonts")
        let fonts = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for url in fonts where url.pathExtension == "otf" { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
    }
}
