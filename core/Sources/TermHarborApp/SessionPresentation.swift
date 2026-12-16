import Foundation
import TermHarborCore

/// 会话在界面上的文字与状态色。纯函数，不访问 AppKit，便于测试。
/// 界面文字为繁体中文；底层传来的说明（简体）经 Hans-Hant 转换后显示。
public enum SessionPresentation {
    public enum Tone: Equatable, Sendable {
        case running, pending, ended, problem
    }

    /// 会话名称：用户命名优先，否则“終端頁 N”（N 为该配置内的创建序号）。
    public static func name(_ session: ManagedSession, index: Int) -> String {
        session.displayName ?? L("Terminal Page %@", String(index + 1))
    }

    public static func status(_ s: ManagedSession) -> (text: String, tone: Tone) {
        var result: (String, Tone)
        switch s.status {
        case .pending, .dispatched:
            result = (L("Starting"), .pending)
        case .running:
            if s.restoredFrom != nil, !s.evidence.cliObserved {
                result = (L("Restored · CLI interrupted"), .ended)
            } else if s.cli == .claudeCode, s.evidence.sandbox == .inferredFromGuardChain {
                result = (L("Running · launched through the guard and sandbox"), .running)
            } else if s.evidence.cliObserved {
                result = (L("Running"), .running)
            } else {
                result = (L("Launcher running"), .pending)
            }
        case .exited:
            result = s.terminalState == .open ? (L("CLI ended · window still open"), .ended) : (L("Ended"), .ended)
        case .failed(let reason):
            result = (L("Launch failed: ") + L10n.translate(reason), .problem)
        case .unknown(let reason):
            result = (L("Identity unknown: ") + L10n.translate(reason), .problem)
        }
        if s.terminalState == .unknown { result.0 += L(" · terminal state unknown") }
        return result
    }

    /// 单行列表右侧的简短状态；运行中不显示。
    public static func badge(_ s: ManagedSession) -> String {
        switch s.status {
        case .pending, .dispatched: L("Starting")
        case .running: s.restoredFrom != nil && !s.evidence.cliObserved ? L("Restored") : ""
        case .exited: L("Ended")
        case .failed: L("Failed")
        case .unknown: L("Unknown")
        }
    }

    /// 工作目录：只把进程上观察到的目录当作实际 cwd；其余情况明确标出。
    public static func directory(_ s: ManagedSession, home: String) -> String {
        switch s.directorySource {
        case .observed, .reportedByCLI:
            return abbreviate(s.actualDirectory ?? s.launchDirectory, home: home)
        case .stale:
            return abbreviate(s.actualDirectory ?? s.launchDirectory, home: home) + L(" (may be outdated)")
        case .launchOnly:
            return L("Actual directory unknown · started in ") + abbreviate(s.launchDirectory, home: home)
        }
    }

    public static func abbreviate(_ path: String, home: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// 会话是否仍需要窗口内的“关闭”操作。
    public static func canClose(_ s: ManagedSession) -> Bool { s.terminalState == .open }

    /// 是否可从列表移除记录（已结束且窗口已关闭，或启动失败且窗口已关闭）。
    public static func canForget(_ s: ManagedSession) -> Bool {
        guard s.terminalState != .open else { return false }
        switch s.status {
        case .exited, .failed: return true
        default: return false
        }
    }

    /// 配置是否仍可用于该窗口新建会话。
    public static func profileProblem(snapshot: LaunchProfile, current: LaunchProfile?) -> String? {
        guard let current else { return L("This profile was deleted; no new sessions can be created. Choose again from the launcher.") }
        guard current.cli == snapshot.cli else {
            return L("This profile's CLI type changed to %@; this window no longer creates sessions. Reopen it from the launcher.", current.cli.displayName)
        }
        return nil
    }
}
