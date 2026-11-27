import Foundation

/// TermHarbor 私有数据目录布局。
public struct TerminalPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// 默认：~/Library/Application Support/TermHarbor
    public static func `default`() -> TerminalPaths {
        TerminalPaths(root: ProfileStore.defaultFileURL().deletingLastPathComponent())
    }

    public var profiles: URL { root.appendingPathComponent("profiles.json") }
    public var sessions: URL { root.appendingPathComponent("sessions.json") }
    public var tickets: URL { root.appendingPathComponent("tickets", isDirectory: true) }
    public var reports: URL { root.appendingPathComponent("reports", isDirectory: true) }
}

/// 一次性启动票据。管理器写入完整的 `LaunchRequest`，Terminal 只收到 helper 路径与票据 ID；
/// helper 通过原子 rename 领取票据，保证每张票据最多执行一次。
public enum LaunchTicket {
    /// helper 必须在此时间内领取票据，否则拒绝执行。
    public static let maxAge: TimeInterval = 120

    struct File: Codable {
        var schemaVersion = 1
        var ticketID: String
        var createdAt: Date
        var request: LaunchRequest
    }

    public static func newID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// 票据 ID 只允许 32 位小写十六进制，可安全出现在 shell 命令中。
    public static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func pendingURL(_ id: String, _ paths: TerminalPaths) -> URL {
        paths.tickets.appendingPathComponent(id + ".json")
    }

    static func claimedURL(_ id: String, _ paths: TerminalPaths) -> URL {
        paths.tickets.appendingPathComponent(id + ".claimed")
    }

    public static func write(_ request: LaunchRequest, id: String, paths: TerminalPaths, now: Date = Date()) throws {
        precondition(isValidID(id))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(File(ticketID: id, createdAt: now, request: request))
        try PrivateFile.write(data, to: pendingURL(id, paths))
    }

    /// 撤销尚未领取的票据。返回 true 表示撤销成功（helper 之后无法再领取）。
    @discardableResult
    public static func revoke(_ id: String, paths: TerminalPaths) -> Bool {
        unlink(pendingURL(id, paths).path) == 0
    }

    public static func isPending(_ id: String, paths: TerminalPaths) -> Bool {
        FileManager.default.fileExists(atPath: pendingURL(id, paths).path)
    }

    public static func createdAt(_ id: String, paths: TerminalPaths) -> Date? {
        guard let data = try? Data(contentsOf: pendingURL(id, paths)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(File.self, from: data))?.createdAt
    }

    /// 领取票据：原子 rename → 校验属主、权限与时效 → 读取 → 删除。
    public static func claim(_ id: String, paths: TerminalPaths, now: Date = Date()) throws -> LaunchRequest {
        guard isValidID(id) else { throw HelperError.invalidTicket("Invalid ticket ID format") }
        let pending = pendingURL(id, paths), claimed = claimedURL(id, paths)
        guard rename(pending.path, claimed.path) == 0 else {
            throw HelperError.invalidTicket("The launch ticket does not exist, was already used, or was revoked")
        }
        defer { unlink(claimed.path) }
        var st = stat()
        guard lstat(claimed.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(), (st.st_mode & 0o077) == 0 else {
            throw HelperError.invalidTicket("The launch ticket has the wrong owner or permissions")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: claimed),
              let file = try? decoder.decode(File.self, from: data), file.ticketID == id else {
            throw HelperError.invalidTicket("The launch ticket content is invalid")
        }
        guard now.timeIntervalSince(file.createdAt) <= maxAge, file.createdAt <= now.addingTimeInterval(5) else {
            throw HelperError.invalidTicket("The launch ticket has expired")
        }
        let request = file.request
        let deferredOK = request.executablePath.isEmpty && request.commandName.map(LaunchHelper.isPlainCommand) == true
        guard request.executablePath.hasPrefix("/") || deferredOK, request.workingDirectory.hasPrefix("/") else {
            throw HelperError.invalidTicket("Invalid launch request path")
        }
        return request
    }
}

/// helper 写给管理器的启动回报。
///
/// helper 是监管进程：领取票据后以 posix_spawn 启动用户指定的启动器（子进程），
/// 回报子进程身份（`executing`），等待其结束后回报退出码（`exited`）。
/// 启动器若再 exec（如 claude-guard → sandbox-exec → claude），PID 与启动时间不变。
public struct LaunchReport: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// 子进程已启动。
        case executing
        /// 子进程已结束，附退出码或信号。
        case exited
        /// 未能启动子进程（目录无效、spawn 失败等）。
        case failed
    }

    public var schemaVersion = 1
    public let ticketID: String
    public let managerSessionID: UUID
    public let phase: Phase
    /// 启动器（子进程）身份。
    public let process: ProcessIdentity?
    public let tty: String?
    public let error: String?
    public var helperPID: Int32?
    public var exitCode: Int32?
    public var exitSignal: Int32?
    /// 实际执行的文件（启动器留空时为 helper 在 Terminal 环境中解析的结果）。
    public var resolvedExecutable: String?

    public init(ticketID: String, managerSessionID: UUID, phase: Phase, process: ProcessIdentity?, tty: String?,
                error: String?, helperPID: Int32? = nil, exitCode: Int32? = nil, exitSignal: Int32? = nil) {
        self.ticketID = ticketID
        self.managerSessionID = managerSessionID
        self.phase = phase
        self.process = process
        self.tty = tty
        self.error = error
        self.helperPID = helperPID
        self.exitCode = exitCode
        self.exitSignal = exitSignal
    }

    static func url(_ id: String, _ paths: TerminalPaths) -> URL {
        paths.reports.appendingPathComponent(id + ".json")
    }

    public func write(paths: TerminalPaths) throws {
        try PrivateFile.write(try JSONEncoder().encode(self), to: Self.url(ticketID, paths))
    }

    public static func read(_ id: String, paths: TerminalPaths) -> LaunchReport? {
        guard LaunchTicket.isValidID(id), let data = try? Data(contentsOf: url(id, paths)) else { return nil }
        return try? JSONDecoder().decode(LaunchReport.self, from: data)
    }
}

public enum HelperError: Error, Equatable, LocalizedError {
    case invalidTicket(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTicket(let reason), .launchFailed(let reason): reason
        }
    }
}

/// helper 的可测试部分：领取票据、核对目录、写回报。chdir、spawn 与等待由 helper 可执行文件完成。
public enum LaunchHelper {
    /// 领取票据并核对工作目录；目录无效时写失败回报。
    public static func claim(ticketID: String, paths: TerminalPaths, tty: String?) throws -> LaunchRequest {
        let request = try LaunchTicket.claim(ticketID, paths: paths)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.workingDirectory, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            let reason = "Working directory does not exist: \(request.workingDirectory)"
            try? fail(ticketID: ticketID, request: request, paths: paths, tty: tty, reason: reason)
            throw HelperError.launchFailed(reason)
        }
        return request
    }

    /// 领取并立即回报 `executing`（替身环境中模拟“已启动”）。
    public static func prepare(ticketID: String, paths: TerminalPaths, tty: String?,
                               identity: ProcessIdentity?) throws -> LaunchRequest {
        let request = try claim(ticketID: ticketID, paths: paths, tty: tty)
        try LaunchReport(ticketID: ticketID, managerSessionID: request.managerSessionID, phase: .executing,
                         process: identity, tty: tty, error: nil).write(paths: paths)
        return request
    }

    /// 仅含普通字符的命令名（无路径分隔符、无空白与控制字符）。
    public static func isPlainCommand(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix("-")
            && !name.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }

    /// 在给定 PATH（helper 继承自终端页的登录 shell）中查找命令；只接受绝对目录，找不到返回 nil，不做任何替代。
    public static func resolveInTerminalPath(_ name: String, path: String?) -> String? {
        guard isPlainCommand(name) else { return nil }
        return EntryResolver.find(name, in: (path ?? "").split(separator: ":").map(String.init))
    }

    public static func fail(ticketID: String, request: LaunchRequest, paths: TerminalPaths,
                            tty: String?, reason: String) throws {
        try LaunchReport(ticketID: ticketID, managerSessionID: request.managerSessionID, phase: .failed,
                         process: nil, tty: tty, error: reason).write(paths: paths)
    }
}

/// 生成交给 `do script` 的命令文本：只含固定 helper 路径、数据根目录与票据 ID。
/// 路径用 POSIX 单引号转义；任何来自配置、历史或标题的数据都不进入命令文本。
public enum DoScriptCommand {
    public static func make(helperPath: String, root: String, ticketID: String) throws -> String {
        for value in [helperPath, root] {
            guard value.hasPrefix("/"),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw HelperError.launchFailed("Invalid helper or data directory path")
            }
        }
        guard LaunchTicket.isValidID(ticketID) else { throw HelperError.invalidTicket("Invalid ticket ID format") }
        return "\(shellQuote(helperPath)) --root \(shellQuote(root)) \(ticketID)"
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
