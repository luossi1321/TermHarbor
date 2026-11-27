import Foundation

/// 本机 CLI 对话历史（Step 5）。只读：只打开各 CLI 的记录文件读取，不修改、移动或删除任何 Agent 数据。
///
/// 解析规则参考 Agent Sessions（MIT，jazzyalex/agent-sessions @ 191765a）对记录类型的处理思路，代码为独立实现：
/// - Claude Code：`~/.claude/projects/<项目键>/<会话 ID>.jsonl`（子目录中的子代理记录不列为对话）。
///   标题 `custom-title` > `ai-title` > 第一条用户文字；只取 user / assistant 的 text 块，
///   跳过 `api-request*`、`isMeta`、`isSidechain`、以 `<` 开头的命令 / 系统注入文字与 “Caveat:” 说明。
/// - Codex：`~/.codex/sessions/**/rollout-*.jsonl`。`session_meta` 给出 id、cwd、时间；
///   `response_item` 中 role 为 user / assistant 的 message 是可见文字（跳过环境上下文与 AGENTS.md 前言）；
///   标题取 `~/.codex/session_index.jsonl` 的 `thread_name`。带子代理标记的会话不列出。
/// - Grok：`~/.grok/sessions/<目录编码>/<会话 ID>/summary.json`（id、cwd、摘要、时间）与 `chat_history.jsonl`（跳过 system 与合成消息）。
public struct HistoryEntry: Codable, Equatable, Sendable, Identifiable {
    public struct Message: Codable, Equatable, Sendable {
        public enum Role: String, Codable, Sendable { case user, assistant }
        public let role: Role
        public let text: String
    }

    public var id: String { cli.rawValue + ":" + nativeID.value }
    public let cli: CLIKind
    public let nativeID: NativeSessionID
    public var title: String
    public var cwd: String?
    public var updatedAt: Date
    /// 最近几条可见消息（预览用，每条截短）。
    public var recent: [Message]
    /// 搜索用文本（标题 + 可见消息，小写，截短）。
    public var searchText: String
    /// 记录文件（Grok 为会话目录）。
    public let source: String
}

public final class HistoryIndex: @unchecked Sendable {
    public static let recentCount = 6
    static let maxMessageLength = 600
    static let maxSearchLength = 60_000

    private let roots: AgentDataRoots
    private let cacheURL: URL?
    private let lock = NSLock()
    private struct Cached: Codable { var size: Int64; var modified: Date; var entry: HistoryEntry? }
    private struct CacheFile: Codable { var version: Int; var files: [String: Cached] }
    static let cacheVersion = 5
    private var cache: [String: Cached] = [:]
    private var codexTitles: [String: String] = [:]

    public init(roots: AgentDataRoots, cacheURL: URL?) {
        self.roots = roots
        self.cacheURL = cacheURL
        // 解析规则改变时提高 cacheVersion，旧缓存整份作废（否则未改动的记录会一直沿用旧的解析结果）。
        if let cacheURL, let data = try? Data(contentsOf: cacheURL),
           let saved = try? JSONDecoder().decode(CacheFile.self, from: data), saved.version == Self.cacheVersion {
            cache = saved.files
        }
    }

    /// 上一次读取的结果（只读内存中的缓存，不扫描文件，立即返回）。面板打开时先显示它，再在后台刷新。
    public func cachedEntries() -> [HistoryEntry] {
        lock.withLock { cache.values.compactMap(\.entry).sorted { $0.updatedAt > $1.updatedAt } }
    }

    /// 扫描全部数据根并返回对话（按更新时间倒序）。未变化的文件使用缓存，不重新读取。
    /// `newOnly`：只解析新出现的文件，以及之前还不是对话（没有提问）的文件；已列出的对话即使有变化也沿用缓存，
    /// 留待下一次完整刷新。进行中的对话记录可达数十 MB，重新解析要零点几秒，面板打开期间的定时检查只用这种方式。
    public func refresh(newOnly: Bool = false) -> [HistoryEntry] {
        lock.withLock {
            codexTitles = Self.readCodexTitles(roots.codexIndex)
            var next: [String: Cached] = [:]
            for (path, kind) in sources() {
                guard let stat = Self.stat(path, kind: kind) else { continue }
                if let old = cache[path], (old.size == stat.size && old.modified == stat.modified) || (newOnly && old.entry != nil) {
                    next[path] = old
                } else {
                    next[path] = Cached(size: stat.size, modified: stat.modified, entry: parse(path, kind: kind, modified: stat.modified))
                }
            }
            // Codex 标题来自索引文件，可能在记录文件不变时更新。
            for (path, value) in next where value.entry?.cli == .codex {
                if var entry = value.entry, let title = codexTitles[entry.nativeID.value], !title.isEmpty, title != entry.title {
                    entry.title = title
                    next[path]?.entry = entry
                }
            }
            cache = next
            if let cacheURL, let data = try? JSONEncoder().encode(CacheFile(version: Self.cacheVersion, files: next)) { try? PrivateFile.write(data, to: cacheURL) }
            return next.values.compactMap(\.entry).sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// 搜索：空查询返回全部；否则每个空格分隔的词都须出现在标题或可见消息中（不区分大小写）。
    public static func search(_ entries: [HistoryEntry], query: String) -> [HistoryEntry] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return entries }
        return entries.filter { e in terms.allSatisfy { e.searchText.contains($0) } }
    }

    /// 与某目录相关的对话：工作目录等于该目录或在其下（比较真实路径）。
    public static func related(_ entries: [HistoryEntry], to directory: String) -> [HistoryEntry] {
        let root = Self.real(directory)
        return entries.filter { e in
            guard let cwd = e.cwd else { return false }
            let c = Self.real(cwd)
            return c == root || c.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    // MARK: 来源

    enum Kind { case claude, codex, grok }

    private func sources() -> [(String, Kind)] {
        let fm = FileManager.default
        var result: [(String, Kind)] = []
        for project in (try? fm.contentsOfDirectory(atPath: roots.claudeProjects.path)) ?? [] {
            let dir = roots.claudeProjects.appendingPathComponent(project)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".jsonl") {
                result.append((dir.appendingPathComponent(name).path, .claude))
            }
        }
        if let e = fm.enumerator(at: roots.codexSessions, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            while let url = e.nextObject() as? URL {
                let name = url.lastPathComponent
                if name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") { result.append((url.path, .codex)) }
            }
        }
        for bucket in (try? fm.contentsOfDirectory(atPath: roots.grokSessions.path)) ?? [] {
            let dir = roots.grokSessions.appendingPathComponent(bucket)
            for session in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let path = dir.appendingPathComponent(session).path
                if fm.fileExists(atPath: path + "/summary.json") { result.append((path, .grok)) }
            }
        }
        return result
    }

    private static func stat(_ path: String, kind: Kind) -> (size: Int64, modified: Date)? {
        let fm = FileManager.default
        let files = kind == .grok ? [path + "/summary.json", path + "/chat_history.jsonl"] : [path]
        var size: Int64 = 0
        var modified = Date.distantPast
        for f in files {
            guard let a = try? fm.attributesOfItem(atPath: f) else { if f == files[0] { return nil }; continue }
            size += (a[.size] as? NSNumber)?.int64Value ?? 0
            modified = max(modified, a[.modificationDate] as? Date ?? .distantPast)
        }
        return (size, modified)
    }

    private func parse(_ path: String, kind: Kind, modified: Date) -> HistoryEntry? {
        switch kind {
        case .claude: return Self.parseClaude(path, modified: modified)
        case .codex: return Self.parseCodex(path, modified: modified, titles: codexTitles)
        case .grok: return Self.parseGrok(path, modified: modified)
        }
    }

    // MARK: 解析

    static func parseClaude(_ path: String, modified: Date) -> HistoryEntry? {
        var sessionID = NativeSessionID(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        var customTitle: String?, aiTitle: String?, cwd: String?, last: Date?
        var messages: [HistoryEntry.Message] = []
        for line in lines(path) {
            if line.hasPrefix("{\"type\":\"api-request") { continue }
            guard let o = json(line) else { continue }
            let type = o["type"] as? String
            if type == "custom-title", let t = o["customTitle"] as? String { customTitle = t; continue }
            if type == "ai-title", let t = o["aiTitle"] as? String { aiTitle = t; continue }
            guard type == "user" || type == "assistant" else { continue }
            if let id = (o["sessionId"] as? String).flatMap(NativeSessionID.init), sessionID == nil { sessionID = id }
            if cwd == nil, let c = o["cwd"] as? String, c.hasPrefix("/") { cwd = c }
            if let t = (o["timestamp"] as? String).flatMap(date) { last = max(last ?? t, t) }
            if o["isMeta"] as? Bool == true || o["isSidechain"] as? Bool == true { continue }
            guard let m = o["message"] as? [String: Any] else { continue }
            let text = visible(m["content"])
            if let text, let message = message(type == "user" ? .user : .assistant, text) { messages.append(message) }
        }
        guard let sessionID, !messages.isEmpty || customTitle != nil || aiTitle != nil else { return nil }
        let title = customTitle ?? aiTitle ?? firstUser(messages) ?? ""
        return entry(.claudeCode, sessionID, title, cwd, last ?? modified, messages, path)
    }

    static func parseCodex(_ path: String, modified: Date, titles: [String: String]) -> HistoryEntry? {
        var sessionID = NativeSessionLocator.codexID(fromFileName: (path as NSString).lastPathComponent)
        var cwd: String?, last: Date?
        // 用户的提问在 `event_msg` 的 `user_message` 中（有些会话的 response_item 里只有 AGENTS.md 前言）；
        // 旧版记录没有 user_message 时，退回使用 response_item 中的用户消息。两种来源不混用，避免重复。
        var fromEvents: [(Int, HistoryEntry.Message)] = [], fromItems: [(Int, HistoryEntry.Message)] = [], replies: [(Int, HistoryEntry.Message)] = []
        for (index, line) in lines(path).enumerated() {
            guard let o = json(line) else { continue }
            if let t = (o["timestamp"] as? String).flatMap(date) { last = max(last ?? t, t) }
            let payload = o["payload"] as? [String: Any] ?? [:]
            switch o["type"] as? String {
            case "session_meta":
                // 子代理（由另一个会话派生，标记在顶层或 source.subagent 中）不是用户的对话，不列出。
                if payload["subagent"] != nil || payload["thread_spawn"] != nil
                    || (payload["source"] as? [String: Any])?["subagent"] != nil { return nil }
                if let id = (payload["id"] as? String).flatMap(NativeSessionID.init) { sessionID = id }
                if let c = payload["cwd"] as? String, c.hasPrefix("/") { cwd = c }
            case "event_msg" where payload["type"] as? String == "user_message":
                if let text = visible(payload["message"]), let m = message(.user, text) { fromEvents.append((index, m)) }
            case "response_item" where payload["type"] as? String == "message":
                guard let role = payload["role"] as? String, role == "user" || role == "assistant" else { continue }
                guard let text = visible(payload["content"]) else { continue }
                if role == "user", text.hasPrefix("# AGENTS.md") || text.contains("<environment_context>") || text.contains("<INSTRUCTIONS>") { continue }
                guard let m = message(role == "user" ? .user : .assistant, text) else { continue }
                if role == "user" { fromItems.append((index, m)) } else { replies.append((index, m)) }
            default: continue
            }
        }
        let messages = ((fromEvents.isEmpty ? fromItems : fromEvents) + replies).sorted { $0.0 < $1.0 }.map(\.1)
        guard let sessionID else { return nil }
        let title = titles[sessionID.value].flatMap { $0.isEmpty ? nil : $0 } ?? firstUser(messages) ?? ""
        return entry(.codex, sessionID, title, cwd, last ?? modified, messages, path)
    }

    static func parseGrok(_ dir: String, modified: Date) -> HistoryEntry? {
        guard let data = FileManager.default.contents(atPath: dir + "/summary.json"),
              let s = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let info = s["info"] as? [String: Any] ?? [:]
        guard let id = ((info["id"] as? String) ?? (dir as NSString).lastPathComponent).flatMap(NativeSessionID.init) else { return nil }
        let cwd = (info["cwd"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
        let updated = ((s["updated_at"] as? String) ?? (s["last_active_at"] as? String)).flatMap(date) ?? modified
        var messages: [HistoryEntry.Message] = []
        for line in lines(dir + "/chat_history.jsonl") {
            guard let o = json(line), o["synthetic_reason"] == nil else { continue }
            guard let type = o["type"] as? String, type == "user" || type == "assistant",
                  let text = type == "user" ? grokPrompt(o["content"]) : visible(o["content"]) else { continue }
            if let message = message(type == "user" ? .user : .assistant, text) { messages.append(message) }
        }
        let summary = (s["session_summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = summary.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) } ?? firstUser(messages) ?? ""
        return entry(.grok, id, title, cwd, updated, messages, dir)
    }

    // MARK: 工具

    /// 记录中没有任何用户提问的会话（打开后没有输入就离开，或只有系统上下文）不是对话，不列出：
    /// 它们没有标题，CLI 自己的 resume 列表也不显示，复制路径后无法恢复（用户反馈）。
    private static func entry(_ cli: CLIKind, _ id: NativeSessionID, _ title: String, _ cwd: String?, _ updated: Date,
                              _ messages: [HistoryEntry.Message], _ source: String) -> HistoryEntry? {
        guard messages.contains(where: { $0.role == .user }) else { return nil }
        let clean = title.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        var search = clean.lowercased()
        for m in messages where search.count < maxSearchLength { search += "\n" + m.text.lowercased() }
        return HistoryEntry(cli: cli, nativeID: id, title: String(clean.prefix(160)), cwd: cwd, updatedAt: updated,
                            recent: Array(messages.suffix(recentCount)), searchText: String(search.prefix(maxSearchLength)), source: source)
    }

    /// 可见文字：字符串，或数组中 text / input_text / output_text 块。命令、系统注入（以 `<` 开头）与说明文字不算。
    static func visible(_ content: Any?) -> String? {
        var parts: [String] = []
        if let s = content as? String { parts = [s] }
        if let blocks = content as? [[String: Any]] {
            for b in blocks {
                guard let t = b["type"] as? String, ["text", "input_text", "output_text"].contains(t), let s = b["text"] as? String else { continue }
                parts.append(s)
            }
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("Caveat:") else { return nil }
        return text
    }

    /// Grok 把用户的提问包在 `<user_query>…</user_query>` 中，同一条消息里另有 `<user_info>` 等环境块：只取提问本身。
    static func grokPrompt(_ content: Any?) -> String? {
        var raw: [String] = []
        if let s = content as? String { raw = [s] }
        if let blocks = content as? [[String: Any]] { raw = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil } }
        let joined = raw.joined(separator: "\n")
        if let open = joined.range(of: "<user_query>") {
            let rest = joined[open.upperBound...]
            let inner = rest.range(of: "</user_query>").map { rest[..<$0.lowerBound] } ?? rest
            let text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return visible(content)
    }

    private static func message(_ role: HistoryEntry.Message.Role, _ text: String) -> HistoryEntry.Message? {
        HistoryEntry.Message(role: role, text: String(text.prefix(maxMessageLength)))
    }

    private static func firstUser(_ messages: [HistoryEntry.Message]) -> String? {
        messages.first { $0.role == .user }.map { String($0.text.split(separator: "\n").first ?? "").prefix(80) }.map(String.init)
    }

    /// 逐行读取（容忍损坏行与未写完的末行）。
    static func lines(_ path: String) -> [Substring] {
        guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
    }

    private static func json(_ line: Substring) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()   // 解析日期是线程安全的

    static func date(_ s: String) -> Date? { isoFractional.date(from: s) ?? iso.date(from: s) }

    static func readCodexTitles(_ url: URL) -> [String: String] {
        var titles: [String: String] = [:]
        for line in lines(url.path) {
            guard let o = json(line), let id = (o["id"] as? String).flatMap(NativeSessionID.init), let name = o["thread_name"] as? String else { continue }
            titles[id.value] = name
        }
        return titles
    }

    public static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path }
}
