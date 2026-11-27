import Foundation

/// CLI 自身的会话 ID（Claude / Codex 均为 UUID）。
/// 只接受规范 UUID，避免把 `--xxx` 之类的值当作会话 ID 混入 argv。
public struct NativeSessionID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let value: String

    public init?(_ raw: String) {
        guard let uuid = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else { return nil }
        value = uuid.uuidString.lowercased()
    }

    public init(_ uuid: UUID) {
        value = uuid.uuidString.lowercased()
    }

    public var description: String { value }
}

/// 一次启动的完整描述。
///
/// 各身份字段的含义互不混用：
/// - `profileID`：启动配置 ID；`cli`：CLI 类型；`entry`：配置中的启动入口原文；
/// - `executablePath`：本次解析出的可执行文件绝对路径（argv[0]）；
/// - `managerSessionID`：TermHarbor 内部的会话（终端页）ID；
/// - `nativeSessionID`：CLI 自身的会话 ID，新建 Codex 时尚未知；
/// - `workingDirectory`：启动 cwd。会话之后的实际 cwd 记录在 `ManagedSession`。
public struct LaunchRequest: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let managerSessionID: UUID
    public let profileID: UUID
    public let cli: CLIKind
    public let entry: String
    /// 启动器为路径时解析后的绝对路径；为命令名时为空字符串，由 helper 在终端页的登录环境中按 `commandName` 查找。
    public let executablePath: String
    /// 不含 argv[0] 的参数数组，按元素原样传递，不经过 shell。
    public let arguments: [String]
    public let nativeSessionID: NativeSessionID?
    public let workingDirectory: String
    /// 发起时的配置快照。
    public let profileSnapshot: LaunchProfile
    /// 启动器为命令名时：交给 helper 在终端页登录环境的 PATH 中查找（如 codex、grok）。
    public var commandName: String? = nil

    public var argv: [String] { [commandName ?? executablePath] + arguments }

    public init(requestID: UUID, managerSessionID: UUID, profileID: UUID, cli: CLIKind, entry: String,
                executablePath: String, arguments: [String], nativeSessionID: NativeSessionID?, workingDirectory: String,
                profileSnapshot: LaunchProfile, commandName: String? = nil) {
        self.requestID = requestID
        self.managerSessionID = managerSessionID
        self.profileID = profileID
        self.cli = cli
        self.entry = entry
        self.executablePath = executablePath
        self.arguments = arguments
        self.nativeSessionID = nativeSessionID
        self.workingDirectory = workingDirectory
        self.profileSnapshot = profileSnapshot
        self.commandName = commandName
    }
}

/// 启动所需的宿主环境，测试中可整体替换。
public struct LaunchEnvironment: Sendable {
    public var homeDirectory: String

    public init(homeDirectory: String) {
        self.homeDirectory = homeDirectory
    }

    public static func current() -> LaunchEnvironment {
        LaunchEnvironment(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    }
}

public enum LaunchError: Error, Equatable, LocalizedError {
    case profileNotFound(UUID)
    case cliTypeChanged(profileID: UUID, expected: CLIKind, actual: CLIKind)
    case entryNotFound(String)
    case commandNotFound(String)
    case entryNotExecutable(String)
    case entryMustBeAbsolute(String)
    case workingDirectoryNotAbsolute(String)
    case workingDirectoryUnavailable(String)
    case sessionNotFound(UUID)
    case executorFailed(String)
    case launchUncertain(String)
    case launchInProgress(UUID)
    case invalidSessionName(String)
    case terminalNotAvailable(UUID)
    case terminal(TerminalScriptingError)
    case focusNotConfirmed(UUID)
    case processStillRunning(UUID)
    case windowHasOtherTabs(UUID)
    case sessionStillActive(UUID)

    public var errorDescription: String? {
        switch self {
        case .profileNotFound:
            "The profile was deleted; choose one again from the launcher"
        case .cliTypeChanged(_, let expected, let actual):
            "The profile's CLI type changed from \(expected.displayName) to \(actual.displayName); it cannot launch with its original identity"
        case .entryNotFound(let entry):
            "Launcher “\(entry)” not found"
        case .commandNotFound(let entry):
            "Command “\(entry)” was not found in the login shell's PATH"
        case .entryNotExecutable(let path):
            "Launcher “\(path)” is not executable"
        case .entryMustBeAbsolute(let entry):
            "Launcher “\(entry)” must be a command name or an absolute path"
        case .workingDirectoryNotAbsolute(let path):
            "Working directory “\(path)” is not an absolute path"
        case .workingDirectoryUnavailable(let path):
            "The original working directory “\(path)” does not exist or is not a directory; launch stopped"
        case .sessionNotFound:
            "Session not found"
        case .executorFailed(let reason):
            "Launch failed: \(reason)"
        case .launchUncertain(let reason):
            "Cannot confirm whether it started: \(reason). The session is marked as unknown and will not be retried"
        case .launchInProgress:
            "A session is already being created for this profile; please wait"
        case .invalidSessionName(let reason):
            reason
        case .terminalNotAvailable:
            "This session has no confirmed terminal page"
        case .terminal(let error):
            error.errorDescription
        case .focusNotConfirmed:
            "Switch requested, but the target session could not be confirmed as shown"
        case .processStillRunning:
            "Programs are still running in this session; confirm before closing"
        case .windowHasOtherTabs:
            "The window has other tabs; stopped to avoid closing them"
        case .sessionStillActive:
            "The session is still running; its record cannot be removed"
        }
    }
}
