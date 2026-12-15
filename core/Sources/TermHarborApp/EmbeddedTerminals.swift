import AppKit
import SwiftTerm
import TermHarborCore

/// TermHarbor 窗口内嵌的终端页（SwiftTerm）。实现 Core 的 `TerminalScripting`，
/// 因此会话管理器（身份、核对、关闭确认）原样复用：
/// - “窗口 ID”是终端页编号，“TTY”是该页伪终端的设备名；
/// - 每页由用户登录 shell（`-l -c`）执行 `exec 'termharbor-launch' --root … 票据`，得到与 Terminal 相同的默认环境，
///   之后与 Step 3 相同：helper → 用户指定的启动器（如 claude-guard → Seatbelt → claude）；
/// - 终端页只存在于本进程中：退出 TermHarbor 会结束其中的程序（退出前会询问）。
/// 会话管理器在后台队列调用这些方法，涉及视图的部分同步切换到主线程执行。
final class EmbeddedTerminals: TerminalScripting, @unchecked Sendable {
    final class Page {
        let id: Int
        let profileID: UUID
        let view: LocalProcessTerminalView
        var tty = ""
        var ended = false
        /// 终端中程序设置的标题（OSC 0/2，与 Terminal.app 窗口标题的来源相同），例如 Claude Code 的「✳ 任务名」。
        var title = ""
        init(id: Int, profileID: UUID, view: LocalProcessTerminalView) {
            self.id = id
            self.profileID = profileID
            self.view = view
        }
    }

    /// 页面增删或结束时通知界面（主线程）。
    var onChange: () -> Void = {}
    /// 切换到某页（主线程）：由该页所属配置的窗口显示它。
    var onFocus: (Page) -> Void = { _ in }
    /// 某页的程序标题改变（主线程）。只刷新显示，不触发会话核对。
    var onTitle: (Page) -> Void = { _ in }
    /// 下一次 openWindow 所属的配置（由 AppController 在同一后台队列中、调用新建之前设置）。
    var nextProfileID: UUID?
    /// 下一次 openWindow 在终端中先显示的文字（只显示，不发给程序）；用后清空。设置方式同 `nextProfileID`。
    var nextBanner: String?

    private(set) var pages: [Int: Page] = [:]
    /// 终端页编号在各次启动之间也不能重复：会话记录会保存编号，若每次都从 1 开始，
    /// 新页会与上次留下的已关闭会话同号而被认错。因此以启动时刻（毫秒）为起点。
    private var nextID = Int(Date().timeIntervalSince1970 * 1000)
    private let shell = String(cString: getpwuid(getuid())!.pointee.pw_shell)
    /// SwiftTerm 的回调对象属于主线程；只在主线程上（openWindow 的 onMain 中）首次创建。
    private lazy var delegateProxy: ProcessDelegate = MainActor.assumeIsolated {
        let proxy = ProcessDelegate()
        proxy.owner = self
        return proxy
    }

    func pages(profileID: UUID) -> [Page] { pages.values.filter { $0.profileID == profileID }.sorted { $0.id < $1.id } }
    func page(id: Int) -> Page? { pages[id] }

    private func onMain<T>(_ body: () throws -> T) rethrows -> T {
        Thread.isMainThread ? try body() : try DispatchQueue.main.sync(execute: body)
    }

    /// 与 Terminal.app 相同，以交互式登录 shell 运行（会读取 `.zprofile` 与 `.zshrc`）。
    /// 只用 `-l` 时 zsh 不读 `.zshrc`，写在其中的 PATH（例如 Grok 安装器加入的 `~/.grok/bin`）会缺失，
    /// 启动器留空时 helper 就找不到命令。
    static func shellArguments(command: String) -> [String] { ["-l", "-i", "-c", "exec " + command] }

    // MARK: TerminalScripting

    func openWindow(command: String) throws -> TerminalLocation {
        guard let profileID = nextProfileID else { throw TerminalScriptingError.failed("No profile was specified for the terminal page") }
        let banner = nextBanner
        nextBanner = nil
        let page: Page = onMain {
            let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 520))
            Self.apply(TerminalLook.current, to: view)
            view.processDelegate = delegateProxy
            let page = Page(id: nextID, profileID: profileID, view: view)
            nextID += 1
            pages[page.id] = page
            if let banner { view.feed(text: banner) }
            view.startProcess(executable: shell, args: Self.shellArguments(command: command),
                              environment: Terminal.getEnvironmentVariables(termName: "xterm-256color"),
                              execName: "-" + (shell as NSString).lastPathComponent,
                              currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
            return page
        }
        // 等待伪终端建立后取得其设备名（即 helper 回报的 TTY）。
        for _ in 0..<50 {
            let fd = onMain { page.view.process?.childfd ?? -1 }
            if fd >= 0, let name = ptsname(fd) {
                let tty = String(cString: name)
                onMain { page.tty = tty; onChange() }
                return TerminalLocation(windowID: page.id, tty: tty)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        onMain { page.view.terminate(); pages[page.id] = nil; onChange() }
        throw TerminalScriptingError.failed("Cannot create the pseudo-terminal")
    }

    func tabs() throws -> [TerminalTab] {
        onMain {
            pages.values.sorted { $0.id < $1.id }.map {
                TerminalTab(windowID: $0.id, tabIndex: 1, tty: $0.tty, busy: !$0.ended && ($0.view.process?.running ?? false), selected: false)
            }
        }
    }

    func focus(_ location: TerminalLocation) throws -> String {
        try onMain {
            guard let page = pages[location.windowID], page.tty == location.tty else { throw TerminalScriptingError.notFound }
            onFocus(page)
            return page.tty
        }
    }

    func setCustomTitle(_ title: String, at location: TerminalLocation) throws -> String {
        try onMain {
            guard pages[location.windowID]?.tty == location.tty else { throw TerminalScriptingError.notFound }
            return title
        }
    }

    /// 关闭终端页：仍在运行时由会话管理器在用户确认后才调用；挂断（SIGTERM 交给 helper 转发给 CLI）并移除该页。
    /// 该页中另一进程组的后台作业不会随挂断结束，因此关闭前先记下以该页 TTY 为控制终端的进程，之后逐个结束仍存活的。
    func closeWindow(_ location: TerminalLocation) throws {
        try onMain {
            guard let page = pages[location.windowID], page.tty == location.tty else { throw TerminalScriptingError.notFound }
            let members = Self.members(ttys: [page.tty])
            if !page.ended, page.view.process?.running == true { page.view.terminate() }
            page.view.removeFromSuperview()
            pages[page.id] = nil
            onChange()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { Self.reap(members, grace: 2) }
        }
    }

    /// 退出前：结束所有仍在运行的终端页，以及其中的后台作业。
    func terminateAll() {
        let members = Self.members(ttys: Set(pages.values.map(\.tty)))
        for page in pages.values where !page.ended { page.view.terminate() }
        Self.reap(members, grace: 1)
    }

    /// 以指定 TTY 为控制终端的进程身份（PID + 启动时间），不含 TermHarbor 自身。
    static func members(ttys: Set<String>) -> [ProcessIdentity] {
        let inspector = SystemProcessInspector()
        return inspector.userProcesses().compactMap { pid in
            guard pid != getpid(), let snap = inspector.snapshot(pid: pid), let tty = snap.tty, ttys.contains(tty) else { return nil }
            return snap.identity
        }
    }

    /// 结束仍存活的这些进程：先 SIGTERM，宽限期后 SIGKILL。按 PID + 启动时间核对身份，不会误伤复用了 PID 的其他进程。
    static func reap(_ members: [ProcessIdentity], grace: TimeInterval) {
        let inspector = SystemProcessInspector()
        func alive() -> [ProcessIdentity] { members.filter { inspector.snapshot(pid: $0.pid)?.identity == $0 } }
        for p in alive() { kill(p.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline, !alive().isEmpty { usleep(100_000) }
        for p in alive() { kill(p.pid, SIGKILL) }
    }

    var runningCount: Int { pages.values.filter { !$0.ended && ($0.view.process?.running ?? false) }.count }

    static func apply(_ look: TerminalLook, to view: LocalProcessTerminalView) {
        view.font = look.font
        view.nativeForegroundColor = look.foreground
        view.nativeBackgroundColor = look.background
        view.selectedTextBackgroundColor = look.selection
        view.caretColor = look.cursor
        if look.palette.count == 16 {
            view.installColors(look.palette.map { c in
                SwiftTerm.Color(red: UInt16(c.redComponent * 65535), green: UInt16(c.greenComponent * 65535), blue: UInt16(c.blueComponent * 65535))
            })
        }
    }

    fileprivate func titled(_ view: TerminalView, _ title: String) {
        onMain {
            guard let page = pages.values.first(where: { $0.view === view }) else { return }
            let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard page.title != clean else { return }
            page.title = clean
            onTitle(page)
        }
    }

    fileprivate func ended(_ view: TerminalView) {
        onMain {
            guard let page = pages.values.first(where: { $0.view === view }) else { return }
            page.ended = true
            onChange()
        }
    }
}

/// SwiftTerm 的进程回调。
private final class ProcessDelegate: NSObject, LocalProcessTerminalViewDelegate {
    weak var owner: EmbeddedTerminals?
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { owner?.titled(source, title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { owner?.ended(source) }
}

/// 进程检查：真实进程信息来自系统；“Terminal 实例”是 TermHarbor 自身（终端页随本进程存在）。
final class EmbeddedInspector: ProcessInspecting, @unchecked Sendable {
    private let system = SystemProcessInspector()
    private let me = SystemProcessInspector.currentIdentity()
    func snapshot(pid: Int32) -> ProcessSnapshot? { system.snapshot(pid: pid) }
    func terminalInstance() -> ProcessIdentity? { me }
    func arguments(pid: Int32) -> [String]? { system.arguments(pid: pid) }
    func openFiles(pid: Int32) -> [String] { system.openFiles(pid: pid) }
    func children(pid: Int32) -> [Int32] { system.children(pid: pid) }
    func userProcesses() -> [Int32] { system.userProcesses() }
}
