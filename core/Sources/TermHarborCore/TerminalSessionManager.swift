import Foundation

/// 受管 Terminal 会话的统一入口：新建、核对（refresh）、切换、重命名、关闭。
///
/// 身份判断只依据可核实的事实，不依据窗口标题或索引：
/// - 启动链：会话 ID → 请求 ID → 票据 ID → helper 回报（PID + 启动时间 + TTY）；
/// - Terminal：Terminal 实例（PID + 启动时间）+ 窗口 ID + 标签 TTY；
/// - 进程：PID + 启动时间一致且控制终端等于绑定 TTY，才算“运行中”。
/// 无法核实时标记为未知，不切换、不关闭、不重新归属任何窗口。
public final class TerminalSessionManager: @unchecked Sendable {
    public struct RefreshSummary: Equatable, Sendable {
        /// Terminal 窗口列表是否读取成功。
        public var terminalReadable: Bool
        public var terminalError: TerminalScriptingError?
    }

    public enum CloseResult: Equatable, Sendable {
        case closed
        /// 已请求关闭，但窗口仍在（例如用户在 Terminal 的确认框中取消）。
        case stillOpen
    }

    public struct RenameResult: Equatable, Sendable {
        public var session: ManagedSession
        /// Terminal 标签标题是否已同步并读回一致。
        public var titleSynced: Bool
        public var titleError: String?
    }

    public let coordinator: LaunchCoordinator
    public var registry: SessionRegistry { coordinator.registry }
    private let paths: TerminalPaths
    private let scripting: TerminalScripting
    private let inspector: ProcessInspecting
    private let now: @Sendable () -> Date
    private let locator: NativeSessionLocating?
    private let guardRegistry: GuardRegistry?
    private let lock = NSLock()
    private var inFlightProfiles: Set<UUID> = []
    private var clickResults: [UUID: UUID] = [:]

    public init(coordinator: LaunchCoordinator, paths: TerminalPaths, scripting: TerminalScripting,
                inspector: ProcessInspecting, locator: NativeSessionLocating? = nil, guardRegistry: GuardRegistry? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.coordinator = coordinator
        self.paths = paths
        self.scripting = scripting
        self.inspector = inspector
        self.locator = locator
        self.guardRegistry = guardRegistry
        self.now = now
    }

    // MARK: - 查询

    /// 某配置的会话列表（按创建顺序）。不同配置即使 CLI 相同也互不混入。
    public func sessions(profileID: UUID) -> [ManagedSession] {
        registry.all().filter { $0.profileID == profileID }
    }

    /// 上次运行结束时（正常退出、崩溃或关机）终端页仍打开的会话，按创建顺序。
    /// 终端页随 TermHarbor 进程存在，这些页已经不在了；须在本次运行第一次核对之前读取，核对后它们会标记为已关闭。
    /// 启动失败的页不在其中。
    /// 终端页中程序设置的标题改变。目前只解读 Codex 标题中的工作目录（见 CodexTitle），其他 CLI 与恢复页忽略。
    public func terminalTitleChanged(_ title: String, at location: TerminalLocation) {
        guard let s = registry.all().first(where: { $0.terminal?.location == location && $0.terminalState == .open }),
              s.cli == .codex, s.restoredFrom == nil, s.isActive,
              let parsed = CodexTitle.parse(title, home: coordinator.environment.homeDirectory) else { return }
        let record = parsed.threadPrefix.flatMap { locator?.codexRecordDirectory(threadPrefix: $0) }
        guard let directory = parsed.resolve(recordDirectory: record) else { return }
        try? registry.update(s.id) {
            $0.actualDirectory = URL(fileURLWithPath: directory).standardized.path
            $0.directorySource = .reportedByCLI
            $0.directoryObservedAt = now()
        }
    }

    public func sessionsOpenAtLastExit(before launch: Date) -> [ManagedSession] {
        registry.all().filter { s in
            guard s.createdAt < launch, s.terminal != nil, s.terminalState == .open || s.terminalState == .unknown else { return false }
            if case .failed = s.status { return false }
            return true
        }
    }

    // MARK: - 新建

    /// 启动器首页选择配置后新建。`clickID` 由界面为每次点击生成：同一点击重复送达只返回首次结果。
    @discardableResult
    public func createSession(profileID: UUID, clickID: UUID) throws -> ManagedSession {
        try once(profileID: profileID, clickID: clickID) { try coordinator.startNewSession(profileID: profileID) }
    }

    /// 窗口左栏“＋”：沿用窗口所属配置新建。
    @discardableResult
    public func createSession(inWindowOf snapshot: LaunchProfile, clickID: UUID) throws -> ManagedSession {
        try once(profileID: snapshot.id, clickID: clickID) { try coordinator.startNewSession(inWindowOf: snapshot) }
    }

    private func once(profileID: UUID, clickID: UUID, _ body: () throws -> ManagedSession) throws -> ManagedSession {
        let earlier: ManagedSession? = try lock.withLock {
            if let id = clickResults[clickID] {
                guard let session = registry.session(id: id) else { throw LaunchError.sessionNotFound(id) }
                return session
            }
            guard inFlightProfiles.insert(profileID).inserted else { throw LaunchError.launchInProgress(profileID) }
            return nil
        }
        if let earlier { return earlier }
        defer { _ = lock.withLock { inFlightProfiles.remove(profileID) } }
        let before = Set(registry.all().map(\.id))
        do {
            let session = try body()
            lock.withLock { clickResults[clickID] = session.id }
            return session
        } catch {
            // 已登记会话（执行器失败或结果未知）时，同一点击不再发起第二次启动。
            if let created = registry.all().first(where: { !before.contains($0.id) && $0.profileID == profileID }) {
                lock.withLock { clickResults[clickID] = created.id }
            }
            throw error
        }
    }

    // MARK: - 核对

    /// 读取 Terminal 窗口与进程表，逐一核实每个会话。可随时重复调用；管理器重启后先调用一次。
    @discardableResult
    public func refresh() -> RefreshSummary {
        var tabs: [TerminalTab]? = nil
        var terminalError: TerminalScriptingError? = nil
        do {
            tabs = try scripting.tabs()
        } catch TerminalScriptingError.notRunning {
            tabs = []
        } catch let error as TerminalScriptingError {
            terminalError = error
        } catch {
            terminalError = .failed(error.localizedDescription)
        }
        let instance = tabs == nil ? nil : inspector.terminalInstance()
        let all = registry.all()
        // 已被各页认领的 CLI 会话 ID（在登记表锁外先读好；reconcile 在锁内执行，不能再读登记表）。
        let claimed = Set(all.compactMap(\.nativeSessionID))
        for session in all {
            try? registry.update(session.id) { reconcile(&$0, tabs: tabs, instance: instance, claimed: claimed) }
        }
        return RefreshSummary(terminalReadable: tabs != nil, terminalError: terminalError)
    }

    private func reconcile(_ s: inout ManagedSession, tabs: [TerminalTab]?, instance: ProcessIdentity?, claimed: Set<NativeSessionID> = []) {
        if s.terminalState == .closed, s.status == .exited { return }
        if case .failed = s.status {
            // 启动失败的会话不再改变进程状态，但窗口状态仍需跟踪（窗口可能被关闭）。
            reconcileTerminal(&s, tabs: tabs, instance: instance)
            return
        }

        // 1. helper 回报：启动器身份、退出码。
        var exited = false
        if let ticket = s.ticketID, let report = LaunchReport.read(ticket, paths: paths), report.managerSessionID == s.id {
            if report.phase == .failed {
                s.status = .failed(report.error ?? "The helper reported a launch failure")
                s.evidence.exitCode = report.exitCode
                return
            }
            if report.phase == .exited {
                exited = true
                s.evidence.exitCode = report.exitCode
                s.evidence.exitSignal = report.exitSignal
            }
            if s.process == nil, let process = report.process, let tty = report.tty {
                if let binding = s.terminal, binding.location.tty != tty {
                    s.status = .unknown("The TTY reported by the helper does not match the terminal page")
                    return
                }
                if s.terminal == nil, let tabs {
                    // 启动结果未知时：仅当回报 TTY 在当前 Terminal 中唯一对应一个标签才绑定。
                    let matches = tabs.filter { $0.tty == tty }
                    if matches.count == 1 {
                        s.terminal = TerminalBinding(instance: instance, location: matches[0].location)
                    }
                }
                s.process = process
                s.evidence.helperStarted = true
                // 是否为 CLI 本体只看实际观察到的进程映像（见下方第 2 步），不凭配置的命令名推断。
            } else if s.process == nil, !exited {
                s.status = .unknown("The helper report lacks the process or TTY")
                return
            }
        } else if s.process == nil, let ticket = s.ticketID, LaunchTicket.isPending(ticket, paths: paths) {
            let created = LaunchTicket.createdAt(ticket, paths: paths) ?? .distantPast
            if now().timeIntervalSince(created) > LaunchTicket.maxAge, LaunchTicket.revoke(ticket, paths: paths) {
                s.status = .failed("The helper did not claim the launch ticket in time; it was revoked")
                if s.terminal != nil { s.terminalState = .open }
                return
            }
        } else if s.process == nil, s.status == .pending || s.status == .dispatched,
                  now().timeIntervalSince(s.createdAt) > LaunchTicket.maxAge {
            // 启动中途中断（例如管理器在派发前后退出）：没有待领取的票据，也没有 helper 回报。
            s.status = .unknown("Launch did not finish: no helper report within the time limit")
            return
        }

        // 2. 进程：身份、映像、cwd、guard 登记、原生会话 ID。
        if !exited, let process = s.process, let snap = inspector.snapshot(pid: process.pid), snap.identity == process {
            if let tty = s.terminal?.location.tty, snap.tty != tty {
                s.status = .unknown("The process's controlling terminal does not match the bound TTY")
            } else if s.terminal == nil {
                s.status = .unknown("The process exists, but its terminal page could not be confirmed")
            } else {
                s.status = .running
            }
            // 启动脚本（zsh 等）常以子进程运行 CLI，CLI 内切换目录（如 Claude Code 的 /cd）只改变 CLI 进程的 cwd。
            // 因此优先读进程树中最上层的 CLI 本体（主进程）的 cwd，找不到时才退回登记的顶层进程。
            let cliMember = s.restoredFrom == nil
                ? inspector.processTree(root: process.pid).dropFirst().first { pid in
                    inspector.snapshot(pid: pid)?.executablePath.map { Self.isCLIImage($0, cli: s.cli) } ?? false }
                : nil
            if s.directorySource == .reportedByCLI {
                // CLI 自己回报的目录优先（Codex 进程的 cwd 不随对话目录变化）。
            } else if let cwd = cliMember.flatMap({ inspector.snapshot(pid: $0)?.cwd }) ?? snap.cwd {
                s.actualDirectory = cwd
                s.directorySource = .observed
                s.directoryObservedAt = now()
            } else if s.directorySource == .observed {
                s.directorySource = .stale
            }
            if let image = snap.executablePath {
                s.evidence.observedExecutable = image
                if Self.isCLIImage(image, cli: s.cli) { s.evidence.cliObserved = true }
            }
            if !s.evidence.cliObserved {
                // 启动脚本也可能以子进程方式运行 CLI（不 exec）。
                for member in inspector.processTree(root: process.pid).dropFirst() {
                    if let image = inspector.snapshot(pid: member)?.executablePath, Self.isCLIImage(image, cli: s.cli) {
                        s.evidence.cliObserved = true
                        break
                    }
                }
            }
            if s.cli == .claudeCode, let guardRegistry, s.evidence.guardRegistered != true {
                if guardRegistry.isRegistered(process) {
                    s.evidence.guardRegistered = true
                } else if s.evidence.cliObserved {
                    s.evidence.guardRegistered = false
                }
            }
            if s.evidence.guardRegistered == true, s.evidence.cliObserved { s.evidence.sandbox = .inferredFromGuardChain }
            // CLI 本体的参数里是否真的带着指定的会话 ID（启动器可能没有转发参数）。
            // 证据可能在见到 CLI 本体之前就升级为 recordFound，因此也要检查。
            if s.evidence.cliObserved, s.evidence.nativeIDInArguments == nil, let id = s.nativeSessionID,
               [.assigned, .recordFound].contains(s.nativeSessionEvidence) {
                let cliArgs = inspector.processTree(root: process.pid).compactMap { pid -> [String]? in
                    guard let image = inspector.snapshot(pid: pid)?.executablePath, Self.isCLIImage(image, cli: s.cli) else { return nil }
                    return inspector.arguments(pid: pid)
                }
                if !cliArgs.isEmpty {
                    let passed = cliArgs.contains { $0.dropFirst().contains { $0.lowercased() == id.value } }
                    s.evidence.nativeIDInArguments = passed
                    if !passed {
                        s.nativeSessionID = nil
                        s.nativeSessionEvidence = .none
                    }
                }
            }
            // 恢复的终端页只运行普通 shell，不对应任何 CLI 会话记录。
            if s.status == .running, s.restoredFrom == nil, let locator {
                if s.nativeSessionID == nil {
                    if let found = locator.discoverSession(cli: s.cli, pid: process.pid) {
                        s.nativeSessionID = found
                        s.nativeSessionEvidence = .openByProcess
                    } else if s.evidence.nativeIDInArguments != false,
                              let found = locator.matchByTimeAndDirectory(cli: s.cli, startedAt: s.createdAt, directory: s.launchDirectory,
                                                                          excluding: claimed) {
                        s.nativeSessionID = found
                        s.nativeSessionEvidence = .matchedByTimeAndDirectory
                    }
                } else if let id = s.nativeSessionID, s.nativeSessionEvidence == .assigned,
                          locator.recordExists(cli: s.cli, id: id) {
                    s.nativeSessionEvidence = .recordFound
                }
            }
        } else if s.process != nil || exited {
            s.status = Self.statusAfterExit(s)
            if s.directorySource == .observed || s.directorySource == .reportedByCLI { s.directorySource = .stale }
        }

        reconcileTerminal(&s, tabs: tabs, instance: instance)
    }

    /// Terminal 窗口状态。读取失败时不改动绑定，只标记未知。
    private func reconcileTerminal(_ s: inout ManagedSession, tabs: [TerminalTab]?, instance: ProcessIdentity?) {
        guard let binding = s.terminal else { return }
        guard let tabs else {
            s.terminalState = .unknown
            return
        }
        if binding.instance == nil || binding.instance != instance {
            // Terminal 已退出或重启：旧窗口 ID 不再可信。
            s.terminalState = .closed
        } else if tabs.contains(where: { $0.location == binding.location }) {
            s.terminalState = .open
        } else if s.status == .running, let moved = tabs.first(where: { $0.tty == binding.location.tty }) {
            // 标签被拖到其他窗口：进程仍在同一 TTY 上，身份已由进程核实。
            s.terminal?.location = moved.location
            s.terminalState = .open
        } else {
            s.terminalState = .closed
            if s.status == .running { s.status = .unknown("The terminal page was closed, but the process is still running") }
        }
        if s.terminalState == .closed, case .dispatched = s.status {
            s.status = .unknown("The terminal page closed before any launch report arrived")
        }
    }

    // MARK: - 操作

    /// 切换到会话所在的 Terminal 标签。不会重新启动任何程序。
    public func focus(sessionID: UUID) throws {
        let (session, location) = try confirmedLocation(sessionID)
        let selected: String
        do { selected = try scripting.focus(location) } catch let e as TerminalScriptingError { throw LaunchError.terminal(e) }
        guard selected == location.tty else { throw LaunchError.focusNotConfirmed(session.id) }
    }

    /// 可选的侧栏贴靠：把会话所在的 Terminal 窗口移到给定位置。只移动身份已确认的窗口。
    public func moveTerminalWindow(sessionID: UUID, bounds: [Int]) throws {
        let (_, location) = try confirmedLocation(sessionID)
        do { try scripting.setWindowBounds(bounds, at: location) } catch let e as TerminalScriptingError { throw LaunchError.terminal(e) }
    }

    /// 读取会话所在 Terminal 窗口的位置。只读取身份已确认的窗口。
    public func terminalWindowBounds(sessionID: UUID) throws -> [Int] {
        let (_, location) = try confirmedLocation(sessionID)
        do { return try scripting.windowBounds(at: location) } catch let e as TerminalScriptingError { throw LaunchError.terminal(e) }
    }

    /// 修改内部名称；`syncTitle` 时同步 Terminal 标签自定义标题并读回核对。名称不参与身份判断。
    @discardableResult
    public func rename(sessionID: UUID, to name: String, syncTitle: Bool = true) throws -> RenameResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= ProfileDraft.maxNameLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw LaunchError.invalidSessionName("Session names must be 1–\(ProfileDraft.maxNameLength) characters without control characters")
        }
        try registry.update(sessionID) { $0.displayName = trimmed }
        var synced = false, titleError: String? = nil
        if syncTitle {
            do {
                let (_, location) = try confirmedLocation(sessionID)
                synced = try scripting.setCustomTitle(trimmed, at: location) == trimmed
                if !synced { titleError = "The terminal title read back differently" }
            } catch {
                titleError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
        return RenameResult(session: registry.session(id: sessionID)!, titleSynced: synced, titleError: titleError)
    }

    /// 关闭会话所在窗口。只关闭身份已确认、且只含该标签的窗口；
    /// 仍有程序运行时，必须由用户确认（`confirmRunning`），并保留 Terminal 自身的确认流程，不发送任何信号。
    public func close(sessionID: UUID, confirmRunning: Bool = false) throws -> CloseResult {
        let (session, location) = try confirmedLocation(sessionID)
        let tabs = try readTabs()
        let windowTabs = tabs.filter { $0.windowID == location.windowID }
        guard windowTabs.count == 1, windowTabs[0].tty == location.tty else { throw LaunchError.windowHasOtherTabs(sessionID) }
        if !confirmRunning, session.status == .running || windowTabs[0].busy {
            throw LaunchError.processStillRunning(sessionID)
        }
        do {
            try scripting.closeWindow(location)
        } catch TerminalScriptingError.timeout {
            // 可能正在等待 Terminal 的确认框；以核对结果为准。
        } catch let e as TerminalScriptingError {
            throw LaunchError.terminal(e)
        }
        refresh()
        return registry.session(id: sessionID)?.terminalState == .closed ? .closed : .stillOpen
    }

    /// 从列表移除已结束会话的记录。运行中或状态未确认的会话不能移除。
    public func forget(sessionID: UUID) throws {
        guard let session = registry.session(id: sessionID) else { throw LaunchError.sessionNotFound(sessionID) }
        guard !session.isActive, session.terminalState != .open else { throw LaunchError.sessionStillActive(sessionID) }
        if case .unknown = session.status { throw LaunchError.sessionStillActive(sessionID) }
        try registry.remove(sessionID)
    }

    /// 进程映像是否为 CLI 本体：文件名等于 CLI 名，或为“CLI 名-版本号…”（如 grok-1.0.92-macos-aarch64）。
    /// `claude-guard` 等启动器不算。
    static func isCLIImage(_ path: String, cli: CLIKind) -> Bool {
        let name = (path as NSString).lastPathComponent
        let expected: String
        switch cli {
        case .claudeCode: expected = "claude"
        case .codex: expected = "codex"
        case .grok: expected = "grok"
        }
        guard name != expected else { return true }
        guard name.hasPrefix(expected + "-"), let next = name.dropFirst(expected.count + 1).first else { return false }
        return next.isNumber
    }

    /// claude-guard 的已知退出码（见其源码）：均发生在 CLI 启动之前。
    static let guardExitReasons: [Int32: String] = [
        69: "egress check failed", 71: "process guard registration failed", 72: "tool environment script missing or unreadable",
    ]

    /// 进程已结束：未见到 CLI 本体且非正常退出 → 启动失败；否则为已退出。
    static func statusAfterExit(_ s: ManagedSession) -> ManagedSession.Status {
        let e = s.evidence
        guard !e.cliObserved else { return .exited }
        if let code = e.exitCode, code != 0 {
            var reason = "The launcher exited before the CLI started (exit code \(code))"
            if (s.profileSnapshot.entry as NSString).lastPathComponent == "claude-guard", let hint = guardExitReasons[code] {
                reason += ": " + hint
            }
            return .failed(reason)
        }
        if let signal = e.exitSignal { return .failed("The launcher was terminated by signal \(signal) before the CLI started") }
        return .exited
    }

    /// 先核对，再返回已确认的位置：Terminal 实例一致、窗口 ID 与 TTY 均在当前列表中。
    private func confirmedLocation(_ id: UUID) throws -> (ManagedSession, TerminalLocation) {
        let summary = refresh()
        if let error = summary.terminalError { throw LaunchError.terminal(error) }
        guard let session = registry.session(id: id) else { throw LaunchError.sessionNotFound(id) }
        guard session.terminalState == .open, let binding = session.terminal else {
            throw LaunchError.terminalNotAvailable(id)
        }
        if case .unknown = session.status { throw LaunchError.terminalNotAvailable(id) }
        return (session, binding.location)
    }

    private func readTabs() throws -> [TerminalTab] {
        do { return try scripting.tabs() } catch let e as TerminalScriptingError { throw LaunchError.terminal(e) }
    }
}
