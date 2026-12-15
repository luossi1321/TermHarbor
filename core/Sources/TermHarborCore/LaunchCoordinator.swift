import Foundation

/// 统一启动入口。启动器首页与窗口左栏“＋”都经过 `dispatch`，
/// 每次调用最多向执行器发送一次请求，失败不自动重试。
///
/// 配置的使用规则：
/// - 每次启动都重新读取当前配置（编辑后的启动器对新启动生效）；
/// - 从已有会话/窗口发起时，配置已删除或 CLI 类型已变更即拒绝，不回退到快照；
/// - 会话登记中保留启动时的快照，不随配置变化。
public final class LaunchCoordinator: @unchecked Sendable {
    public let store: ProfileStore
    public let registry: SessionRegistry
    private let executor: LaunchExecutor
    private let environment: LaunchEnvironment
    private let makeID: @Sendable () -> UUID

    public init(store: ProfileStore,
                executor: LaunchExecutor,
                environment: LaunchEnvironment = .current(),
                registry: SessionRegistry = SessionRegistry(),
                makeID: @escaping @Sendable () -> UUID = { UUID() }) {
        self.store = store
        self.executor = executor
        self.environment = environment
        self.registry = registry
        self.makeID = makeID
    }

    /// 只解析不启动：供配置界面展示启动器实际指向的文件，或给出找不到的原因。
    /// 命令名在登录 shell 中查找（与启动时相同的环境），会运行用户的 shell 启动文件，请勿在主线程调用。
    public func resolveEntry(_ entry: String, lookup: (String) -> String? = { LoginShellLookup.find($0) }) throws -> EntryResolution {
        if entry.contains("/") {
            return EntryResolution(entry: entry, executablePath: try EntryResolver.resolvePath(entry, homeDirectory: environment.homeDirectory), method: .path)
        }
        guard LaunchHelper.isPlainCommand(entry) else { throw LaunchError.entryMustBeAbsolute(entry) }
        guard let found = lookup(entry) else { throw LaunchError.commandNotFound(entry) }
        return EntryResolution(entry: entry, executablePath: found, method: .loginShell)
    }

    /// 启动器首页选择配置：在家目录新建会话。
    @discardableResult
    public func startNewSession(profileID: UUID) throws -> ManagedSession {
        guard let profile = try store.profile(id: profileID) else { throw LaunchError.profileNotFound(profileID) }
        return try startNew(with: profile)
    }

    /// 窗口左栏“＋”：沿用该窗口所属配置，在家目录新建会话。
    /// `windowSnapshot` 为窗口打开时的配置快照，用于检测删除与 CLI 类型变更。
    @discardableResult
    public func startNewSession(inWindowOf windowSnapshot: LaunchProfile) throws -> ManagedSession {
        let profile = try currentProfile(id: windowSnapshot.id, expectedCLI: windowSnapshot.cli)
        return try startNew(with: profile)
    }

    /// 恢复上次运行结束时仍打开的终端页：沿用原配置快照（窗口归属不变），在 `directory` 中运行用户的登录 shell，
    /// 不启动 CLI、不恢复对话。目录已不存在时改在家目录打开。
    @discardableResult
    public func startRestoredShell(from previous: ManagedSession, directory: String, shell: String) throws -> ManagedSession {
        let cwd = (try? Self.checkedDirectory(directory)) ?? environment.homeDirectory
        return try dispatch(profile: previous.profileSnapshot, arguments: ["-l"], nativeSessionID: nil,
                            workingDirectory: cwd, executableOverride: shell) {
            $0.restoredFrom = RestoreOrigin(sessionID: previous.id)
            $0.displayName = previous.displayName
        }
    }

    // MARK: - 统一路径

    private func startNew(with profile: LaunchProfile) throws -> ManagedSession {
        let nativeID = ArgumentPolicy.preassignsNativeSessionID(profile.cli) ? NativeSessionID(makeID()) : nil
        let arguments = ArgumentPolicy.newSessionArguments(cli: profile.cli, nativeSessionID: nativeID)
        return try dispatch(profile: profile, arguments: arguments,
                            nativeSessionID: nativeID,
                            workingDirectory: environment.homeDirectory)
    }

    private func currentProfile(id: UUID, expectedCLI: CLIKind) throws -> LaunchProfile {
        guard let profile = try store.profile(id: id) else { throw LaunchError.profileNotFound(id) }
        guard profile.cli == expectedCLI else {
            throw LaunchError.cliTypeChanged(profileID: id, expected: expectedCLI, actual: profile.cli)
        }
        return profile
    }

    private func dispatch(profile: LaunchProfile,
                          arguments: [String],
                          nativeSessionID: NativeSessionID?,
                          workingDirectory: String,
                          executableOverride: String? = nil,
                          annotate: (inout ManagedSession) -> Void = { _ in }) throws -> ManagedSession {
        // 所有检查在调用执行器之前完成；任何一项失败都不产生请求、不登记会话。
        let cwd = try Self.checkedDirectory(workingDirectory)
        // 路径在这里确认存在且可执行；命令名交给终端页中的 helper，在与 Terminal 相同的登录环境 PATH 中查找。
        let entry = profile.entry.isEmpty ? profile.cli.defaultCommand : profile.entry
        let deferred: String?, executable: String
        if let executableOverride {
            deferred = nil
            executable = try EntryResolver.resolvePath(executableOverride, homeDirectory: environment.homeDirectory)
        } else if entry.contains("/") {
            deferred = nil
            executable = try EntryResolver.resolvePath(entry, homeDirectory: environment.homeDirectory)
        } else {
            guard LaunchHelper.isPlainCommand(entry) else { throw LaunchError.entryMustBeAbsolute(entry) }
            deferred = entry
            executable = ""
        }

        let request = LaunchRequest(
            requestID: makeID(), managerSessionID: makeID(),
            profileID: profile.id, cli: profile.cli, entry: profile.entry,
            executablePath: executable, arguments: arguments,
            nativeSessionID: nativeSessionID, workingDirectory: cwd,
            profileSnapshot: profile, commandName: deferred)

        let id = request.managerSessionID
        try registry.insert(ManagedSession(
            id: id, requestID: request.requestID, profileSnapshot: profile,
            nativeSessionID: nativeSessionID, launchDirectory: cwd, status: .pending))
        try registry.update(id) {
            $0.nativeSessionEvidence = nativeSessionID == nil ? .none : .assigned
            annotate(&$0)
        }

        let receipt: LaunchReceipt
        do {
            receipt = try executor.execute(request)
        } catch let uncertain as UncertainLaunch {
            // 可能已经打开了窗口：保留票据，由后续核对决定，不重试。
            try registry.update(id) {
                $0.status = .unknown(uncertain.reason)
                $0.ticketID = uncertain.ticketID
                $0.terminalState = .unknown
            }
            throw LaunchError.launchUncertain(uncertain.reason)
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            try registry.update(id) { $0.status = .failed(reason) }
            throw LaunchError.executorFailed(reason)
        }
        try registry.update(id) {
            $0.status = .dispatched
            $0.ticketID = receipt.ticketID
            if let terminal = receipt.terminal {
                $0.terminal = terminal
                $0.terminalState = .open
            }
        }
        return registry.session(id: id)!
    }

    /// 工作目录必须是存在的绝对目录；不存在时报错，不替换为家目录或其他路径。
    static func checkedDirectory(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw LaunchError.workingDirectoryNotAbsolute(path) }
        let normalized = URL(fileURLWithPath: path).standardized.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw LaunchError.workingDirectoryUnavailable(path)
        }
        return normalized
    }
}
