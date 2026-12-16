import Darwin
import Foundation
import Testing
@testable import TermHarborCore

/// Step 3：真实 CLI 接入的底层逻辑。前两项用替身 Terminal / 进程表；第三项使用真实 helper、
/// 真实进程信息与 sandbox-exec，但只运行 /bin/sh、/bin/sleep 等本机程序，不启动任何 Agent，不访问网络。

private func writeGuardRecord(_ dir: URL, _ identity: ProcessIdentity, startOverride: String? = nil) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let seconds = identity.startMicroseconds / 1_000_000, micros = identity.startMicroseconds % 1_000_000
    let start = startOverride ?? "\(seconds).\(String(format: "%06d", micros))"
    let json = #"{"pid": \#(identity.pid), "kind": "cli", "start": "\#(start)", "identity_version": 2, "uid": \#(getuid())}"#
    try Data(json.utf8).write(to: dir.appendingPathComponent("\(identity.pid).json"))
}

@Test func guardChainEvidenceAndLauncherFailuresAreReportedWithoutFallback() throws {
    let t = try TerminalFixture()
    let claude = try t.base.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: t.base.guardPath))
    let codex = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))

    // 正常链：guard（sh）→ 登记 → exec sandbox-exec → exec claude，PID 不变。
    let ok = try t.manager.createSession(profileID: claude.id, clickID: UUID())
    t.manager.refresh()
    var s = t.session(ok.id)
    let pid = s.process!.pid
    #expect(s.status == .running && s.evidence.helperStarted && !s.evidence.cliObserved)
    #expect(s.evidence.guardRegistered == nil && s.evidence.sandbox == .none)
    #expect(t.world.argv[pid] == [t.base.guardPath, "--session-id", s.nativeSessionID!.value])
    #expect(s.nativeSessionEvidence == .assigned)
    try writeGuardRecord(t.guardDir, s.process!)
    t.manager.refresh()
    #expect(t.session(ok.id).evidence.guardRegistered == true && t.session(ok.id).evidence.sandbox == .none)
    t.world.exec(pid, image: "/usr/bin/sandbox-exec")
    t.manager.refresh()
    #expect(!t.session(ok.id).evidence.cliObserved)
    t.world.exec(pid, image: "/opt/homebrew/Caskroom/claude-code/2.1.323/claude")
    t.manager.refresh()
    s = t.session(ok.id)
    #expect(s.evidence.cliObserved && s.evidence.sandbox == .inferredFromGuardChain && s.status == .running)

    // guard 在 CLI 启动前失败（出口检查 69）：标记失败并给出原因，不重试、不改用 claude。
    let opens = t.world.openCalls
    let blocked = try t.manager.createSession(profileID: claude.id, clickID: UUID())
    t.manager.refresh()
    t.world.launcherExits(t.session(blocked.id).process!.pid, code: 69)
    t.manager.refresh()
    #expect(t.session(blocked.id).status == .failed("The launcher exited before the CLI started (exit code 69): egress check failed"))
    #expect(t.world.openCalls == opens + 1 && t.manager.registry.all().count == 2)
    // 回归：启动失败后窗口被关闭，窗口状态仍要更新（此前停留在“打开”）。
    t.world.userClosesWindow(t.session(blocked.id).terminal!.location.windowID)
    t.manager.refresh()
    #expect(t.session(blocked.id).terminalState == .closed)
    #expect(t.world.commands.allSatisfy { !$0.contains("claude ") && $0.hasPrefix("'/opt/term harbor/termharbor-launch' --root ") })

    // 登记的启动时间不一致（或根本未经 guard）：不认作出口检查通过，也不推断沙箱。
    let mismatch = try t.manager.createSession(profileID: claude.id, clickID: UUID())
    t.manager.refresh()
    let mpid = t.session(mismatch.id).process!.pid
    try writeGuardRecord(t.guardDir, t.session(mismatch.id).process!, startOverride: "1.000000")
    t.world.exec(mpid, image: "/opt/homebrew/Caskroom/claude-code/2.1.323/claude")
    t.manager.refresh()
    #expect(t.session(mismatch.id).evidence.guardRegistered == false && t.session(mismatch.id).evidence.sandbox == .none)

    // Codex：只用配置的入口，不追加 --cd / --profile；CLI 已启动后的非零退出算“已退出”，保留退出码。
    let cx = try t.manager.createSession(profileID: codex.id, clickID: UUID())
    t.manager.refresh()
    let cpid = t.session(cx.id).process!.pid
    #expect(t.world.argv[cpid] == ["codex"] + CodexTitle.launchArguments)
    t.world.exec(cpid, image: "/opt/homebrew/bin/codex")
    t.manager.refresh()
    #expect(t.session(cx.id).evidence.cliObserved && t.session(cx.id).evidence.guardRegistered == nil)
    t.world.launcherExits(cpid, code: 1)
    t.manager.refresh()
    #expect(t.session(cx.id).status == .exited && t.session(cx.id).evidence.exitCode == 1)

    // 命令名：管理器不解析，请求携带命令名，交给 helper 在终端页的登录环境中查找。
    let bare = try t.base.store.create(ProfileDraft(name: "預設 Claude", cli: .claudeCode, entry: "claude"))
    let b0 = try t.manager.createSession(profileID: bare.id, clickID: UUID())
    t.manager.refresh()
    let bpid = t.session(b0.id).process!.pid
    #expect(t.world.argv[bpid] == ["claude", "--session-id", b0.nativeSessionID!.value])
    // CLI 本体只按实际观察到的映像确认（TH-06）：helper 按 PATH 找到并 exec 后才算。
    #expect(!t.session(b0.id).evidence.cliObserved)
    t.world.exec(bpid, image: "/opt/homebrew/bin/claude")
    t.manager.refresh()
    #expect(t.session(b0.id).evidence.cliObserved && t.session(b0.id).status == .running)

    #expect(TerminalSessionManager.isCLIImage("/x/grok-1.0.92-macos-aarch64", cli: .grok))
    #expect(!TerminalSessionManager.isCLIImage("/x/claude-guard", cli: .claudeCode))

    // 回归：启动脚本以子进程运行 CLI（不 exec）时，也能确认 CLI 已启动；其后的非零退出不算启动失败。
    let wrapped = try t.base.store.create(ProfileDraft(name: "包装脚本", cli: .codex, entry: t.base.guardPath))
    let w = try t.manager.createSession(profileID: wrapped.id, clickID: UUID())
    t.manager.refresh()
    let wpid = t.session(w.id).process!.pid
    #expect(!t.session(w.id).evidence.cliObserved)
    t.world.addExternalProcess(8000, argv: ["codex"])
    t.world.exec(8000, image: "/opt/homebrew/Caskroom/codex/0.171.0/bin/codex")
    t.world.childMap[wpid] = [8000]
    t.manager.refresh()
    #expect(t.session(w.id).evidence.cliObserved)
    t.world.launcherExits(wpid, code: 2)
    t.manager.refresh()
    #expect(t.session(w.id).status == .exited)

}

@Test func nativeSessionBindingResumePrechecksAndDuplicateProtection() throws {
    let t = try TerminalFixture()
    let fm = FileManager.default
    let codex = try t.base.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))
    let claude = try t.base.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: t.base.guardPath))
    let day = t.roots.codexSessions.appendingPathComponent("2026/11/26")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    func rollout(_ id: NativeSessionID) throws -> String {
        let path = day.appendingPathComponent("rollout-2026-11-26T22-00-00-\(id.value).jsonl").path
        fm.createFile(atPath: path, contents: Data())
        return path
    }

    // Codex 新建：进程打开了唯一的 rollout 文件 → 绑定原生 ID。
    let a = try t.manager.createSession(profileID: codex.id, clickID: UUID())
    t.manager.refresh()
    let apid = t.session(a.id).process!.pid
    #expect(t.session(a.id).nativeSessionID == nil && t.session(a.id).nativeSessionEvidence == .none)
    let codexID = NativeSessionID(UUID())
    t.world.openFileMap[apid] = [try rollout(codexID), "/dev/null"]
    t.manager.refresh()
    #expect(t.session(a.id).nativeSessionID == codexID && t.session(a.id).nativeSessionEvidence == .openByProcess)

    // 同时打开两个 rollout：无法唯一确定，保持未知。
    let b = try t.manager.createSession(profileID: codex.id, clickID: UUID())
    t.manager.refresh()
    t.world.openFileMap[t.session(b.id).process!.pid] = [try rollout(NativeSessionID(UUID())), try rollout(NativeSessionID(UUID()))]
    t.manager.refresh()
    #expect(t.session(b.id).nativeSessionID == nil)

    // Claude：预先指定的 ID，见到会话记录文件后升级证据。
    let c = try t.manager.createSession(profileID: claude.id, clickID: UUID())
    let claudeID = c.nativeSessionID!
    let project = t.roots.claudeProjects.appendingPathComponent("-Users-test")
    try fm.createDirectory(at: project, withIntermediateDirectories: true)
    fm.createFile(atPath: project.appendingPathComponent(claudeID.value + ".jsonl").path, contents: Data())
    t.manager.refresh()
    #expect(t.session(c.id).nativeSessionEvidence == .recordFound)

    // 实际 cwd 随进程更新；进程退出后保留最后观察到的目录。
    let work = try t.base.directory("proj it's $x")
    t.world.chdir(apid, work)
    t.manager.refresh()
    t.world.launcherExits(apid, code: 0)
    t.manager.refresh()
    #expect(t.session(a.id).status == .exited && t.session(a.id).actualDirectory == work)
}

@Test func realSupervisorSignalsProcessInfoAndSandboxFailClosed() throws {
    let f = try Fixture()
    let paths = TerminalPaths(root: URL(fileURLWithPath: try f.directory("root dir")))
    let helper = try builtHelper()
    func ticketFor(_ executable: String, _ arguments: [String]) throws -> String {
        let profile = LaunchProfile(id: UUID(), name: "替身", cli: .claudeCode, entry: executable)
        let request = LaunchRequest(requestID: UUID(), managerSessionID: UUID(), profileID: profile.id, cli: .claudeCode,
                                    entry: executable, executablePath: executable, arguments: arguments, nativeSessionID: nil,
                                    workingDirectory: f.home, profileSnapshot: profile)
        let id = LaunchTicket.newID()
        try LaunchTicket.write(request, id: id, paths: paths)
        return id
    }
    func start(_ ticket: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helper)
        p.arguments = ["--root", paths.root.path, ticket]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        return p
    }

    // 启动器以 69 退出（模拟 guard 出口检查失败）：helper 原样回报并以 69 退出。
    let guardStub = f.root.appendingPathComponent("claude-guard").path
    FileManager.default.createFile(atPath: guardStub, contents: Data("#!/bin/sh\necho blocked >&2\nexit 69\n".utf8),
                                   attributes: [.posixPermissions: 0o755])
    let failing = try ticketFor(guardStub, ["--session-id", UUID().uuidString.lowercased()])
    let p1 = try start(failing)
    p1.waitUntilExit()
    #expect(p1.terminationStatus == 69)
    let r1 = try #require(LaunchReport.read(failing, paths: paths))
    #expect(r1.phase == .exited && r1.exitCode == 69 && r1.helperPID == p1.processIdentifier && r1.process?.pid != p1.processIdentifier)

    // 启动器留空：helper 按继承的 PATH（Terminal 登录环境）查找默认命令；找不到时以 127 失败，不改用其他命令。
    let pathDir = try f.directory("terminal path 目錄")
    let codexStub = pathDir + "/codex"
    let codexMarker = f.root.appendingPathComponent("codex ran").path
    FileManager.default.createFile(atPath: codexStub, contents: Data("#!/bin/sh\nprintf '%s|' \"$0\" \"$@\" > \"\(codexMarker)\"\n".utf8),
                                   attributes: [.posixPermissions: 0o755])
    func deferredTicket() throws -> String {
        let profile = LaunchProfile(id: UUID(), name: "預設 Codex", cli: .codex, entry: "")
        var request = LaunchRequest(requestID: UUID(), managerSessionID: UUID(), profileID: profile.id, cli: .codex,
                                    entry: "", executablePath: "", arguments: ["resume", "x y"], nativeSessionID: nil,
                                    workingDirectory: f.home, profileSnapshot: profile)
        request.commandName = "codex"
        let id = LaunchTicket.newID()
        try LaunchTicket.write(request, id: id, paths: paths)
        return id
    }
    func runDeferred(_ ticket: String, path: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helper)
        p.arguments = ["--root", paths.root.path, ticket]
        p.environment = ["PATH": path, "HOME": f.home]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }
    let found = try deferredTicket()
    #expect(try runDeferred(found, path: "relative:" + pathDir + ":/usr/bin") == 0)
    #expect(try String(contentsOfFile: codexMarker, encoding: .utf8) == "\(codexStub)|resume|x y|")
    #expect(LaunchReport.read(found, paths: paths)?.resolvedExecutable == codexStub)
    try FileManager.default.removeItem(atPath: codexMarker)
    let missing = try deferredTicket()
    #expect(try runDeferred(missing, path: "/usr/bin:/bin") == 127)
    #expect(LaunchReport.read(missing, paths: paths)?.phase == .failed && !FileManager.default.fileExists(atPath: codexMarker))

    // 等待期间：helper 忽略 SIGINT；SIGTERM 转发给启动器，回报信号。
    let sleeper = try ticketFor("/bin/sleep", ["30"])
    let p2 = try start(sleeper)
    var report: LaunchReport?
    for _ in 0..<50 where report?.phase != .executing { Thread.sleep(forTimeInterval: 0.1); report = LaunchReport.read(sleeper, paths: paths) }
    let child = try #require(report?.process)
    let inspector = SystemProcessInspector()
    let snap = try #require(inspector.snapshot(pid: child.pid))
    #expect(snap.identity == child && snap.parentPID == p2.processIdentifier && snap.executablePath == "/bin/sleep")
    #expect(inspector.arguments(pid: child.pid) == ["/bin/sleep", "30"])
    #expect(inspector.children(pid: p2.processIdentifier) == [child.pid])
    kill(p2.processIdentifier, SIGINT)
    Thread.sleep(forTimeInterval: 0.3)
    #expect(p2.isRunning && inspector.snapshot(pid: child.pid) != nil)
    kill(p2.processIdentifier, SIGTERM)
    p2.waitUntilExit()
    #expect(p2.terminationStatus == 128 + SIGTERM)
    #expect(LaunchReport.read(sleeper, paths: paths)?.exitSignal == SIGTERM)
    #expect(inspector.snapshot(pid: child.pid) == nil)

    // 真实进程打开的 rollout 文件 → 发现 Codex 会话 ID；占用检查能找到该进程。
    let roots = AgentDataRoots(claudeProjects: f.root.appendingPathComponent("claude"),
                               codexSessions: f.root.appendingPathComponent("codex sessions"))
    let id = NativeSessionID(UUID())
    let dayDir = roots.codexSessions.appendingPathComponent("2026/11/26")
    try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
    let file = dayDir.appendingPathComponent("rollout-2026-11-26T22-00-00-\(id.value).jsonl").path
    FileManager.default.createFile(atPath: file, contents: Data())
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/bin/sh")
    holder.arguments = ["-c", "exec 3<\"$1\"; exec /bin/sleep 30", "sh", file]
    try holder.run()
    defer { holder.terminate(); holder.waitUntilExit() }
    var opened: [String] = []
    for _ in 0..<50 where !opened.contains(where: { $0.hasSuffix(id.value + ".jsonl") }) {
        Thread.sleep(forTimeInterval: 0.1); opened = inspector.openFiles(pid: holder.processIdentifier)
    }
    let locator = NativeSessionLocator(roots: roots, inspector: inspector)
    #expect(locator.discoverSession(cli: .codex, pid: holder.processIdentifier) == id)
    #expect(locator.recordExists(cli: .codex, id: id))

    // guard 登记的时间格式。
    #expect(GuardRegistry.microseconds("1795698525.072249") == 1_795_698_525_072_249)
    #expect(GuardRegistry.microseconds("12.5") == 12_500_000 && GuardRegistry.microseconds("1.1234567") == nil)

    // sandbox-exec 无法套用规则时 fail-closed：命令不执行。
    let bad = f.root.appendingPathComponent("bad profile.sb").path
    try "(version 1)\n(not a rule)\n".write(toFile: bad, atomically: true, encoding: .utf8)
    let marker = f.root.appendingPathComponent("ran").path
    let sb = Process()
    sb.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    sb.arguments = ["-f", bad, "/usr/bin/touch", marker]
    sb.standardError = FileHandle.nullDevice
    try sb.run(); sb.waitUntilExit()
    #expect(sb.terminationStatus != 0 && !FileManager.default.fileExists(atPath: marker))
}
