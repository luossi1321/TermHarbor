import Foundation

/// CLI 原生会话 ID 的定位与占用检查。只读：只看文件名与进程信息，不读取对话内容。
public protocol NativeSessionLocating: AnyObject {
    /// 该 CLI 的本地记录中是否存在这个会话。
    func recordExists(cli: CLIKind, id: NativeSessionID) -> Bool
    /// 从进程（及其子进程）打开的文件中发现会话 ID。只有唯一匹配时返回。
    func discoverSession(cli: CLIKind, pid: Int32) -> NativeSessionID?
    /// 按时间与目录对应会话记录（见 NativeSessionLocator）。
    func matchByTimeAndDirectory(cli: CLIKind, startedAt: Date, directory: String, excluding: Set<NativeSessionID>) -> NativeSessionID?
    /// 按 Codex 对话 ID 前缀找到唯一的记录，返回记录中最近一次的工作目录。
    func codexRecordDirectory(threadPrefix: String) -> String?
}

public extension NativeSessionLocating {
    func codexRecordDirectory(threadPrefix: String) -> String? { nil }
}

/// TermHarbor 启动 Codex 时把终端标题设为「当前工作目录 | 对话 ID」（Codex 的 `[tui].terminal_title` 设置）。
/// Codex 的对话在守护进程中运行，CLI 进程的 cwd 始终是启动目录，不能反映对话实际所在的目录；标题由 CLI 自己写出。
/// 标题中每一项过长时被截断并加「...」，因此完整路径另由对话 ID 前缀到 Codex 的记录中查出。
public struct CodexTitle: Equatable, Sendable {
    public static let launchArguments = ["-c", #"tui.terminal_title=["current-dir","thread-id"]"#]

    /// 标题中的目录（已展开 `~`）；`directoryTruncated` 时只是完整路径的前缀。
    public var directory: String
    public var directoryTruncated: Bool
    /// 对话 ID（可能只是前缀）。
    public var threadPrefix: String?

    public static func parse(_ title: String, home: String) -> CodexTitle? {
        let pattern = #"((?:~|/)[^|]*?)\s*(\.\.\.|…)?\s*(?:\|\s*([0-9a-f]{8}-[0-9a-f-]{0,27})\s*(?:\.\.\.|…)?)?\s*$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let dirRange = Range(m.range(at: 1), in: title) else { return nil }
        var dir = String(title[dirRange]).trimmingCharacters(in: .whitespaces)
        if dir == "~" { dir = home } else if dir.hasPrefix("~/") { dir = home + dir.dropFirst(1) }
        guard dir.hasPrefix("/") else { return nil }
        let thread = Range(m.range(at: 3), in: title).map { String(title[$0]) }
        return CodexTitle(directory: dir, directoryTruncated: m.range(at: 2).location != NSNotFound, threadPrefix: thread)
    }

    /// 由标题与记录中的目录得出工作目录；无法确定时返回 nil（保持原值，不猜）。
    public func resolve(recordDirectory: String?) -> String? {
        if !directoryTruncated { return directory }
        if let record = recordDirectory, record.hasPrefix(directory) { return record }
        return nil
    }
}

/// 各 CLI 的本地数据位置。默认值与官方 CLI 一致；用户自定义的数据根目录暂不支持。
public struct AgentDataRoots: Sendable {
    /// Claude Code：`~/.claude/projects/<项目键>/<会话 ID>.jsonl`
    public var claudeProjects: URL
    /// Codex：`~/.codex/sessions/YYYY/MM/DD/rollout-<时间>-<会话 ID>.jsonl`
    public var codexSessions: URL
    /// Grok：`~/.grok/sessions/<目录编码>/<会话 ID>/`
    public var grokSessions: URL
    /// Codex 的对话标题索引：与 sessions 同级的 `session_index.jsonl`。
    public var codexIndex: URL { codexSessions.deletingLastPathComponent().appendingPathComponent("session_index.jsonl") }

    public init(claudeProjects: URL, codexSessions: URL, grokSessions: URL? = nil) {
        self.claudeProjects = claudeProjects
        self.codexSessions = codexSessions
        self.grokSessions = grokSessions ?? codexSessions.deletingLastPathComponent().appendingPathComponent("grok-sessions-unset")
    }

    /// 默认位置；遵从官方的数据根环境变量 `CLAUDE_CONFIG_DIR`、`CODEX_HOME`、`GROK_HOME`。
    public static func `default`(home: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentDataRoots {
        let base = URL(fileURLWithPath: home, isDirectory: true)
        func root(_ key: String, _ fallback: String) -> URL {
            environment[key].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
                ?? base.appendingPathComponent(fallback, isDirectory: true)
        }
        return AgentDataRoots(claudeProjects: root("CLAUDE_CONFIG_DIR", ".claude").appendingPathComponent("projects", isDirectory: true),
                              codexSessions: root("CODEX_HOME", ".codex").appendingPathComponent("sessions", isDirectory: true),
                              grokSessions: root("GROK_HOME", ".grok").appendingPathComponent("sessions", isDirectory: true))
    }
}

public final class NativeSessionLocator: NativeSessionLocating, @unchecked Sendable {
    private let roots: AgentDataRoots
    private let inspector: ProcessInspecting

    public init(roots: AgentDataRoots, inspector: ProcessInspecting) {
        self.roots = roots
        self.inspector = inspector
    }

    public func recordExists(cli: CLIKind, id: NativeSessionID) -> Bool {
        !recordFiles(cli: cli, id: id).isEmpty
    }

    public func discoverSession(cli: CLIKind, pid: Int32) -> NativeSessionID? {
        guard cli == .codex else { return nil }
        let root = canonical(roots.codexSessions.path) + "/"
        var found = Set<NativeSessionID>()
        for member in inspector.processTree(root: pid) {
            for path in inspector.openFiles(pid: member) where canonical(path).hasPrefix(root) {
                if let id = Self.codexID(fromFileName: (path as NSString).lastPathComponent) { found.insert(id) }
            }
        }
        return found.count == 1 ? found.first : nil
    }

    public func codexRecordDirectory(threadPrefix: String) -> String? {
        let prefix = threadPrefix.lowercased()
        guard prefix.count >= 13, let e = FileManager.default.enumerator(at: roots.codexSessions, includingPropertiesForKeys: nil,
                                                                         options: [.skipsHiddenFiles]) else { return nil }
        var matches: [URL] = []
        while let url = e.nextObject() as? URL {
            if let id = Self.codexID(fromFileName: url.lastPathComponent), id.value.hasPrefix(prefix) { matches.append(url) }
        }
        guard matches.count == 1 else { return nil }
        return Self.latestCodexDirectory(in: matches[0])
    }

    /// 记录中最近一次的工作目录：从文件末尾向前找最后一个 turn_context，没有时用开头的 session_meta。
    static func latestCodexDirectory(in url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        func cwd(_ line: Substring, type: String) -> String? {
            guard line.contains("\"\(type)\""), let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  o["type"] as? String == type, let c = (o["payload"] as? [String: Any])?["cwd"] as? String, c.hasPrefix("/") else { return nil }
            return c
        }
        let window: UInt64 = 2 << 20
        try? handle.seek(toOffset: size > window ? size - window : 0)
        if let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self) as String? {
            for line in text.split(separator: "\n").reversed() { if let c = cwd(line, type: "turn_context") { return c } }
        }
        try? handle.seek(toOffset: 0)
        guard let head = try? handle.read(upToCount: 1 << 20), let text = String(data: head, encoding: .utf8) ?? Optional(String(decoding: head, as: UTF8.self)),
              let first = text.split(separator: "\n").first else { return nil }
        return cwd(first, type: "session_meta")
    }

    /// 按时间与目录对应会话记录（Codex 会话在守护进程中运行、进程树里看不到记录文件时使用）：
    /// 启动之后新建、记录的工作目录与启动目录相同、且未被其他页认领的记录。恰好一个时返回，否则不猜。
    public func matchByTimeAndDirectory(cli: CLIKind, startedAt: Date, directory: String, excluding: Set<NativeSessionID>) -> NativeSessionID? {
        guard cli == .codex else { return nil }
        let fm = FileManager.default
        let target = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardized.path
        var found = Set<NativeSessionID>()
        guard let e = fm.enumerator(at: roots.codexSessions, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles]) else { return nil }
        while let url = e.nextObject() as? URL {
            guard let id = Self.codexID(fromFileName: url.lastPathComponent), !excluding.contains(id),
                  let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate,
                  created >= startedAt.addingTimeInterval(-2) else { continue }
            // 只读第一行 session_meta。
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let head = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
            try? handle.close()
            guard let line = head.split(separator: UInt8(ascii: "\n")).first,
                  let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  o["type"] as? String == "session_meta", let payload = o["payload"] as? [String: Any],
                  payload["subagent"] == nil, payload["thread_spawn"] == nil,   // 子代理会话不是界面会话
                  (payload["source"] as? [String: Any])?["subagent"] == nil,
                  let cwd = payload["cwd"] as? String,
                  URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardized.path == target else { continue }
            found.insert(id)
        }
        return found.count == 1 ? found.first : nil
    }

    /// `rollout-2026-11-15T04-02-19-<UUID>.jsonl` → UUID
    static func codexID(fromFileName name: String) -> NativeSessionID? {
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.count > 36 + 6 + 8 else { return nil }
        return NativeSessionID(String(name.dropLast(6).suffix(36)))
    }

    private func recordFiles(cli: CLIKind, id: NativeSessionID) -> [String] {
        let fm = FileManager.default
        switch cli {
        case .claudeCode:
            let projects = (try? fm.contentsOfDirectory(atPath: roots.claudeProjects.path)) ?? []
            return projects.map { roots.claudeProjects.appendingPathComponent($0).appendingPathComponent(id.value + ".jsonl").path }
                .filter { fm.fileExists(atPath: $0) }
        case .codex:
            let suffix = "-" + id.value + ".jsonl"
            var result: [String] = []
            let enumerator = fm.enumerator(at: roots.codexSessions, includingPropertiesForKeys: nil,
                                           options: [.skipsHiddenFiles])
            while let url = enumerator?.nextObject() as? URL {
                if url.lastPathComponent.lowercased().hasSuffix(suffix) { result.append(url.path) }
            }
            return result
        case .grok:
            let buckets = (try? fm.contentsOfDirectory(atPath: roots.grokSessions.path)) ?? []
            return buckets.map { roots.grokSessions.appendingPathComponent($0).appendingPathComponent(id.value).appendingPathComponent("summary.json").path }
                .filter { fm.fileExists(atPath: $0) }
        }
    }

    private func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

/// 读取配置目录中的进程登记文件 `<pid>.json`。
/// PID 和启动时间必须同时匹配，避免把旧登记关联到新进程。
/// 只读，不修改 guard 的任何状态。
public struct GuardRegistry: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func isRegistered(_ identity: ProcessIdentity) -> Bool {
        let url = directory.appendingPathComponent("\(identity.pid).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["pid"] as? NSNumber)?.int32Value == identity.pid,
              (object["uid"] as? NSNumber)?.uint32Value == getuid(),
              let start = object["start"] as? String else { return false }
        return Self.microseconds(start) == identity.startMicroseconds
    }

    /// `"1795698525.072249"` → 微秒
    static func microseconds(_ value: String) -> Int64? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let seconds = Int64(parts[0]), parts[1].count <= 6,
              let fraction = Int64(parts[1].padding(toLength: 6, withPad: "0", startingAt: 0)) else { return nil }
        return seconds * 1_000_000 + fraction
    }
}
