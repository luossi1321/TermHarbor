import Foundation
import Testing
@testable import TermHarborApp
@testable import TermHarborCore

/// Step 4：界面呈现逻辑（不启动窗口）。真实界面流程由 TermHarbor --ui-selftest 在真实 Terminal 下验证。
@Test func sessionPresentationNeverPassesLaunchDirectoryOffAsActualCwd() throws {
    let home = "/Users/test"
    let profile = LaunchProfile(id: UUID(), name: "Claude", cli: .claudeCode, entry: "/x/claude-guard")
    var s = ManagedSession(id: UUID(), requestID: UUID(), profileSnapshot: profile, nativeSessionID: nil,
                           launchDirectory: home, status: .dispatched)

    // 名称：用户命名优先，否则按序号；名称不参与身份。
    #expect(SessionPresentation.name(s, index: 1) == "終端頁 2")
    s.displayName = "同名會話"
    #expect(SessionPresentation.name(s, index: 1) == "同名會話")

    // cwd：未观察到实际目录时明确标出；进程结束后标为可能过时。
    #expect(SessionPresentation.directory(s, home: home) == "實際目錄未知 · 啟動於 ~")
    s.actualDirectory = home + "/專案 it's"
    s.directorySource = .observed
    #expect(SessionPresentation.directory(s, home: home) == "~/專案 it's")
    s.directorySource = .stale
    #expect(SessionPresentation.directory(s, home: home) == "~/專案 it's（可能已過時）")
    #expect(SessionPresentation.abbreviate("/Users/tester", home: home) == "/Users/tester")

    // 状态：只有证据齐全才写“已经 guard 与沙箱启动”。
    #expect(SessionPresentation.status(s).tone == .pending)
    s.status = .running
    #expect(SessionPresentation.status(s) == ("啟動器運行中", .pending))
    s.evidence.cliObserved = true
    #expect(SessionPresentation.status(s).text == "運行中")
    s.evidence.guardRegistered = true
    s.evidence.sandbox = .inferredFromGuardChain
    #expect(SessionPresentation.status(s).text == "運行中 · 已經 guard 與沙箱啟動")
    s.terminalState = .unknown
    #expect(SessionPresentation.status(s).text.hasSuffix("Terminal 狀態未知"))

    // 结束、失败（底层原因转为繁体）、可否关闭 / 移除。
    s.status = .exited
    s.terminalState = .open
    #expect(SessionPresentation.status(s) == ("CLI 已結束 · 視窗仍開著", .ended))
    #expect(SessionPresentation.canClose(s) && !SessionPresentation.canForget(s))
    s.terminalState = .closed
    #expect(SessionPresentation.canForget(s))
    s.status = .failed("The launcher exited before the CLI started (exit code 69): egress check failed")   // 核心只产生英文，界面按本地化表翻译
    #expect(SessionPresentation.status(s).text == "啟動失敗：啟動器在 CLI 啟動前退出（退出碼 69）：出口檢查未通過")
    s.status = .unknown("The process exists")
    #expect(!SessionPresentation.canForget(s))

    // 配置被删除或改 CLI 类型：窗口不再新建。
    #expect(SessionPresentation.profileProblem(snapshot: profile, current: profile) == nil)
    #expect(SessionPresentation.profileProblem(snapshot: profile, current: nil) != nil)
    let changed = LaunchProfile(id: profile.id, name: "Claude", cli: .codex, entry: "codex")
    #expect(SessionPresentation.profileProblem(snapshot: profile, current: changed)?.contains("Codex") == true)
    let renamed = LaunchProfile(id: profile.id, name: "改名", cli: .claudeCode, entry: "/y/claude-guard")
    #expect(SessionPresentation.profileProblem(snapshot: profile, current: renamed) == nil)

    // 单行列表的简短状态：运行中不显示。
    var badge = ManagedSession(id: UUID(), requestID: UUID(), profileSnapshot: profile, nativeSessionID: nil,
                               launchDirectory: home, status: .running)
    #expect(SessionPresentation.badge(badge) == "")
    badge.status = .exited
    #expect(SessionPresentation.badge(badge) == "已結束")
}

// MARK: - 独立调试审计（INDEPENDENT_DEBUG_AUDIT.md）回归

/// TH-01：测试模式只接受已指定、非正式、尚不存在或为空的数据目录。
@Test func testModesRefuseMissingOrNonEmptyDataRoot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TermHarbor root \(UUID().uuidString)")
    #expect(AppDelegate.testDataRootProblem(nil) != nil)
    #expect(AppDelegate.testDataRootProblem(TerminalPaths.default().root) != nil)
    #expect(AppDelegate.testDataRootProblem(root) == nil)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #expect(AppDelegate.testDataRootProblem(root) == nil)
    FileManager.default.createFile(atPath: root.appendingPathComponent("profiles.json").path, contents: Data("[]".utf8))
    #expect(AppDelegate.testDataRootProblem(root) != nil)
}

/// TH-02 / TH-03：同一数据目录只允许一个 TermHarbor 写入。
@Test func secondInstanceCannotLockTheSameDataRoot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TermHarbor lock \(UUID().uuidString)")
    let first = try AppController.lockDataRoot(root)
    defer { close(first) }
    #expect(throws: AppController.DataRootInUse.self) { _ = try AppController.lockDataRoot(root) }
}

/// TH-14：复制 80 字名称时，默认副本名仍可保存。
@Test func defaultCopyNameStaysWithinTheNameLimit() throws {
    let name = String(repeating: "漢", count: ProfileDraft.maxNameLength)
    let copy = ProfileDraft.copyName(of: name)
    #expect(copy.count == ProfileDraft.maxNameLength && copy.hasSuffix(" Copy"))
    #expect(throws: Never.self) { _ = try ProfileDraft(name: copy, cli: .codex, entry: "codex").validated() }
}

/// 回归：终端页的 shell 与 Terminal.app 一样读取 `.zshrc`；只写在 `.zshrc` 中的 PATH（如 Grok 安装器）也能生效。
@Test func terminalPageShellReadsInteractiveStartupFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TermHarbor zdotdir \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("export PATH=\"/only/in/zshrc:$PATH\"\n".utf8).write(to: dir.appendingPathComponent(".zshrc"))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = EmbeddedTerminals.shellArguments(command: "/usr/bin/printenv PATH")
    process.environment = ["HOME": dir.path, "ZDOTDIR": dir.path, "PATH": "/usr/bin:/bin", "TERM": "dumb"]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(path.contains("/only/in/zshrc"))
}

/// 回归：文件树面板不列出工作目录已被删除的对话（用户决定：直接隐藏），没有记录目录的对话与其他 CLI 的规则不变。
@Test func fileTreeHidesConversationsWhoseFolderNoLongerExists() throws {
    let existing = FileManager.default.temporaryDirectory.appendingPathComponent("TermHarbor kept \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: existing) }
    func entry(_ n: Int, _ cli: CLIKind, _ cwd: String?) -> HistoryEntry {
        HistoryEntry(cli: cli, nativeID: NativeSessionID(String(format: "0199aaaa-bbbb-7ccc-8ddd-%012d", n))!, title: "t\(n)", cwd: cwd,
                     updatedAt: Date(), recent: [], searchText: "", source: "")
    }
    let all = [entry(1, .claudeCode, existing.path), entry(2, .claudeCode, existing.path + "/gone"), entry(3, .claudeCode, nil),
               entry(4, .codex, existing.path)]
    #expect(FileTreePanel.visible(all, cli: .claudeCode).map(\.title) == ["t1", "t3"])
}
