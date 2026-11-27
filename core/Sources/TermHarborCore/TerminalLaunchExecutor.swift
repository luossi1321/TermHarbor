import Foundation

/// 把启动请求交给 Terminal.app：写一次性票据 → `do script` 新窗口执行固定 helper。
///
/// 一个受管会话对应一个 Terminal 窗口（验证基线）。每次调用只发一次 `do script`：
/// - 成功：返回窗口 ID、TTY 与 Terminal 实例；
/// - 明确失败（未授权等）：撤销票据，helper 之后无法再启动；
/// - 超时：可能已开窗，保留票据交给后续核对，标记为身份未知，不重试。
public final class TerminalLaunchExecutor: LaunchExecutor, @unchecked Sendable {
    private let paths: TerminalPaths
    private let helperPath: String
    private let scripting: TerminalScripting
    private let inspector: ProcessInspecting

    public init(paths: TerminalPaths, helperPath: String, scripting: TerminalScripting, inspector: ProcessInspecting) {
        self.paths = paths
        self.helperPath = helperPath
        self.scripting = scripting
        self.inspector = inspector
    }

    public func execute(_ request: LaunchRequest) throws -> LaunchReceipt {
        let ticketID = LaunchTicket.newID()
        let command = try DoScriptCommand.make(helperPath: helperPath, root: paths.root.path, ticketID: ticketID)
        try LaunchTicket.write(request, id: ticketID, paths: paths)
        let location: TerminalLocation
        do {
            location = try scripting.openWindow(command: command)
        } catch TerminalScriptingError.timeout {
            throw UncertainLaunch("Terminal timed out", ticketID: ticketID)
        } catch {
            if LaunchTicket.revoke(ticketID, paths: paths) { throw error }
            // 票据已被领取：说明 helper 已运行，窗口实际存在。
            throw UncertainLaunch("Terminal reported an error, but the helper claimed the ticket", ticketID: ticketID)
        }
        return LaunchReceipt(ticketID: ticketID,
                             terminal: TerminalBinding(instance: inspector.terminalInstance(), location: location))
    }
}
