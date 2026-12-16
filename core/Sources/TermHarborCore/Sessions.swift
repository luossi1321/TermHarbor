import Foundation

/// 进程身份：PID + 启动时间（微秒）。PID 会被系统复用，必须与启动时间一起比较。
public struct ProcessIdentity: Codable, Hashable, Sendable {
    public let pid: Int32
    public let startMicroseconds: Int64

    public init(pid: Int32, startMicroseconds: Int64) {
        self.pid = pid
        self.startMicroseconds = startMicroseconds
    }
}

/// Terminal 中的位置：窗口 ID + 标签 TTY。窗口索引会变化，不记录。
public struct TerminalLocation: Codable, Hashable, Sendable {
    public let windowID: Int
    public let tty: String

    public init(windowID: Int, tty: String) {
        self.windowID = windowID
        self.tty = tty
    }
}

/// 会话与 Terminal 的绑定。`instance` 是 Terminal 进程身份：
/// Terminal 重启后窗口 ID 可能从头编号，实例不同的绑定一律作废。
public struct TerminalBinding: Codable, Hashable, Sendable {
    public var instance: ProcessIdentity?
    public var location: TerminalLocation

    public init(instance: ProcessIdentity?, location: TerminalLocation) {
        self.instance = instance
        self.location = location
    }
}

/// 启动链的可核实证据。每一项都只在取得直接证据时设置，否则保持未知。
public struct LaunchEvidence: Codable, Equatable, Sendable {
    /// 沙箱证据的强度。目前没有公开接口可读取任意进程的有效 Seatbelt 规则。
    public enum Sandbox: String, Codable, Sendable {
        /// 无证据。
        case none
        /// 推断：guard 登记与 PID 一致，且同一 PID 已 exec 为 CLI 本体。
        /// 证据来自启动器登记与进程身份；此处没有读取沙箱规则。
        case inferredFromGuardChain
    }

    /// helper 已启动启动器并回报其身份。
    public var helperStarted = false
    /// 最近一次观察到的进程映像。
    public var observedExecutable: String?
    /// 同一 PID 曾 exec 为 CLI 本体（映像文件名为 claude / codex / grok）。
    public var cliObserved = false
    /// 仅 Claude：claude-guard 登记记录与 PID + 启动时间一致（出口检查已通过）；nil 表示尚无结论。
    public var guardRegistered: Bool?
    public var sandbox: Sandbox = .none
    public var exitCode: Int32?
    public var exitSignal: Int32?
    /// CLI 本体进程的参数中是否带有 TermHarbor 指定的会话 ID（`--session-id`）。
    /// false：启动器没有转发参数（例如以子进程调用、不传 "$@" 的脚本），CLI 用的是别的会话。nil：尚无结论。
    public var nativeIDInArguments: Bool?

    public init() {}
}

/// CLI 原生会话 ID 的证据等级。
public enum NativeSessionEvidence: String, Codable, Equatable, Sendable {
    /// 早期版本写入的已移除取值（如 Resume 时的 "resumed"）读回时视为已找到记录，避免整份会话记录无法读取。
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = NativeSessionEvidence(rawValue: raw) ?? .recordFound
    }

    case none
    /// TermHarbor 通过 `--session-id` 预先指定（argv 已传递，尚未见到记录文件）。
    case assigned
    /// 已在 CLI 的本地记录中找到该会话文件。
    case recordFound
    /// CLI 进程（或其子进程）正打开该会话的记录文件。
    case openByProcess
    /// 按时间与目录对应（Codex 会话在守护进程中运行时）：启动后新建、工作目录相同、唯一且未被其他页认领的记录。较弱的证据。
    case matchedByTimeAndDirectory
}

/// 重新打开 TermHarbor 时恢复的终端页（像 Terminal 一样）：上次运行结束时仍打开的那一页，CLI 已中断，
/// 在原工作目录运行普通 shell。
public struct RestoreOrigin: Codable, Equatable, Sendable {
    /// 上次运行中那一页的 TermHarbor 会话 ID。
    public let sessionID: UUID

    public init(sessionID: UUID) {
        self.sessionID = sessionID
    }
}

/// TermHarbor 管理的一个会话（一张终端页对应的一次执行）。
public struct ManagedSession: Codable, Equatable, Sendable, Identifiable {
    public enum Status: Codable, Equatable, Sendable {
        /// 已生成请求，正在交给执行器。
        case pending
        /// 执行器已接受请求，尚未确认进程。
        case dispatched
        /// 已确认进程存活（PID + 启动时间 + TTY 一致）。
        case running
        /// 执行器或 helper 报告失败，原因原样保留。
        case failed(String)
        /// 已确认进程结束。
        case exited
        /// 无法确认身份或状态，不允许按旧身份操作。
        case unknown(String)
    }

    /// 与 CLI 进程状态分开记录的 Terminal 窗口状态。窗口存在不代表 CLI 在运行。
    public enum TerminalState: String, Codable, Equatable, Sendable {
        case notOpened
        case open
        case closed
        /// 无法读取 Terminal（未授权、超时等）。
        case unknown
    }

    /// 工作目录的可信程度。
    public enum DirectorySource: String, Codable, Equatable, Sendable {
        /// 只有启动 cwd，未观察到实际 cwd。
        case launchOnly
        /// 实际 cwd 来自最近一次进程检查（或外部回报）。
        case observed
        /// 曾观察到，但进程已结束或无法再读取，可能已过时。
        case stale
        /// CLI 自己回报的工作目录（Codex 终端标题，见 CodexTitle）。Codex 进程的 cwd 不随对话目录变化，此时以回报为准。
        case reportedByCLI
    }

    /// TermHarbor 内部会话 ID。
    public let id: UUID
    public let requestID: UUID
    /// 建立时的配置快照。之后配置被编辑或删除，快照保持不变。
    public let profileSnapshot: LaunchProfile
    public internal(set) var nativeSessionID: NativeSessionID?
    /// 启动 cwd（新建时为家目录）。
    public let launchDirectory: String
    /// 运行中观察到的实际 cwd，未观察到时为 nil。
    public internal(set) var actualDirectory: String?
    public internal(set) var directorySource: DirectorySource = .launchOnly
    public internal(set) var directoryObservedAt: Date?
    public internal(set) var status: Status
    /// 用户命名；nil 时界面使用默认名称。名称只用于显示，不参与身份判断。
    public internal(set) var displayName: String?
    /// 启动票据 ID（Terminal 执行器使用）。
    public internal(set) var ticketID: String?
    public internal(set) var terminal: TerminalBinding?
    public internal(set) var terminalState: TerminalState = .notOpened
    public internal(set) var process: ProcessIdentity?
    public internal(set) var evidence = LaunchEvidence()
    public internal(set) var nativeSessionEvidence: NativeSessionEvidence = .none
    /// 恢复的终端页（普通 shell）的来历；普通会话为 nil。
    public internal(set) var restoredFrom: RestoreOrigin?
    public let createdAt: Date

    /// 当前应视为该会话工作目录的路径：实际 cwd 优先，其次启动 cwd。
    public var currentDirectory: String { actualDirectory ?? launchDirectory }
    public var profileID: UUID { profileSnapshot.id }
    public var cli: CLIKind { profileSnapshot.cli }

    public var isActive: Bool {
        switch status {
        case .pending, .dispatched, .running: true
        default: false
        }
    }

    init(id: UUID, requestID: UUID, profileSnapshot: LaunchProfile, nativeSessionID: NativeSessionID?,
         launchDirectory: String, status: Status, createdAt: Date = Date()) {
        self.id = id
        self.requestID = requestID
        self.profileSnapshot = profileSnapshot
        self.nativeSessionID = nativeSessionID
        self.launchDirectory = launchDirectory
        self.status = status
        self.createdAt = createdAt
    }
}

/// 会话登记表。默认只在内存中；指定文件时每次修改后原子写入（0600），
/// 管理器重启后读回，再由 `TerminalSessionManager.refresh()` 逐一核实身份。
public final class SessionRegistry: @unchecked Sendable {
    private static let schemaVersion = 1
    private let lock = NSLock()
    private let fileURL: URL?
    private var sessions: [UUID: ManagedSession] = [:]
    private var order: [UUID] = []

    public init() {
        fileURL = nil
    }

    /// 持久化登记表。文件不存在时为空；损坏或版本不符时报错，不覆盖。
    public init(persistingTo fileURL: URL) throws {
        self.fileURL = fileURL
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return
        }
        struct FileFormat: Decodable { var schemaVersion: Int; var sessions: [ManagedSession] }
        guard let file = try? JSONDecoder().decode(FileFormat.self, from: data),
              file.schemaVersion == Self.schemaVersion else {
            throw ProfileError.corruptStore("Cannot read the session registry file")
        }
        for session in file.sessions where sessions[session.id] == nil {
            sessions[session.id] = session
            order.append(session.id)
        }
    }

    public func session(id: UUID) -> ManagedSession? {
        lock.withLock { sessions[id] }
    }

    public func all() -> [ManagedSession] {
        lock.withLock { order.compactMap { sessions[$0] } }
    }

    /// 记录观察到的实际 cwd。必须是绝对路径。
    public func updateActualDirectory(sessionID: UUID, to path: String) throws {
        guard path.hasPrefix("/") else { throw LaunchError.workingDirectoryNotAbsolute(path) }
        try update(sessionID) {
            $0.actualDirectory = URL(fileURLWithPath: path).standardized.path
            $0.directorySource = .observed
            $0.directoryObservedAt = Date()
        }
    }

    /// 绑定 CLI 会话 ID（如 Codex 新建后由历史索引发现）。
    public func bindNativeSessionID(sessionID: UUID, to nativeID: NativeSessionID) throws {
        try update(sessionID) { $0.nativeSessionID = nativeID }
    }

    public func markExited(sessionID: UUID) throws {
        try update(sessionID) { $0.status = .exited }
    }

    // MARK: - 内部

    // 每次修改先把新内容写盘，成功后才替换内存中的数据：写盘失败时内存与文件保持一致，可原样重试。

    func insert(_ session: ManagedSession) throws {
        try lock.withLock {
            var next = sessions
            next[session.id] = session
            let nextOrder = order + [session.id]
            try persist(next, nextOrder)
            (sessions, order) = (next, nextOrder)
        }
    }

    func remove(_ id: UUID) throws {
        try lock.withLock {
            var next = sessions
            next[id] = nil
            let nextOrder = order.filter { $0 != id }
            try persist(next, nextOrder)
            (sessions, order) = (next, nextOrder)
        }
    }

    func update(_ id: UUID, _ change: (inout ManagedSession) -> Void) throws {
        try lock.withLock {
            guard let old = sessions[id] else { throw LaunchError.sessionNotFound(id) }
            var session = old
            change(&session)
            guard session != old else { return }
            // 只有 cwd 的观察时间变化（每轮核对都会发生）时只更新内存，不整份重写文件。
            var withoutTimestamp = session
            withoutTimestamp.directoryObservedAt = old.directoryObservedAt
            var next = sessions
            next[id] = session
            if withoutTimestamp != old { try persist(next, order) }
            sessions = next
        }
    }

    private func persist(_ sessions: [UUID: ManagedSession], _ order: [UUID]) throws {
        guard let fileURL else { return }
        struct FileFormat: Encodable { var schemaVersion: Int; var sessions: [ManagedSession] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(FileFormat(schemaVersion: Self.schemaVersion,
                                                 sessions: order.compactMap { sessions[$0] }))
        try PrivateFile.write(data, to: fileURL)
    }
}

/// 私有文件写入：目录 0700，文件原子替换后设为 0600。
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
