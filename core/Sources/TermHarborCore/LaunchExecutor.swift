import Foundation

/// 执行器接受请求后的回执。
public struct LaunchReceipt: Equatable, Sendable {
    /// 启动票据 ID（Terminal 执行器使用）。
    public var ticketID: String?
    /// 已打开的 Terminal 位置。
    public var terminal: TerminalBinding?

    public init(ticketID: String? = nil, terminal: TerminalBinding? = nil) {
        self.ticketID = ticketID
        self.terminal = terminal
    }
}

/// 执行器无法确定请求是否已生效（例如 Apple Event 超时）。会话记为身份未知，不重试。
public struct UncertainLaunch: Error, Equatable, Sendable {
    public let reason: String
    public let ticketID: String?

    public init(_ reason: String, ticketID: String? = nil) {
        self.reason = reason
        self.ticketID = ticketID
    }
}

/// 启动执行器。只接收结构化的 `LaunchRequest`，不接收 shell 命令字符串。
public protocol LaunchExecutor: AnyObject {
    func execute(_ request: LaunchRequest) throws -> LaunchReceipt
}

/// 替身执行器：只记录收到的请求，不启动任何进程。可设定下一次调用失败。
public final class MockLaunchExecutor: LaunchExecutor, @unchecked Sendable {
    public struct Failure: Error, LocalizedError {
        public let reason: String
        public init(_ reason: String) { self.reason = reason }
        public var errorDescription: String? { reason }
    }

    private let lock = NSLock()
    private var recorded: [LaunchRequest] = []
    private var pendingFailure: Failure?

    public init() {}

    /// 收到的所有请求（含失败的那次），顺序即调用顺序。
    public var requests: [LaunchRequest] { lock.withLock { recorded } }

    public func failNextLaunch(_ reason: String) {
        lock.withLock { pendingFailure = Failure(reason) }
    }

    public func execute(_ request: LaunchRequest) throws -> LaunchReceipt {
        let failure: Failure? = lock.withLock {
            recorded.append(request)
            defer { pendingFailure = nil }
            return pendingFailure
        }
        if let failure { throw failure }
        return LaunchReceipt()
    }
}
