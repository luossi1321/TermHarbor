import AppKit
import TermHarborCore

/// 界面自检：通过真实按钮（performClick）与真实控制器完成主要流程，并为 TermHarbor 自己的窗口截图。
///
/// `--ui-selftest`：真实内嵌终端（SwiftTerm）+ 真实启动管线，只运行替身 shell 脚本（不启动任何 Agent）。
/// 确认框与输入框被替换为自动应答，并在报告中记录提示内容。
@MainActor
final class SelfTest {
    struct Check: Encodable { let name: String; let result: String; let detail: String }

    let delegate: AppDelegate
    let reportDir: URL
    private var checks: [Check] = []
    private var prompts: [String] = []
    private var confirmAnswer = true
    private var app: AppController { delegate.controller }
    private let fm = FileManager.default

    init(delegate: AppDelegate, reportDir: URL) {
        self.delegate = delegate
        self.reportDir = reportDir
    }

    func start() {
        Task { @MainActor in
            do { try await run() } catch { check("Self-test aborted", false, "\(error)") }
            finish()
        }
    }

    // MARK: 工具

    private func check(_ name: String, _ passed: Bool?, _ detail: String = "") {
        let result = passed == nil ? "unverified" : (passed! ? "passed" : "failed")
        checks.append(Check(name: name, result: result, detail: detail))
        print((passed == nil ? "○ " : passed! ? "✔ " : "✘ ") + name + (detail.isEmpty ? "" : " — " + detail))
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            await refresh()
            if condition() { return true }
            await pause(0.4)
        }
        return condition()
    }

    private func refresh() async { await withCheckedContinuation { c in app.refresh { c.resume() } } }
    private func settle() async { await withCheckedContinuation { c in app.afterQueued { c.resume() } } }

    private func snapshot(_ window: NSWindow?, _ name: String) {
        guard let window, let view = window.contentView?.superview else { return }
        window.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: reportDir.appendingPathComponent(name + ".png"))
    }

    private func session(_ id: UUID) -> ManagedSession? { app.manager.registry.session(id: id) }

    // MARK: 流程

    private func run() async throws {
        try fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
        app.confirm = { [unowned self] message, _, _ in prompts.append("confirm: " + message); return confirmAnswer }
        var renameTo = "同名會話"
        app.prompt = { [unowned self] message, _ in prompts.append("prompt: " + message); return renameTo }
        let launcher = delegate.launcher!
        check("Process PATH (records how the app was launched)", true, ProcessInfo.processInfo.environment["PATH"] ?? "<unset>")

        // 替身 CLI：路径含空格、中文、引号与特殊字符；只打印并按控制文件切换目录或退出。
        let agentDir = app.paths.root.appendingPathComponent("替身 CLI 目錄 it's $x;", isDirectory: true)
        let control = agentDir.appendingPathComponent("control", isDirectory: true)
        try fm.createDirectory(at: control, withIntermediateDirectories: true)
        let agent = agentDir.appendingPathComponent("fake agent '中文'").path
        fm.createFile(atPath: agent, contents: Data("""
        #!/bin/sh
        # TermHarbor 界面自检替身 CLI：不是真实 Agent。
        ctl="${0%/*}/control"
        printf 'TermHarbor 自檢替身 CLI（PID %s）\\n目錄：%s\\n' "$$" "$(pwd)"
        while :; do
          if [ -f "$ctl/$$.cd" ]; then t=$(cat "$ctl/$$.cd"); rm -f "$ctl/$$.cd"; cd "$t" && printf '已切換到：%s\\n' "$(pwd)"; fi
          if [ -f "$ctl/$$.stop" ]; then rm -f "$ctl/$$.stop"; exit 0; fi
          sleep 0.3
        done
        """.utf8), attributes: [.posixPermissions: 0o755])
        let project = app.paths.root.appendingPathComponent("專案 目錄 it's $(x) ;", isDirectory: true).path
        try fm.createDirectory(atPath: project, withIntermediateDirectories: true)
        func controlFile(_ s: ManagedSession, _ suffix: String, _ text: String = "") {
            guard let pid = s.process?.pid else { return }
            fm.createFile(atPath: control.appendingPathComponent("\(pid).\(suffix)").path, contents: Data(text.utf8))
        }

        // 1. 首次启动
        check("First launch has no profiles (empty state)", app.profiles().isEmpty && launcher.newProfileButton != nil)
        // 自检会删除配置：数据目录里已有配置时立即停止，绝不改动不是本次创建的数据。
        guard app.profiles().isEmpty else { check("Data directory is not empty; self-test stopped", false); return }
        snapshot(launcher.window, "01-launcher-first-run")

        // 2. 配置 CRUD（经真实按钮）
        func create(_ name: String, _ cli: CLIKind, _ entry: String) {
            if launcher.mode != .settings { launcher.show(.settings) }
            launcher.newProfileButton?.performClick(nil)
            launcher.nameField.stringValue = name
            launcher.cliPopup.selectItem(at: CLIKind.allCases.firstIndex(of: cli)!)
            launcher.entryField.stringValue = entry
            launcher.entryChanged()
            launcher.saveButton?.performClick(nil)
        }
        launcher.newProfileButton?.performClick(nil)
        launcher.nameField.stringValue = "   "
        launcher.entryField.stringValue = agent
        launcher.saveButton?.performClick(nil)
        check("Empty name is rejected with a message", app.profiles().isEmpty && !launcher.errorLabel.stringValue.isEmpty, launcher.errorLabel.stringValue)
        // 改正名称后，过期的错误提示随即清除（与键入时相同，发送文本变化通知）。
        launcher.nameField.stringValue = "已改正"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: launcher.nameField)
        check("Editing the name clears the stale error", launcher.errorLabel.stringValue.isEmpty, launcher.errorLabel.stringValue)
        // 启动器必须填写：新建时预填所选 CLI 的默认命令，切换 CLI 类型时随之更换；清空后不能保存。
        var defaultsOK = true
        for cli in CLIKind.allCases {
            launcher.newProfile()
            launcher.cliPopup.selectItem(at: CLIKind.allCases.firstIndex(of: cli)!)
            launcher.cliChanged()
            if launcher.entryField.stringValue != cli.defaultCommand { defaultsOK = false }
            launcher.nameField.stringValue = "預設 " + cli.displayName
            launcher.saveButton?.performClick(nil)
        }
        let defaults = app.profiles()
        check("New profiles start with the CLI's default command, which follows the CLI type",
              defaultsOK && defaults.count == CLIKind.allCases.count && defaults.allSatisfy { $0.entry == $0.cli.defaultCommand },
              defaults.map(\.entry).joined(separator: ", "))
        for p in defaults { try app.deleteProfile(id: p.id) }
        launcher.newProfile()
        launcher.nameField.stringValue = "空啟動器"
        launcher.entryField.stringValue = "  "
        launcher.saveButton?.performClick(nil)
        check("An empty launcher cannot be saved", app.profiles().isEmpty && !launcher.errorLabel.stringValue.isEmpty, launcher.errorLabel.stringValue)
        launcher.show(.settings)
        create("同名配置", .codex, agent)
        create("同名配置", .codex, agent)
        create("Claude 替身", .claudeCode, agent)
        var profiles = app.profiles()
        check("Three profiles added (two with the same name and CLI)", profiles.count == 3 && Set(profiles.map(\.id)).count == 3)
        check("Saving a profile returns to the home page", launcher.mode == .home)
        launcher.show(.settings)
        snapshot(launcher.window, "02-profile-list")
        launcher.rowButtons.first?.performClick(nil)
        // 启动器的实际文件在后台查找（命令名要经过登录 shell），等结果出来再截图与核对。
        _ = await wait(10) { !launcher.entryHint.stringValue.hasPrefix(L("Looking up…")) }
        snapshot(launcher.window, "03-edit-profile")
        check("Edit form has only name, CLI type and launcher, and shows the resolution", launcher.nameField.stringValue == "同名配置"
              && launcher.entryHint.stringValue.hasPrefix("→"), launcher.entryHint.stringValue)
        launcher.copyButton?.performClick(nil)
        launcher.saveButton?.performClick(nil)
        profiles = app.profiles()
        let copy = profiles.last!
        check("Duplicating a profile creates a new ID", profiles.count == 4 && copy.name == "同名配置" + L(" Copy") && copy.id != profiles[0].id)
        launcher.show(.settings)
        launcher.rowButtons.last?.performClick(nil)
        launcher.deleteButton?.performClick(nil)
        check("Deleting a profile (after confirmation)", app.profiles().count == 3 && prompts.last == "confirm: " + L("Delete “%@”?", "同名配置" + L(" Copy")))
        let reloaded = try ProfileStore(fileURL: app.paths.profiles).all()
        check("Profiles persist: reading the file again matches", reloaded == app.profiles())
        profiles = app.profiles()
        let (a, b) = (profiles[0], profiles[1])

        // 3. 首页点击配置 → 打开管理窗口并新建一个会话
        launcher.show(.home)
        snapshot(launcher.window, "04-launcher-home")
        launcher.rowButtons.first?.performClick(nil)
        guard let windowA = delegate.sessionWindows[a.id] else { check("Clicking a profile opens its window", false); return }
        await settle()
        let firstRunning = await wait(30) { app.sessions(profileID: a.id).first?.status == .running }
        check("Clicking a profile opens its window and starts a session", firstRunning && app.sessions(profileID: a.id).count == 1,
              app.sessions(profileID: a.id).map { "\($0.status)" }.joined(separator: ","))
        let s0 = app.sessions(profileID: a.id)[0]
        check("New session starts in home and shows the process's actual directory", s0.launchDirectory == app.home && s0.directorySource == .observed,
              SessionPresentation.directory(s0, home: app.home))

        // 4. “＋”：一次点击一个会话；连续快速点击不重复
        windowA.addButton.performClick(nil)
        windowA.addButton.performClick(nil)
        await settle()
        _ = await wait(20) { app.sessions(profileID: a.id).allSatisfy { $0.status == .running } }
        check("Clicking + creates exactly one session (rapid clicks ignored)", app.sessions(profileID: a.id).count == 2)
        windowA.addButton.performClick(nil)
        await settle()
        _ = await wait(20) { app.sessions(profileID: a.id).count == 3 && app.sessions(profileID: a.id).allSatisfy { $0.status == .running } }
        var aSessions = app.sessions(profileID: a.id)
        check("The three sessions have distinct pages, TTYs and PIDs", Set(aSessions.compactMap { $0.terminal?.location }).count == 3
              && Set(aSessions.compactMap { $0.process?.pid }).count == 3)

        // 5. 同 CLI 的另一份配置互不混入
        // 从“啟動配置”管理页每行的“開啟”打开另一份配置。
        launcher.show(.settings)
        check("Every row of the profile page has an Open button", launcher.openButtons.count == app.profiles().count)
        launcher.openButtons.first { $0.identifier?.rawValue == b.id.uuidString }?.performClick(nil)
        await settle()
        _ = await wait(20) { app.sessions(profileID: b.id).first?.status == .running }
        let windowB = delegate.sessionWindows[b.id]
        check("Two profiles of the same CLI each list only their own sessions", windowA.sessions.allSatisfy { $0.profileID == a.id }
              && (windowB?.sessions.allSatisfy { $0.profileID == b.id } ?? false) && windowB?.sessions.count == 1)

        // 6. 点击列表切换（不重新启动）
        var focusErrors: [String] = []
        let opensBefore = app.manager.registry.all().count
        for row in [2, 0, 1] {
            windowA.table.selectRowIndexes([row], byExtendingSelection: false)
            let error: Error? = await withCheckedContinuation { c in
                windowA.focus(windowA.sessions[row].id) { c.resume(returning: $0) }
            }
            if let error { focusErrors.append(app.describe(error)) }
        }
        check("Clicking a session switches to its page without creating one", focusErrors.isEmpty && app.manager.registry.all().count == opensBefore,
              focusErrors.joined(separator: "; "))
        // A 版布局：同一窗口内左栏 + 终端；只显示选中页；侧栏 200 宽、可收合与展开。
        windowA.table.selectRowIndexes([1], byExtendingSelection: false)
        windowA.rowClicked()
        await settle()
        let shown = app.terminals.pages(profileID: a.id).filter { !$0.view.isHidden }
        let target = windowA.page(for: aSessions[1])
        check("The selected page is shown in the same window; others are hidden", shown.count == 1 && shown.first === target && target?.view.window === windowA.window)
        check("Sidebar default width is about 200", abs(windowA.side.frame.width - 200) <= 2, "\(windowA.side.frame.width)")
        windowA.toggle.performClick(nil)
        let collapsed = windowA.side.isHidden
        windowA.toggle.performClick(nil)
        check("Sidebar collapses and expands", collapsed && !windowA.side.isHidden && abs(windowA.side.frame.width - 200) <= 2)
        await pause(1)
        snapshot(windowA.window, "05a-single-window")

        // 6b. 文件树面板与对话历史（替身记录：Claude、Codex、Grok 各一，以及一条子代理记录与损坏行）
        let agents = app.paths.root.appendingPathComponent("agents", isDirectory: true)
        let codexID = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0001", claudeID = "11111111-2222-4333-8444-555566667777", grokID = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0003"
        func put(_ path: String, _ text: String) throws {
            let url = agents.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func line(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
        try put("codex/sessions/2026/11/27/rollout-2026-11-27T10-00-00-\(codexID).jsonl", [
            line(["timestamp": "2026-11-27T10:00:00.000Z", "type": "session_meta", "payload": ["id": codexID, "cwd": project]]),
            line(["timestamp": "2026-11-27T10:00:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>不应出现</environment_context>"]]]]),
            line(["timestamp": "2026-11-27T10:00:02.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "替身歷史 Codex 搜尋關鍵字 🧭"]]]]),
            line(["timestamp": "2026-11-27T10:00:03.000Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Codex 替身回覆"]]]]),
            "{\"broken", ].joined(separator: "\n"))
        try put("codex/session_index.jsonl", line(["id": codexID, "thread_name": "Codex 替身對話", "updated_at": "2026-11-27T10:00:03Z"]) + "\n")
        try put("claude/projects/-tmp-project/\(claudeID).jsonl", [
            line(["type": "ai-title", "aiTitle": "Claude 替身對話", "sessionId": claudeID]),
            line(["type": "user", "sessionId": claudeID, "cwd": project, "timestamp": "2026-11-27T09:00:00.000Z", "message": ["role": "user", "content": "替身歷史 Claude 搜尋關鍵字"]]),
            line(["type": "user", "isSidechain": true, "sessionId": claudeID, "cwd": project, "message": ["role": "user", "content": "子代理不应出现"]]),
            line(["type": "assistant", "sessionId": claudeID, "cwd": project, "timestamp": "2026-11-27T09:00:05.000Z", "message": ["role": "assistant", "content": [["type": "text", "text": "Claude 替身回覆"], ["type": "tool_use", "name": "Bash"]]]]),
        ].joined(separator: "\n"))
        try put("grok/sessions/x/\(grokID)/summary.json", line(["info": ["id": grokID, "cwd": project], "session_summary": "Grok 替身對話", "updated_at": "2026-11-27T08:00:00Z"]))
        try put("grok/sessions/x/\(grokID)/chat_history.jsonl", line(["type": "user", "content": "替身歷史 Grok 搜尋關鍵字"]) + "\n")

        windowA.table.selectRowIndexes([1], byExtendingSelection: false)
        windowA.rowClicked()
        await settle()
        let panel = windowA.filePanel
        let hostWidth = windowA.host.frame.width
        windowA.filesButton.performClick(nil)
        _ = await wait(10) { panel.entries.count == 1 }
        windowA.window?.layoutIfNeeded()
        check("The Project Files button opens the right panel and narrows the terminal", !panel.isHidden && windowA.host.frame.width < hostWidth - 200,
              "terminal width \(Int(hostWidth)) → \(Int(windowA.host.frame.width))")
        let pageDir = session(aSessions[1].id)?.currentDirectory ?? ""
        check("Panel follows the current page's working directory (tree expanded there)", panel.root.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path }
              == URL(fileURLWithPath: pageDir).resolvingSymlinksInPath().path, panel.rootLabel.stringValue)
        let all = await withCheckedContinuation { c in app.loadHistory { c.resume(returning: $0) } }
        check("History parses three CLIs read-only, skipping subagents, environment context and broken lines",
              Set(all.map(\.title)) == ["Codex 替身對話", "Claude 替身對話", "Grok 替身對話"]
              && !all.contains { $0.searchText.contains("子代理") || $0.searchText.contains("不应出现") })
        check("Panel shows only the window's CLI (a Codex window shows only Codex)", panel.entries.map(\.cli) == [.codex])
        // 目录树涵盖本 CLI 的全部对话，只列有对话的目录：替身对话在家目录之外，出现在“其他位置”下；数据目录中的其他目录不出现。
        let projectReal = URL(fileURLWithPath: project).resolvingSymlinksInPath().path
        check("Tree shows only folders with conversations (including Other Locations outside home)",
              panel.treePaths.contains(projectReal) && !panel.treePaths.contains { $0.hasSuffix("/agents") || $0.hasSuffix("/tickets") }
              && panel.listLabel.stringValue.hasPrefix(L("All conversations (%@)", "1")),
              panel.treePaths.map { ($0 as NSString).lastPathComponent }.joined(separator: "、") + "；" + panel.listLabel.stringValue)
        windowA.window?.layoutIfNeeded()
        snapshot(windowA.window, "05c-file-tree")
        if let row = (0..<panel.outline.numberOfRows).first(where: { (panel.outline.item(atRow: $0) as? FileTreePanel.Node)?.path == projectReal }) {
            panel.outline.selectRowIndexes([row], byExtendingSelection: false)
        }
        check("Selecting a folder lists only its conversations", panel.folder?.path == projectReal && panel.shown.map(\.cli) == [.codex], panel.listLabel.stringValue)
        panel.search.stringValue = "替身歷史 搜尋關鍵字"
        panel.applyFilter()
        check("Search covers only the window's CLI (all words must match)", panel.shown.map(\.cli) == [.codex], panel.listLabel.stringValue)
        panel.search.stringValue = "🧭"
        panel.applyFilter()
        panel.results.selectRowIndexes([0], byExtendingSelection: false)
        check("Selecting a conversation previews its visible messages",
              panel.selected?.cli == .codex && panel.preview.string.contains("Codex 替身回覆"))
        // 点击对话复制它的工作目录（不在应用内 Resume）。自检用私有剪贴板，不覆盖用户的剪贴板。
        let board = NSPasteboard(name: NSPasteboard.Name("TermHarbor.selftest.\(UUID().uuidString)"))
        panel.pasteboard = board
        let sessionsBefore = app.manager.registry.all().count
        panel.results.sendAction(panel.results.action, to: panel.results.target)
        await settle()
        check("Clicking a conversation copies its folder path and starts nothing",
              board.string(forType: .string) == project && app.manager.registry.all().count == sessionsBefore,
              (board.string(forType: .string) ?? "(empty)") + "；" + panel.copyHint.stringValue)
        board.releaseGlobally()
        panel.pasteboard = .general
        panel.search.stringValue = "Claude 搜尋關鍵字"
        panel.applyFilter()
        check("Other CLIs' conversations do not appear in this window", panel.shown.isEmpty, panel.listLabel.stringValue)
        // 面板开着时新出现的对话（例如面板打开后才新建、又被关掉的页）：不必收起再打开，定时检查会把它加进列表。
        let laterID = "0199aaaa-bbbb-7ccc-8ddd-eeeeffff0009"
        try put("codex/sessions/2026/11/27/rollout-2026-11-27T11-00-00-\(laterID).jsonl", [
            line(["timestamp": "2026-11-27T11:00:00.000Z", "type": "session_meta", "payload": ["id": laterID, "cwd": project]]),
            line(["timestamp": "2026-11-27T11:00:01.000Z", "type": "event_msg", "payload": ["type": "user_message", "message": "面板打開後的新對話"]]),
        ].joined(separator: "\n"))
        let appeared = await wait(15) { panel.entries.contains { $0.nativeID.value == laterID } }
        check("A conversation started while the panel is open appears without reopening it", appeared,
              "\(panel.entries.count) conversations in the panel")
        snapshot(windowA.window, "05b-file-tree-and-conversations")
        windowA.filesButton.performClick(nil)
        windowA.window?.layoutIfNeeded()
        check("Clicking the button again closes the panel and restores the width", panel.isHidden && abs(windowA.host.frame.width - hostWidth) <= 2)
        // 盲测 D4：搜索框被清空但没有收到文字变化事件（例如辅助功能写入）时，重新打开面板应回到全部对话，而不是停在「搜尋結果（0）」。
        panel.search.stringValue = ""
        windowA.filesButton.performClick(nil)
        let restored = await wait(15) { !panel.entries.isEmpty && panel.shown.count == panel.entries.count }
        check("Reopening the panel after the search box was cleared lists all conversations again", restored,
              panel.listLabel.stringValue)
        windowA.filesButton.performClick(nil)
        windowA.window?.layoutIfNeeded()
        aSessions = app.sessions(profileID: a.id).filter { s in aSessions.contains { $0.id == s.id } }

        // 7. 重命名
        await withCheckedContinuation { c in windowA.rename(aSessions[0].id) { _ in c.resume() } }
        renameTo = "同名會話"
        await withCheckedContinuation { c in windowA.rename(aSessions[1].id) { _ in c.resume() } }
        windowA.reload()
        check("Rename (two sessions with the same name stay distinct by identity)", session(aSessions[0].id)?.displayName == "同名會話"
              && session(aSessions[1].id)?.displayName == "同名會話" && aSessions[0].id != aSessions[1].id)

        // 8. cwd 更新与 CLI 退出
        controlFile(session(aSessions[1].id)!, "cd", project)
        // 比较真实路径：/tmp 与 /private/tmp 等经符号链接到达的同一目录视为相同。
        func real(_ path: String?) -> String? { path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
        let moved = await wait(10) { real(session(aSessions[1].id)?.actualDirectory) == real(project) }
        check("Actual cwd updates (path with spaces, Chinese and special characters)", moved, SessionPresentation.directory(session(aSessions[1].id)!, home: app.home))
        controlFile(session(aSessions[2].id)!, "stop")
        let exited = await wait(10) { session(aSessions[2].id)?.status == .exited }
        let exitedState = session(aSessions[2].id)!
        check("After the CLI exits the page stays, marked Ended, with cwd marked possibly outdated", exited && exitedState.terminalState == .open
              && SessionPresentation.badge(exitedState) == L("Ended")
              && SessionPresentation.directory(exitedState, home: app.home).hasSuffix(L(" (may be outdated)")))
        windowA.reload()
        snapshot(windowA.window, "05-session-window-states")

        // 9. 安全关闭
        confirmAnswer = false
        _ = await withCheckedContinuation { c in app.close(sessionID: aSessions[0].id) { c.resume(returning: $0) } }
        check("Running session: cancelling the confirmation keeps it open", session(aSessions[0].id)?.terminalState == .open && prompts.last?.contains(L("Programs are still running in this session")) == true)
        confirmAnswer = true
        _ = await withCheckedContinuation { c in app.close(sessionID: aSessions[2].id) { c.resume(returning: $0) } }
        check("Closing an ended page marks it closed", session(aSessions[2].id)?.terminalState == .closed)
        windowA.reload()
        windowA.window?.layoutIfNeeded()
        let plusX = windowA.addButton.convert(NSPoint(x: windowA.addButton.bounds.midX, y: 0), to: nil).x
        let cell = windowA.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? SessionCell
        let crossX = cell.map { $0.closeButton.convert(NSPoint(x: $0.closeButton.bounds.midX, y: 0), to: nil).x }
        check("Every row has × aligned with +; closed pages leave the sidebar",
              cell?.closeButton.isHidden == false && crossX.map { abs($0 - plusX) <= 1 } == true
              && !windowA.app.sessions(profileID: a.id).contains { $0.id == aSessions[2].id },
              "＋ x=\(plusX)，× x=\(crossX ?? -1)")
        let runningPID = session(aSessions[0].id)?.process?.pid
        _ = await withCheckedContinuation { c in app.close(sessionID: aSessions[0].id) { c.resume(returning: $0) } }
        _ = await wait(10) { session(aSessions[0].id)?.status == .exited }
        check("Running page: after confirmation it closes and its programs end", session(aSessions[0].id)?.terminalState == .closed
              && runningPID.map { SystemProcessInspector().snapshot(pid: $0) == nil } == true)

        windowA.reload()
        let remaining = windowA.app.sessions(profileID: a.id)
        check("Closing other pages keeps the default numbers of the rest",
              !remaining.isEmpty && remaining.allSatisfy { r in windowA.nameIndex(r) == aSessions.firstIndex { $0.id == r.id } })
        let edge = windowA.side.frame.maxX
        let hits = [edge - 3, edge + 3].map { x in windowA.split.hitTest(windowA.split.convert(NSPoint(x: x, y: windowA.split.bounds.midY), to: windowA.split.superview)) }
        check("The divider can be grabbed within 3pt on each side", hits.allSatisfy { $0 === windowA.split }, hits.map { $0.map { String(describing: type(of: $0)) } ?? "nil" }.joined(separator: ", "))

        // 模拟真实拖动：按下分隔线 → 分 10 步移动 → 松开（事件交给 NSSplitView 自身的拖动循环）。
        if let win = windowA.window {
            func drag(by distance: CGFloat) -> CGFloat {
                let start = windowA.split.convert(NSPoint(x: windowA.side.frame.maxX + 0.5, y: windowA.split.bounds.midY), to: nil)
                func mouse(_ type: NSEvent.EventType, _ dx: CGFloat) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + dx, y: start.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                for step in 1...10 { NSApp.postEvent(mouse(.leftMouseDragged, distance * CGFloat(step) / 10), atStart: false) }
                NSApp.postEvent(mouse(.leftMouseUp, distance), atStart: false)
                windowA.split.mouseDown(with: mouse(.leftMouseDown, 0))
                return windowA.side.frame.width
            }
            let before = windowA.side.frame.width
            let moved = drag(by: 100)
            let widest = drag(by: 400)
            let narrowest = drag(by: -400)
            check("Dragging the divider resizes the sidebar within 176–390",
                  abs(moved - (before + 100)) <= 2 && abs(widest - 390) <= 2 && abs(narrowest - 176) <= 2,
                  "\(before) → +100: \(moved), far right: \(widest), far left: \(narrowest)")
            windowA.split.setPosition(before, ofDividerAt: 0)
        }

        // 11. 配置被删除：已开窗口不再新建
        try app.deleteProfile(id: b.id)
        windowB?.reload()
        check("After a profile is deleted its window shows a notice and disables +", windowB?.addButton.isEnabled == false && windowB?.problem != nil)
        snapshot(windowB?.window, "06-profile-deleted")

        check("Terminal pages after a manager restart", nil, "Embedded pages end with the process; after a restart they only show as ended (instance changes are covered by unit tests)")

        // 13. 收尾：结束替身并关闭本次创建的窗口
        for s in app.manager.registry.all() where s.status == .running { controlFile(s, "stop") }
        _ = await wait(15) { !app.manager.registry.all().contains { $0.status == .running } }
        for s in app.manager.registry.all() where s.terminalState == .open {
            _ = await withCheckedContinuation { c in app.close(sessionID: s.id) { c.resume(returning: $0) } }
        }
        _ = await wait(10) { !app.manager.registry.all().contains { $0.terminalState == .open } }
        check("Cleanup: every page created here is closed", !app.manager.registry.all().contains { $0.terminalState == .open }
              && app.terminals.pages.isEmpty)
        windowA.reload()
        snapshot(windowA.window, "07-after-cleanup")
    }

    private func finish() {
        struct Report: Encodable { let mode: String; let checks: [Check]; let prompts: [String] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let report = Report(mode: "Real embedded terminal (SwiftTerm) + real launch pipeline (stand-in CLI)", checks: checks, prompts: prompts)
        try? encoder.encode(report).write(to: reportDir.appendingPathComponent("ui-selftest-report.json"))
        let failed = checks.filter { $0.result == "failed" }.count
        print("Total \(checks.count) checks, \(failed) failed. Report: \(reportDir.path)")
        exit(failed == 0 ? 0 : 1)
    }
}
