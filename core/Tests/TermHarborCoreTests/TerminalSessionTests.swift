import Darwin
import Foundation
import Testing
@testable import TermHarborCore

/// 替身 Terminal + 替身进程表：模拟窗口、标签、TTY 分配与复用、helper 运行、进程退出、
/// 用户手动关窗、Terminal 重启和权限拒绝。不发送任何 Apple Event。
final class FakeWorld: TerminalScripting, ProcessInspecting, @unchecked Sendable {
    struct Tab { var tty: String; var pid: Int32?; var title = "" }
    struct Window { var id: Int; var tabs: [Tab]; var selected = 0 }

    let paths: TerminalPaths
    var windows: [Window] = []          // 前到后
    var processes: [Int32: ProcessSnapshot] = [:]
    var running = false
    var permissionDenied = false
    var helperRuns = true
    var timeoutNextOpen = false
    var instance = ProcessIdentity(pid: 90, startMicroseconds: 1)
    var nextWindowID = 1
    var nextPID: Int32 = 1000
    var openCalls = 0
    var closeCalls = 0
    var argv: [Int32: [String]] = [:]
    var openFileMap: [Int32: [String]] = [:]
    var childMap: [Int32: [Int32]] = [:]
    var tickets: [Int32: (ticket: String, session: UUID)] = [:]
    var commands: [String] = []
    var onOpen: (() -> Void)?

    init(paths: TerminalPaths) { self.paths = paths }

    private func allocateTTY() -> String {
        let used = Set(windows.flatMap { $0.tabs.map(\.tty) })
        return (0...).lazy.map { String(format: "/dev/ttys%03d", $0) }.first { !used.contains($0) }!
    }

    func openWindow(command: String) throws -> TerminalLocation {
        if permissionDenied { throw TerminalScriptingError.permissionDenied }
        openCalls += 1
        commands.append(command)
        onOpen?()
        if !running { running = true; instance = ProcessIdentity(pid: instance.pid + 1, startMicroseconds: instance.startMicroseconds + 1) }
        let tty = allocateTTY()
        var tab = Tab(tty: tty, pid: nil)
        if helperRuns, let ticket = command.split(separator: " ").last {
            let pid = nextPID; nextPID += 1
            let identity = ProcessIdentity(pid: pid, startMicroseconds: Int64(pid) * 7)
            if let request = try? LaunchHelper.prepare(ticketID: String(ticket), paths: paths, tty: tty, identity: identity) {
                processes[pid] = ProcessSnapshot(identity: identity, tty: tty, cwd: request.workingDirectory,
                                                 executablePath: request.executablePath)
                argv[pid] = request.argv
                tickets[pid] = (String(ticket), request.managerSessionID)
                tab.pid = pid
            }
        }
        let id = nextWindowID; nextWindowID += 1
        windows.insert(Window(id: id, tabs: [tab]), at: 0)
        if timeoutNextOpen { timeoutNextOpen = false; throw TerminalScriptingError.timeout }
        return TerminalLocation(windowID: id, tty: tty)
    }

    func tabs() throws -> [TerminalTab] {
        if permissionDenied { throw TerminalScriptingError.permissionDenied }
        guard running else { throw TerminalScriptingError.notRunning }
        return windows.flatMap { w in
            w.tabs.enumerated().map { i, t in
                TerminalTab(windowID: w.id, tabIndex: i + 1, tty: t.tty,
                            busy: t.pid.map { processes[$0] != nil } ?? false, selected: i == w.selected)
            }
        }
    }

    private func find(_ location: TerminalLocation) throws -> (Int, Int) {
        if permissionDenied { throw TerminalScriptingError.permissionDenied }
        guard running else { throw TerminalScriptingError.notRunning }
        guard let w = windows.firstIndex(where: { $0.id == location.windowID }),
              let t = windows[w].tabs.firstIndex(where: { $0.tty == location.tty }) else { throw TerminalScriptingError.notFound }
        return (w, t)
    }

    func focus(_ location: TerminalLocation) throws -> String {
        let (w, t) = try find(location)
        var window = windows.remove(at: w)
        window.selected = t
        windows.insert(window, at: 0)
        return window.tabs[t].tty
    }

    func setCustomTitle(_ title: String, at location: TerminalLocation) throws -> String {
        let (w, t) = try find(location)
        windows[w].tabs[t].title = title
        return title
    }

    func closeWindow(_ location: TerminalLocation) throws {
        let (w, _) = try find(location)
        guard windows[w].tabs.count == 1 else { throw TerminalScriptingError.otherTabs }
        closeCalls += 1
        userClosesWindow(location.windowID)
    }

    func snapshot(pid: Int32) -> ProcessSnapshot? { processes[pid] }
    func terminalInstance() -> ProcessIdentity? { running ? instance : nil }
    func arguments(pid: Int32) -> [String]? { processes[pid] == nil ? nil : argv[pid] }
    func openFiles(pid: Int32) -> [String] { processes[pid] == nil ? [] : openFileMap[pid] ?? [] }
    func userProcesses() -> [Int32] { Array(processes.keys) }
    func children(pid: Int32) -> [Int32] { (childMap[pid] ?? []).filter { processes[$0] != nil } }

    /// 同一 PID exec 为新映像（如 claude-guard → sandbox-exec → claude）。
    func exec(_ pid: Int32, image: String) {
        let p = processes[pid]!
        processes[pid] = ProcessSnapshot(identity: p.identity, tty: p.tty, cwd: p.cwd, executablePath: image)
    }
    /// 启动器结束：helper 写退出回报（监管模式）。
    func launcherExits(_ pid: Int32, code: Int32) {
        let identity = processes[pid]?.identity
        processes[pid] = nil
        let (ticket, session) = tickets[pid]!
        let tty = windows.flatMap(\.tabs).first { $0.pid == pid }?.tty
        try! LaunchReport(ticketID: ticket, managerSessionID: session, phase: .exited, process: identity, tty: tty,
                          error: nil, exitCode: code).write(paths: paths)
    }
    /// 不属于 TermHarbor 的外部进程。
    func addExternalProcess(_ pid: Int32, argv args: [String], openFiles files: [String] = []) {
        processes[pid] = ProcessSnapshot(identity: ProcessIdentity(pid: pid, startMicroseconds: 3), tty: nil, cwd: "/")
        argv[pid] = args
        openFileMap[pid] = files
    }

    // 外部事件
    func userClosesWindow(_ id: Int) {
        guard let w = windows.firstIndex(where: { $0.id == id }) else { return }
        for tab in windows[w].tabs { if let pid = tab.pid { processes[pid] = nil } }
        windows.remove(at: w)
    }
    func exitProcess(_ pid: Int32) { processes[pid] = nil }
    func chdir(_ pid: Int32, _ path: String) {
        let p = processes[pid]!
        processes[pid] = ProcessSnapshot(identity: p.identity, tty: p.tty, cwd: path)
    }
    @discardableResult
    func userOpensWindow() -> TerminalLocation {
        running = true
        let tty = allocateTTY(), id = nextWindowID
        nextWindowID += 1
        windows.insert(Window(id: id, tabs: [Tab(tty: tty, pid: nil)]), at: 0)
        return TerminalLocation(windowID: id, tty: tty)
    }
    func userAddsTab(to id: Int) {
        let tty = allocateTTY()
        windows[windows.firstIndex { $0.id == id }!].tabs.append(Tab(tty: tty, pid: nil))
    }
    func restartTerminal() {
        for w in windows { userClosesWindow(w.id) }
        running = true
        instance = ProcessIdentity(pid: instance.pid + 100, startMicroseconds: instance.startMicroseconds + 100)
        nextWindowID = 1   // 窗口 ID 从头编号：旧绑定必须作废
    }
}

final class TerminalFixture: @unchecked Sendable {
    let base: Fixture
    let paths: TerminalPaths
    let world: FakeWorld
    let roots: AgentDataRoots
    let guardDir: URL
    var clock = Date()
    private(set) var manager: TerminalSessionManager!

    init(persist: Bool = false) throws {
        base = try Fixture()
        paths = TerminalPaths(root: base.root.appendingPathComponent("data dir it's"))
        world = FakeWorld(paths: paths)
        roots = AgentDataRoots(claudeProjects: base.root.appendingPathComponent("agent data/claude projects"),
                               codexSessions: base.root.appendingPathComponent("agent data/codex sessions"))
        guardDir = base.root.appendingPathComponent("guard sessions")
        try makeManager(persist: persist)
    }

    func makeManager(persist: Bool) throws {
        let executor = TerminalLaunchExecutor(paths: paths, helperPath: "/opt/term harbor/termharbor-launch",
                                              scripting: world, inspector: world)
        let registry = persist ? try SessionRegistry(persistingTo: paths.sessions) : SessionRegistry()
        let locator = NativeSessionLocator(roots: roots, inspector: world)
        let coordinator = LaunchCoordinator(store: base.store, executor: executor,
                                            environment: LaunchEnvironment(homeDirectory: base.home),
                                            registry: registry)
        manager = TerminalSessionManager(coordinator: coordinator, paths: paths, scripting: world, inspector: world,
                                         locator: locator, guardRegistry: GuardRegistry(directory: guardDir),
                                         now: { [unowned self] in clock })
    }

    func session(_ id: UUID) -> ManagedSession { manager.registry.session(id: id)! }
}

@Test func fifteenSessionsKeepIdentityAcrossSwitchRenameAndDuplicateClicks() throws {
    let t = try TerminalFixture()
    let a = try t.base.store.create(ProfileDraft(name: "同名配置", cli: .codex, entry: "codex"))
    let b = try t.base.store.create(ProfileDraft(name: "同名配置", cli: .codex, entry: "codex"))
    let c = try t.base.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: t.base.guardPath))
    let profiles = [a, b, c]

    var ids: [UUID] = []
    let firstClick = UUID()
    for i in 0..<15 {
        ids.append(try t.manager.createSession(profileID: profiles[i % 3].id, clickID: i == 0 ? firstClick : UUID()).id)
    }
    #expect(t.world.openCalls == 15)
    // 同一点击重复送达：返回原会话，不再调用 Terminal。
    #expect(try t.manager.createSession(profileID: a.id, clickID: firstClick).id == ids[0])
    #expect(t.world.openCalls == 15)
    // 打开窗口期间再次点击同一配置：拒绝并发新建。
    var reentrant: Error?
    t.world.onOpen = { do { _ = try t.manager.createSession(profileID: a.id, clickID: UUID()) } catch { reentrant = error } }
    ids.append(try t.manager.createSession(profileID: a.id, clickID: UUID()).id)
    t.world.onOpen = nil
    #expect(reentrant as? LaunchError == .launchInProgress(a.id))
    #expect(t.world.openCalls == 16)

    t.manager.refresh()
    let sessions = ids.map(t.session)
    #expect(sessions.allSatisfy { $0.status == .running && $0.terminalState == .open })
    #expect(Set(sessions.compactMap { $0.terminal?.location }).count == 16)
    #expect(Set(sessions.compactMap { $0.process }).count == 16)
    #expect(sessions.allSatisfy { $0.launchDirectory == t.base.home && $0.actualDirectory == t.base.home })
    #expect(t.manager.sessions(profileID: a.id).count == 6 && t.manager.sessions(profileID: b.id).count == 5
            && t.manager.sessions(profileID: c.id).count == 5)
    for s in sessions where s.cli == .claudeCode {
        #expect(t.world.argv[s.process!.pid] == [t.base.guardPath, "--session-id", s.nativeSessionID!.value])
    }

    for id in ids { #expect(try t.manager.rename(sessionID: id, to: "  同名会话 ").titleSynced) }
    #expect(throws: LaunchError.self) { try t.manager.rename(sessionID: ids[0], to: "a\nb") }
    for id in ids.shuffled() {
        try t.manager.focus(sessionID: id)
        #expect(t.world.windows[0].id == t.session(id).terminal?.location.windowID)
    }
    #expect(ids.map(t.session).allSatisfy { $0.displayName == "同名会话" })
}

@Test func closeExitManualCloseTTYReuseAndPermissionDenialAreHandledSafely() throws {
    let t = try TerminalFixture()
    let p = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))
    let ids = try (0..<5).map { _ in try t.manager.createSession(profileID: p.id, clickID: UUID()).id }
    t.manager.refresh()
    let s = ids.map(t.session)

    // 运行中：未确认拒绝关闭；确认后关闭（不发送信号，由 Terminal 处理）。
    #expect(throws: LaunchError.processStillRunning(ids[0])) { try t.manager.close(sessionID: ids[0]) }
    #expect(t.world.closeCalls == 0)
    #expect(try t.manager.close(sessionID: ids[0], confirmRunning: true) == .closed)
    #expect(t.session(ids[0]).status == .exited && t.session(ids[0]).terminalState == .closed)

    // CLI 退出但窗口还在：已退出 ≠ 已关闭；cwd 标记为可能过时。
    t.world.exitProcess(s[1].process!.pid)
    t.manager.refresh()
    #expect(t.session(ids[1]).status == .exited && t.session(ids[1]).terminalState == .open)
    #expect(t.session(ids[1]).directorySource == .stale)
    try t.manager.focus(sessionID: ids[1])
    #expect(try t.manager.close(sessionID: ids[1]) == .closed)

    // 用户手动关窗。
    t.world.userClosesWindow(s[2].terminal!.location.windowID)
    t.manager.refresh()
    #expect(t.session(ids[2]).status == .exited && t.session(ids[2]).terminalState == .closed)
    #expect(throws: LaunchError.terminalNotAvailable(ids[2])) { try t.manager.focus(sessionID: ids[2]) }

    // TTY 复用：用户新开的窗口拿到旧 TTY，不会被归属给旧会话。
    let foreign = t.world.userOpensWindow()
    #expect([s[0], s[1], s[2]].contains { $0.terminal!.location.tty == foreign.tty })
    t.manager.refresh()
    #expect([ids[0], ids[1], ids[2]].allSatisfy { t.session($0).terminalState == .closed })
    #expect(t.manager.registry.all().count == 5)

    // 窗口被用户加了标签：拒绝整窗关闭。
    t.world.userAddsTab(to: s[3].terminal!.location.windowID)
    #expect(throws: LaunchError.windowHasOtherTabs(ids[3])) { try t.manager.close(sessionID: ids[3], confirmRunning: true) }

    // 权限被撤回：状态保持、Terminal 状态记为未知，切换与关闭都拒绝，不调用关闭。
    t.world.permissionDenied = true
    let closesBefore = t.world.closeCalls
    t.manager.refresh()
    #expect(t.session(ids[4]).status == .running && t.session(ids[4]).terminalState == .unknown)
    #expect(throws: LaunchError.terminal(.permissionDenied)) { try t.manager.focus(sessionID: ids[4]) }
    #expect(throws: LaunchError.terminal(.permissionDenied)) { try t.manager.close(sessionID: ids[4], confirmRunning: true) }
    #expect(throws: LaunchError.executorFailed(TerminalScriptingError.permissionDenied.errorDescription!)) {
        try t.manager.createSession(profileID: p.id, clickID: UUID())
    }
    #expect(t.world.closeCalls == closesBefore)
    #expect(try FileManager.default.contentsOfDirectory(atPath: t.paths.tickets.path).isEmpty)  // 失败的票据已撤销
    t.world.permissionDenied = false

    // Terminal 重启：窗口 ID 从 1 重新编号，旧绑定一律作废，不误切到新窗口。
    t.world.restartTerminal()
    let newWindow = t.world.userOpensWindow()
    #expect(newWindow.windowID == 1)
    t.manager.refresh()
    #expect(ids.allSatisfy { t.session($0).terminalState == .closed })
    #expect(t.session(ids[4]).status == .exited)
    #expect(throws: LaunchError.terminalNotAvailable(ids[4])) { try t.manager.focus(sessionID: ids[4]) }
    try t.manager.forget(sessionID: ids[4])
    #expect(t.manager.registry.session(id: ids[4]) == nil)
}

@Test func managerRestartRebindsOnlyConfirmedSessionsAndTracksCwd() throws {
    let t = try TerminalFixture(persist: true)
    let p = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))
    let project = try t.base.directory("项目 it's $(x) ;")
    let ids = try (0..<4).map { _ in try t.manager.createSession(profileID: p.id, clickID: UUID()).id }
    t.manager.refresh()
    let s = ids.map(t.session)
    #expect(s.allSatisfy { $0.directorySource == .observed })

    t.world.chdir(s[0].process!.pid, project)                    // 启动器/CLI 自行切换目录
    t.world.exitProcess(s[1].process!.pid)                       // CLI 退出
    let reused = s[2].process!.pid                               // PID 被系统复用给其他进程
    t.world.processes[reused] = ProcessSnapshot(identity: ProcessIdentity(pid: reused, startMicroseconds: 1),
                                                tty: s[2].terminal!.location.tty, cwd: "/")
    // 管理器重启：从文件读回，再逐一核实。
    try t.makeManager(persist: true)
    t.manager.refresh()
    #expect(t.session(ids[0]).status == .running && t.session(ids[0]).actualDirectory == project)
    #expect(t.session(ids[0]).launchDirectory == t.base.home && t.session(ids[0]).terminal == s[0].terminal)
    #expect(t.session(ids[1]).status == .exited && t.session(ids[1]).terminalState == .open)
    #expect(t.session(ids[2]).status == .exited && t.session(ids[2]).actualDirectory == t.base.home)
    #expect(t.session(ids[3]).status == .running)

    // 启动结果未知（Apple Event 超时）：标记未知、不重试；之后由 helper 回报的 TTY 唯一确认后才绑定。
    t.world.timeoutNextOpen = true
    let click = UUID()
    #expect(throws: LaunchError.launchUncertain("Terminal timed out")) { try t.manager.createSession(profileID: p.id, clickID: click) }
    #expect(throws: Never.self) { try t.manager.createSession(profileID: p.id, clickID: click) }   // 同一点击不重发
    let opens = t.world.openCalls
    let pending = t.manager.registry.all().last!
    #expect(pending.terminal == nil && pending.terminalState == .unknown)
    t.manager.refresh()
    #expect(t.session(pending.id).status == .running && t.session(pending.id).terminal != nil)
    #expect(t.world.openCalls == opens)

    // helper 一直没运行：超过时限后撤销票据，标记失败；之后 helper 即使运行也领不到票据。
    t.world.helperRuns = false
    let silent = try t.manager.createSession(profileID: p.id, clickID: UUID())
    t.manager.refresh()
    #expect(t.session(silent.id).status == .dispatched)
    t.clock = t.clock.addingTimeInterval(LaunchTicket.maxAge + 5)
    t.manager.refresh()
    #expect(t.session(silent.id).status == .failed("The helper did not claim the launch ticket in time; it was revoked"))
    #expect(throws: HelperError.self) {
        try LaunchHelper.prepare(ticketID: silent.ticketID!, paths: t.paths, tty: nil, identity: nil)
    }
}

/// 定位 SwiftPM 构建出的 helper（测试目标依赖它，构建时一并生成）。
func builtHelper() throws -> String {
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let enumerator = FileManager.default.enumerator(at: packageRoot.appendingPathComponent(".build"),
                                                    includingPropertiesForKeys: [.contentModificationDateKey])
    var best: (String, Date)?
    while let url = enumerator?.nextObject() as? URL {
        guard url.lastPathComponent == "termharbor-launch", FileManager.default.isExecutableFile(atPath: url.path),
              !url.hasDirectoryPath else { continue }
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if best == nil || date > best!.1 { best = (url.path, date) }
    }
    return try #require(best?.0, "找不到构建出的 termharbor-launch")
}

@Test func realHelperShellQuotingAndProcessInspectorHandleSpecialCharacters() throws {
    let f = try Fixture()
    let weird = try f.directory("工作 目录 it's \"q\" $HOME; `x` & |")
    let paths = TerminalPaths(root: URL(fileURLWithPath: try f.directory("root it's $x ;")))
    let output = f.root.appendingPathComponent("out.txt").path
    // 替身 CLI：写出自身 PID、参数与目录。路径同样含特殊字符。
    let agent = weird + "/agent 'a' $b.sh"
    FileManager.default.createFile(atPath: agent, contents: Data("""
    #!/bin/sh
    { echo "$$"; pwd; for a in "$@"; do printf '[%s]\\n' "$a"; done; } > "\(output)"
    """.utf8), attributes: [.posixPermissions: 0o755])
    let args = ["--flag", "a b", "it's", "$HOME", "; rm -rf /tmp/nothing", "`id`", "中文", ""]
    func request(cwd: String) -> LaunchRequest {
        let profile = LaunchProfile(id: UUID(), name: "替身", cli: .codex, entry: agent)
        return LaunchRequest(requestID: UUID(), managerSessionID: UUID(), profileID: profile.id, cli: .codex,
                             entry: agent, executablePath: agent, arguments: args, nativeSessionID: nil,
                             workingDirectory: cwd, profileSnapshot: profile)
    }
    func runHelper(_ arguments: [String]) throws -> (Int32, Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: try builtHelper())
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return (p.processIdentifier, p.terminationStatus)
    }

    // do script 的命令文本经过真实 shell（sh 与 zsh）解析后，参数与预期完全一致。
    let echoArgs = f.root.appendingPathComponent("echo args it's").path
    FileManager.default.createFile(atPath: echoArgs, contents: Data("#!/bin/sh\nfor a in \"$@\"; do printf '[%s]\\n' \"$a\"; done\n".utf8),
                                   attributes: [.posixPermissions: 0o755])
    let ticket = LaunchTicket.newID()
    let command = try DoScriptCommand.make(helperPath: echoArgs, root: paths.root.path, ticketID: ticket)
    for shell in ["/bin/sh", "/bin/zsh"] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = shell == "/bin/zsh" ? ["-f", "-c", command] : ["-c", command]
        p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        let lines = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines == ["[--root]", "[\(paths.root.path)]", "[\(ticket)]"])
    }
    #expect(throws: HelperError.self) { try DoScriptCommand.make(helperPath: echoArgs + "\nrm", root: paths.root.path, ticketID: ticket) }
    #expect(throws: HelperError.self) { try DoScriptCommand.make(helperPath: echoArgs, root: paths.root.path, ticketID: "x; rm -rf ~") }

    // 真实 helper：领取票据 → chdir → spawn 启动器并等待；回报启动器（子进程）身份与退出码。
    let req = request(cwd: weird)
    try LaunchTicket.write(req, id: ticket, paths: paths)
    let (pid, status) = try runHelper(["--root", paths.root.path, ticket])
    #expect(status == 0)
    let lines = try String(contentsOfFile: output, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    #expect(lines.first != String(pid))   // 启动器是 helper 的子进程
    #expect(lines.dropFirst().first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            == URL(fileURLWithPath: weird).resolvingSymlinksInPath().path)
    #expect(Array(lines.dropFirst(2).prefix(args.count)) == args.map { "[\($0)]" })
    let report = try #require(LaunchReport.read(ticket, paths: paths))
    #expect(report.phase == .exited && report.exitCode == 0 && report.helperPID == pid)
    #expect(report.process.map { String($0.pid) } == lines.first && report.managerSessionID == req.managerSessionID)
    let mode = try FileManager.default.attributesOfItem(atPath: LaunchReport.url(ticket, paths).path)[.posixPermissions] as? Int
    #expect(mode == 0o600)

    // 同一票据第二次、过期票据、目录失效、非法票据 ID：全部拒绝且不执行。
    try FileManager.default.removeItem(atPath: output)
    #expect(try runHelper(["--root", paths.root.path, ticket]).1 == 65)
    let old = LaunchTicket.newID()
    try LaunchTicket.write(req, id: old, paths: paths, now: Date().addingTimeInterval(-LaunchTicket.maxAge - 10))
    #expect(try runHelper(["--root", paths.root.path, old]).1 == 65)
    let gone = LaunchTicket.newID()
    try LaunchTicket.write(request(cwd: weird + "/missing"), id: gone, paths: paths)
    #expect(try runHelper(["--root", paths.root.path, gone]).1 == 65)
    #expect(LaunchReport.read(gone, paths: paths)?.phase == .failed)
    #expect(try runHelper(["--root", paths.root.path, "../../etc/passwd"]).1 == 65)
    #expect(!FileManager.default.fileExists(atPath: output))

    // 真实进程检查：PID + 启动时间稳定，cwd 正确，进程结束后返回 nil。
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["30"]
    sleeper.currentDirectoryURL = URL(fileURLWithPath: weird)
    try sleeper.run()
    let inspector = SystemProcessInspector()
    let first = try #require(inspector.snapshot(pid: sleeper.processIdentifier))
    #expect(inspector.snapshot(pid: sleeper.processIdentifier)?.identity == first.identity)
    #expect(first.cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            == URL(fileURLWithPath: weird).resolvingSymlinksInPath().path)
    #expect(first.tty == nil)
    sleeper.terminate(); sleeper.waitUntilExit()
    #expect(inspector.snapshot(pid: sleeper.processIdentifier) == nil)
    #expect(inspector.snapshot(pid: 1) == nil)   // 其他用户（launchd）的进程不读取
}

// MARK: - 独立调试审计（INDEPENDENT_DEBUG_AUDIT.md）回归

/// TH-06：启动器名称与 CLI 同名（如 codex）不能当作“见到 CLI 本体”；只认实际观察到的进程映像。
@Test func launcherNamedLikeCLIIsNotTakenAsCLIImage() throws {
    let t = try TerminalFixture()
    let p = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))
    let s = try t.manager.createSession(profileID: p.id, clickID: UUID())
    let pid = t.world.windows[0].tabs[0].pid!
    t.world.exec(pid, image: "/bin/sh")          // 同名包装脚本：映像是 sh
    t.world.launcherExits(pid, code: 3)
    t.manager.refresh()
    #expect(t.session(s.id).evidence.cliObserved == false)
    #expect(t.session(s.id).status == .failed("The launcher exited before the CLI started (exit code 3)"))
}

/// 启动脚本以子进程运行 CLI 时，工作路径取 CLI 本体的 cwd（CLI 内 /cd 只改变 CLI 进程），不取启动脚本的 cwd。
@Test func cwdIsTakenFromCLIChildNotLauncherScript() throws {
    let t = try TerminalFixture()
    let p = try t.base.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: "claude"))
    let project = try t.base.directory("项目")
    let s = try t.manager.createSession(profileID: p.id, clickID: UUID())
    let pid = t.world.windows[0].tabs[0].pid!
    t.world.exec(pid, image: "/bin/zsh")         // 启动脚本留在家目录
    let child: Int32 = 5000
    let tty = t.world.windows[0].tabs[0].tty
    t.world.processes[child] = ProcessSnapshot(identity: ProcessIdentity(pid: child, startMicroseconds: 9), tty: tty,
                                               cwd: project, executablePath: "/opt/bin/claude")
    t.world.childMap[pid] = [child]
    t.manager.refresh()
    #expect(t.session(s.id).evidence.cliObserved == true)
    #expect(t.session(s.id).actualDirectory == project)
}

/// TH-05：启动中途中断（票据已领取但没有回报）超过时限后不再停在 dispatched。
@Test func interruptedLaunchBecomesUnknownAfterTimeout() throws {
    let t = try TerminalFixture()
    let p = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))
    let s = try t.manager.createSession(profileID: p.id, clickID: UUID())
    try? FileManager.default.removeItem(at: t.paths.reports)
    t.clock = Date().addingTimeInterval(LaunchTicket.maxAge + 10)
    t.manager.refresh()
    #expect(t.session(s.id).status == .unknown("Launch did not finish: no helper report within the time limit"))
}

/// TH-04：写盘失败时内存不变，故障解除后原样重试能写入；TH-09：只有观察时间变化时不重写文件。
@Test func registryKeepsMemoryAndFileConsistentAndSkipsTimestampOnlyWrites() throws {
    let base = try Fixture()
    let dir = base.root.appendingPathComponent("registry")
    let url = dir.appendingPathComponent("sessions.json")
    let registry = try SessionRegistry(persistingTo: url)
    let profile = LaunchProfile(id: UUID(), name: "C", cli: .codex, entry: "codex")
    let s = ManagedSession(id: UUID(), requestID: UUID(), profileSnapshot: profile, nativeSessionID: nil,
                           launchDirectory: base.home, status: .running)
    try registry.insert(s)

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    #expect(throws: (any Error).self) { try registry.markExited(sessionID: s.id) }
    #expect(registry.session(id: s.id)?.status == .running)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    try registry.markExited(sessionID: s.id)
    #expect(try SessionRegistry(persistingTo: url).session(id: s.id)?.status == .exited)

    try registry.updateActualDirectory(sessionID: s.id, to: base.home)
    let written = try Data(contentsOf: url)
    try registry.updateActualDirectory(sessionID: s.id, to: base.home)
    #expect(try Data(contentsOf: url) == written)
    #expect(registry.session(id: s.id)?.directoryObservedAt != nil)
}
