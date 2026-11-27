import Foundation

/// Terminal 中一个标签的只读快照。
public struct TerminalTab: Equatable, Sendable {
    public let windowID: Int
    /// 标签在窗口中的序号，只作显示，不作身份。
    public let tabIndex: Int
    public let tty: String
    public let busy: Bool
    public let selected: Bool

    public init(windowID: Int, tabIndex: Int, tty: String, busy: Bool, selected: Bool) {
        self.windowID = windowID
        self.tabIndex = tabIndex
        self.tty = tty
        self.busy = busy
        self.selected = selected
    }

    public var location: TerminalLocation { TerminalLocation(windowID: windowID, tty: tty) }
}

public enum TerminalScriptingError: Error, Equatable, Sendable, LocalizedError {
    /// 未获 Automation 授权（errAEEventNotPermitted，-1743）。
    case permissionDenied
    /// Terminal 未运行。只读操作不会为此启动 Terminal。
    case notRunning
    /// 目标窗口或标签不存在。
    case notFound
    /// 窗口内有多个标签，拒绝整窗关闭。
    case otherTabs
    /// Apple Event 超时，结果未知。
    case timeout
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: "TermHarbor is not allowed to control Terminal (check System Settings › Privacy & Security › Automation; calls from a sandboxed process are also denied)"
        case .notRunning: "Terminal is not running"
        case .notFound: "Target terminal window or tab not found"
        case .otherTabs: "The target window has other tabs"
        case .timeout: "Terminal timed out"
        case .failed(let detail): "Terminal operation failed: \(detail)"
        }
    }
}

/// Terminal.app 的最小控制接口。实现必须只把数据作为参数传递，不拼接脚本。
public protocol TerminalScripting: AnyObject {
    /// 在新窗口执行命令（`do script` 不带目标），返回新标签位置。
    func openWindow(command: String) throws -> TerminalLocation
    /// 列出所有窗口的标签。Terminal 未运行时抛出 `.notRunning`，不启动 Terminal。
    func tabs() throws -> [TerminalTab]
    /// 选中目标标签、前置其窗口并激活 Terminal；返回之后前台窗口选中标签的 TTY，供核对。
    func focus(_ location: TerminalLocation) throws -> String
    /// 设置标签自定义标题，返回读回的标题。
    func setCustomTitle(_ title: String, at location: TerminalLocation) throws -> String
    /// 关闭只含该标签的窗口；窗口还有其他标签时抛出 `.otherTabs`。
    func closeWindow(_ location: TerminalLocation) throws
    /// 设置窗口位置（AppleScript 坐标：主屏左上为原点，{左, 上, 右, 下}）。用于可选的侧栏贴靠。
    func setWindowBounds(_ bounds: [Int], at location: TerminalLocation) throws
    /// 读取窗口位置（同上坐标）。
    func windowBounds(at location: TerminalLocation) throws -> [Int]
}

public extension TerminalScripting {
    func setWindowBounds(_ bounds: [Int], at location: TerminalLocation) throws {
        throw TerminalScriptingError.failed("Moving the window is not supported")
    }
    func windowBounds(at location: TerminalLocation) throws -> [Int] {
        throw TerminalScriptingError.failed("Reading the window position is not supported")
    }
}

/// 进程信息快照。
public struct ProcessSnapshot: Equatable, Sendable {
    public let identity: ProcessIdentity
    /// 控制终端（如 `/dev/ttys003`），没有时为 nil。
    public let tty: String?
    /// 进程当前工作目录，无法读取时为 nil。
    public let cwd: String?
    /// 当前进程映像（exec 后会变化，如 sh → sandbox-exec → claude）。
    public let executablePath: String?
    public let parentPID: Int32?

    public init(identity: ProcessIdentity, tty: String?, cwd: String?,
                executablePath: String? = nil, parentPID: Int32? = nil) {
        self.identity = identity
        self.tty = tty
        self.cwd = cwd
        self.executablePath = executablePath
        self.parentPID = parentPID
    }
}

/// 进程检查接口。
public protocol ProcessInspecting: AnyObject {
    /// 进程不存在或已成僵尸时返回 nil。
    func snapshot(pid: Int32) -> ProcessSnapshot?
    /// 当前用户正在运行的 Terminal.app 进程身份。
    func terminalInstance() -> ProcessIdentity?
    /// 进程的 argv；无法读取时为 nil。
    func arguments(pid: Int32) -> [String]?
    /// 进程打开的文件路径。
    func openFiles(pid: Int32) -> [String]
    /// 直接子进程。
    func children(pid: Int32) -> [Int32]
    /// 当前用户的全部进程。
    func userProcesses() -> [Int32]
}

public extension ProcessInspecting {
    func arguments(pid: Int32) -> [String]? { nil }
    func openFiles(pid: Int32) -> [String] { [] }
    func children(pid: Int32) -> [Int32] { [] }
    func userProcesses() -> [Int32] { [] }

    /// 进程及其全部后代（广度优先，带上限防止异常循环）。
    func processTree(root: Int32, limit: Int = 64) -> [Int32] {
        var result = [root], queue = [root]
        while let next = queue.first, result.count < limit {
            queue.removeFirst()
            for child in children(pid: next) where !result.contains(child) {
                result.append(child)
                queue.append(child)
            }
        }
        return result
    }
}
