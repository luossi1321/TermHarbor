import AppKit
import TermHarborCore

/// 界面与 TermHarborCore 之间的唯一接口。
///
/// - 配置：直接使用 `ProfileStore`（新增、编辑、复制、删除、持久化）。
/// - 会话：直接使用 `TerminalSessionManager`（新建、切换、重命名、关闭、核对），
///   终端为本窗口内嵌的 SwiftTerm 终端页（`EmbeddedTerminals`），启动走 Step 3 已验收的管线：
///   登录 shell → termharbor-launch → 用户指定的启动器（如 claude-guard → Seatbelt → claude）。
/// - 可能等待进程的操作都在后台串行队列执行，结果回到主线程并发通知。
/// - 终端页随本进程存在：退出 App 前会询问，确认后结束其中的程序。
final class AppController {
    static let sessionsChanged = Notification.Name("TermHarborSessionsChanged")
    static let profilesChanged = Notification.Name("TermHarborProfilesChanged")
    static let message = Notification.Name("TermHarborMessage")

    struct Options {
        var dataRoot: URL?
        /// 各 CLI 的记录位置；测试模式指向替身目录，绝不读取真实历史。nil 为默认位置。
        var agentRoots: AgentDataRoots?
    }

    /// 本机 CLI 对话历史（只读），供文件树面板中的浏览与搜索使用。
    let history: HistoryIndex

    let paths: TerminalPaths
    /// 数据目录锁（flock）。进程存活期间一直持有，进程结束时由系统释放。
    private let dataLock: Int32
    let manager: TerminalSessionManager
    let terminals = EmbeddedTerminals()
    let home: String
    var store: ProfileStore { manager.coordinator.store }
    private let queue = DispatchQueue(label: "termharbor.control")
    private var refreshInFlight = false
    private var timer: Timer?
    private var inFlightCreates: Set<UUID> = []
    private(set) var lastTerminalError: TerminalScriptingError?

    /// 确认框与输入框可被替换（自检模式用于记录与自动应答）。
    var confirm: (_ message: String, _ detail: String, _ action: String) -> Bool = AppController.alertConfirm
    var prompt: (_ message: String, _ initial: String) -> String? = AppController.alertPrompt

    init(options: Options) throws {
        _ = Self.launchedAt   // 在读取任何会话之前固定本次运行的起点
        home = FileManager.default.homeDirectoryForCurrentUser.path
        paths = options.dataRoot.map { TerminalPaths(root: $0) } ?? .default()
        // 同一数据目录只允许一个 TermHarbor 写入：配置与会话文件都是整份读改写，多个实例会互相覆盖。
        dataLock = try Self.lockDataRoot(paths.root)
        // 命令名由终端页中的 helper 在登录 shell 的 PATH 中查找（与 Terminal 相同），这里只需要家目录。
        let environment = LaunchEnvironment(homeDirectory: home)
        let helper = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("termharbor-launch").path
        let inspector = EmbeddedInspector()
        let roots = options.agentRoots ?? .default(home: home)
        history = HistoryIndex(roots: roots, cacheURL: paths.root.appendingPathComponent("history-cache.json"))
        let locator = NativeSessionLocator(roots: roots, inspector: inspector)
        let executor = TerminalLaunchExecutor(paths: paths, helperPath: helper, scripting: terminals, inspector: inspector)
        let coordinator = LaunchCoordinator(store: ProfileStore(fileURL: paths.profiles), executor: executor,
                                            environment: environment,
                                            registry: try SessionRegistry(persistingTo: paths.sessions))
        manager = TerminalSessionManager(coordinator: coordinator, paths: paths, scripting: terminals, inspector: inspector,
                                         locator: locator, guardRegistry: Self.guardRegistry(home: home))
        terminals.onChange = { [weak self] in self?.refresh() }
    }

    struct DataRootInUse: LocalizedError {
        let path: String
        var errorDescription: String? { "The data directory is in use by another TermHarbor: \(path). Quit the other TermHarbor first." }
    }

    /// 以独占锁锁定数据目录；已被其他进程锁定时报错。
    static func lockDataRoot(_ root: URL) throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = root.appendingPathComponent(".lock").path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: path]) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw DataRootInUse(path: root.path)
        }
        return fd
    }

    /// claude-guard 的进程登记目录（只读，可选）。用 `defaults write local.termharbor.app GuardRegistryDirectory <目录>` 设置
    /// （`~/` 按家目录展开）；未设置或目录不存在时不判断“出口检查已通过”的证据。
    static func guardRegistry(home: String) -> GuardRegistry? {
        guard let configured = UserDefaults.standard.string(forKey: "GuardRegistryDirectory"), !configured.isEmpty else { return nil }
        let path = configured.hasPrefix("~/") ? (home as NSString).appendingPathComponent(String(configured.dropFirst(2))) : configured
        return FileManager.default.fileExists(atPath: path) ? GuardRegistry(directory: URL(fileURLWithPath: path, isDirectory: true)) : nil
    }

    // MARK: 配置

    func profiles() -> [LaunchProfile] {
        do { return try store.all() } catch {
            post(message: L("Cannot read profiles: ") + describe(error))
            return []
        }
    }

    func profile(id: UUID) -> LaunchProfile? { try? store.profile(id: id) }

    @discardableResult
    func saveProfile(id: UUID?, draft: ProfileDraft) throws -> LaunchProfile {
        let saved = try id.map { try store.update(id: $0, with: draft) } ?? store.create(draft)
        NotificationCenter.default.post(name: Self.profilesChanged, object: nil)
        return saved
    }

    func deleteProfile(id: UUID) throws {
        try store.delete(id: id)
        NotificationCenter.default.post(name: Self.profilesChanged, object: nil)
    }

    /// 只解析、不启动：供表单显示启动器实际指向的文件。命令名要在登录 shell 中查找（零点几秒），在后台执行。
    func resolveEntry(_ entry: String, completion: @escaping (String) -> Void) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion(""); return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let text: String
            do {
                let r = try manager.coordinator.resolveEntry(trimmed)
                text = "→ " + SessionPresentation.abbreviate(r.executablePath, home: home)
            } catch {
                text = "⚠︎ " + describe(error)
            }
            DispatchQueue.main.async { completion(text) }
        }
    }

    // MARK: 会话

    /// 本次运行开始的时刻。终端页随 TermHarbor 进程存在，上次运行留下的会话已无法切换，
    /// 因此左栏只列出本次运行中新建、且终端页未关闭的会话（关闭即从左栏消失，与标签页相同）；
    /// 记录仍保留在 sessions.json，不删除。
    static let launchedAt = Date()

    func sessions(profileID: UUID) -> [ManagedSession] {
        runSessions(profileID: profileID).filter { $0.terminalState != .closed }
    }

    /// 本次运行中新建的全部会话（含已关闭），用于给“終端頁 N”稳定编号：关闭某页后其余页不重新编号。
    func runSessions(profileID: UUID) -> [ManagedSession] {
        manager.sessions(profileID: profileID).filter { $0.createdAt >= Self.launchedAt }
    }

    func hasActiveSession(profileID: UUID) -> Bool {
        sessions(profileID: profileID).contains { s in
            // 恢复的 shell 页中还没有运行 CLI：不算进行中，从首页打开时仍新建一页 CLI。
            if s.restoredFrom != nil, !s.evidence.cliObserved { return false }
            switch s.status {
            case .pending, .dispatched, .running: return true
            // 已结束、失败、未知的页即使仍打开也不算进行中：从首页再次打开时会新建一页。
            default: return false
            }
        }
    }

    func isCreating(profileID: UUID) -> Bool { inFlightCreates.contains(profileID) }

    /// 新建会话。按钮点击生成一个 clickID；同一配置正在新建时直接忽略。
    func createSession(snapshot: LaunchProfile, completion: ((Result<ManagedSession, Error>) -> Void)? = nil) {
        guard inFlightCreates.insert(snapshot.id).inserted else { return }
        let click = UUID()
        NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
        queue.async { [self] in
            terminals.nextProfileID = snapshot.id
            let result = Result { try manager.createSession(inWindowOf: snapshot, clickID: click) }
            manager.refresh()
            DispatchQueue.main.async { [self] in
                inFlightCreates.remove(snapshot.id)
                if case .failure(let error) = result { post(message: L("New page failed: ") + describe(error)) }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion?(result)
            }
        }
    }

    /// 重新打开 App 时恢复上次运行结束时仍打开的终端页（像 Terminal 一样）：页面都在，CLI 已中断，
    /// 每页在原工作目录运行普通登录 shell，页首显示恢复时间与工作路径。
    /// 必须在本次运行第一次核对之前调用（候选在调用时立即读取）。完成后回调恢复了终端页的配置（按出现顺序）。
    func restorePreviousPages(completion: @escaping ([LaunchProfile]) -> Void) {
        let previous = manager.sessionsOpenAtLastExit(before: Self.launchedAt)
        guard !previous.isEmpty else { completion([]); return }
        queue.async { [self] in
            var restored: [LaunchProfile] = []
            var failures = 0
            for s in previous {
                terminals.nextProfileID = s.profileID
                terminals.nextBanner = "\u{1b}[2m" + L("Restored session · working directory: %@", s.currentDirectory) + "\u{1b}[0m\r\n"
                do {
                    try manager.coordinator.startRestoredShell(from: s, directory: s.currentDirectory, shell: LoginShellLookup.userShell)
                    if !restored.contains(where: { $0.id == s.profileID }) { restored.append(s.profileSnapshot) }
                } catch {
                    failures += 1
                }
                terminals.nextBanner = nil
            }
            manager.refresh()
            DispatchQueue.main.async { [self] in
                if failures > 0 { post(message: L("%@ pages from the last run could not be restored", String(failures))) }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion(restored)
            }
        }
    }

    /// 读取对话历史（后台执行；未变化的文件走缓存）。
    /// 启动后在后台预读一次对话历史，第一次打开面板时不必等待完整读取。
    func warmHistory() {
        DispatchQueue.global(qos: .utility).async { [history] in _ = history.refresh() }
    }

    func loadHistory(newOnly: Bool = false, completion: @escaping ([HistoryEntry]) -> Void) {
        DispatchQueue.global(qos: newOnly ? .utility : .userInitiated).async { [history] in
            let entries = history.refresh(newOnly: newOnly)
            DispatchQueue.main.async { completion(entries) }
        }
    }

    /// 该对话已在 TermHarbor 的某一页中运行时返回那个会话。
    func openSession(for entry: HistoryEntry) -> ManagedSession? {
        manager.registry.all().first { s in
            s.cli == entry.cli && s.nativeSessionID == entry.nativeID && s.terminalState == .open && s.isActive
        }
    }

    /// 切换到会话的终端页（不重新启动）。
    func focus(sessionID: UUID, completion: ((Error?) -> Void)? = nil) {
        queue.async { [self] in
            var failure: Error?
            do {
                try manager.focus(sessionID: sessionID)
            } catch { failure = error }
            DispatchQueue.main.async { [self] in
                if let failure { post(message: L("Cannot switch: ") + describe(failure), sessionID: sessionID) }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion?(failure)
            }
        }
    }

    func rename(sessionID: UUID, to name: String, completion: ((Error?) -> Void)? = nil) {
        queue.async { [self] in
            var failure: Error?
            do {
                let result = try manager.rename(sessionID: sessionID, to: name)
                if !result.titleSynced, let reason = result.titleError {
                    DispatchQueue.main.async { self.post(message: L("Renamed; terminal title not synced: ") + L10n.translate(reason), sessionID: sessionID) }
                }
            } catch { failure = error }
            DispatchQueue.main.async { [self] in
                if let failure { post(message: L("Cannot rename: ") + describe(failure), sessionID: sessionID) }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion?(failure)
            }
        }
    }

    /// 安全关闭：程序仍在运行时先询问；确认后挂断该终端页（helper 把终止信号转给 CLI）。
    func close(sessionID: UUID, completion: ((Error?) -> Void)? = nil) {
        queue.async { [self] in
            var outcome: Result<TerminalSessionManager.CloseResult, Error> = Result { try manager.close(sessionID: sessionID) }
            if case .failure(LaunchError.processStillRunning) = outcome {
                let approved = DispatchQueue.main.sync {
                    confirm(L("Programs are still running in this session"), L("Closing this page ends its programs, including background ones. Closing only the profile window (⌘W) keeps the pages."), L("Close Page"))
                }
                outcome = approved ? Result { try manager.close(sessionID: sessionID, confirmRunning: true) } : .success(.stillOpen)
            }
            DispatchQueue.main.async { [self] in
                var failure: Error?
                switch outcome {
                case .success(.stillOpen): break
                case .success(.closed): post(message: L("Closed"), sessionID: sessionID)
                case .failure(let error): failure = error; post(message: L("Cannot close: ") + describe(error), sessionID: sessionID)
                }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion?(failure)
            }
        }
    }

    func forget(sessionID: UUID) {
        queue.async { [self] in
            let failure: Error? = { do { try manager.forget(sessionID: sessionID); return nil } catch { return error } }()
            DispatchQueue.main.async { [self] in
                if let failure { post(message: L("Cannot remove: ") + describe(failure), sessionID: sessionID) }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
            }
        }
    }

    /// 后台核对一次（可重复调用；已有一次在进行时跳过）。
    func refresh(completion: (() -> Void)? = nil) {
        guard !refreshInFlight else { completion?(); return }
        refreshInFlight = true
        queue.async { [self] in
            let summary = manager.refresh()
            DispatchQueue.main.async { [self] in
                refreshInFlight = false
                let previous = lastTerminalError
                lastTerminalError = summary.terminalError
                if let error = summary.terminalError, error != previous {
                    post(message: describe(LaunchError.terminal(error)))
                }
                NotificationCenter.default.post(name: Self.sessionsChanged, object: nil)
                completion?()
            }
        }
    }

    /// 有会话需要跟踪时每 2 秒核对一次。
    func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.manager.registry.all().contains(where: { $0.terminalState != .closed || $0.status == .running }) else { return }
            self.refresh()
        }
    }

    /// 在后台队列排在已提交操作之后执行（自检用于等待）。
    func afterQueued(_ block: @escaping () -> Void) {
        queue.async { DispatchQueue.main.async(execute: block) }
    }

    // MARK: 工具

    /// 提示文字；给出会话时只在该会话所属配置的窗口显示。
    func post(message: String, sessionID: UUID? = nil) {
        var info: [String: Any] = ["text": message]
        if let id = sessionID, let profile = manager.registry.session(id: id)?.profileID { info["profileID"] = profile }
        NotificationCenter.default.post(name: Self.message, object: nil, userInfo: info)
    }

    func describe(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        return L10n.translate(text)
    }

    static func alertConfirm(_ message: String, _ detail: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func alertPrompt(_ message: String, _ initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = message
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: L("Save"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
