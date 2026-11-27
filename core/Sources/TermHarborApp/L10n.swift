import Foundation

/// 界面文字的本地化，程序内部使用英文，界面文字集中在本地化表中。
///
/// - 代码中只写英文键，例如 `L("New Terminal Page")`；显示文字来自 `zh-Hant.lproj/Localizable.strings`
///   （打包后位于 `TermHarbor.app/Contents/Resources`，开发与测试时读取 `packaging/` 下的同一文件）。
/// - 核心库只产生英文消息；界面显示前用 `L10n.translate` 按表中的格式（含 `%@`）反向匹配并换成中文，
///   捕获到的参数也会递归翻译（例如 claude-guard 退出原因）。表中没有的消息原样显示英文。
enum L10n {
    static let table: [String: String] = load()

    private static func load() -> [String: String] {
        let source = URL(fileURLWithPath: #filePath)   // core/Sources/TermHarborApp/L10n.swift
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/zh-Hant.lproj/Localizable.strings")
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("zh-Hant.lproj/Localizable.strings"), source]
        for url in candidates.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] {
                return dict
            }
        }
        return [:]
    }

    /// 带 `%@` 的格式键，转成正则后用于反向翻译。
    private static let patterns: [(NSRegularExpression, String)] = table.compactMap { key, value in
        guard key.contains("%@") else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: key).replacingOccurrences(of: "%@", with: "(.+?)")
        guard let regex = try? NSRegularExpression(pattern: "^" + escaped + "$", options: [.dotMatchesLineSeparators]) else { return nil }
        return (regex, value)
    }
    // 较长（更具体）的格式优先匹配。
    .sorted { $0.0.pattern.count > $1.0.pattern.count }

    /// 把核心库产生的英文消息翻成界面文字。
    static func translate(_ message: String) -> String {
        if let exact = table[message] { return exact }
        let range = NSRange(message.startIndex..., in: message)
        for (regex, value) in patterns {
            guard let match = regex.firstMatch(in: message, range: range) else { continue }
            var result = value
            for i in 1..<match.numberOfRanges {
                guard let r = Range(match.range(at: i), in: message) else { continue }
                let argument = translate(String(message[r]))
                if let slot = result.range(of: "%@") { result.replaceSubrange(slot, with: argument) }
            }
            return result
        }
        return message
    }
}

/// 界面文字：英文键 → 本地化文字；缺少时显示英文键本身。
func L(_ key: String) -> String { L10n.table[key] ?? key }

/// 带参数的界面文字（格式中只用 `%@`，参数一律为字符串）。
func L(_ key: String, _ arguments: String...) -> String {
    var result = L10n.table[key] ?? key
    for argument in arguments {
        if let slot = result.range(of: "%@") { result.replaceSubrange(slot, with: argument) }
    }
    return result
}
