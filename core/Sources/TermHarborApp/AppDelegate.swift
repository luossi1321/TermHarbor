import AppKit
import TermHarborCore

/// 应用入口。命令行参数（均为可选，Finder 启动时不带参数）：
///   --data-root <目录>   使用独立的数据目录（测试用，不碰正式配置）
///   --ui-selftest        界面自检（真实按钮 + 真实内嵌终端，只使用替身 CLI），结束后退出；需 --data-root 与 --report
///   --terminal-check     终端兼容性检查（真实内嵌终端 + 替身 TUI，不联网），结束后退出；需 --data-root 与 --report
///   --agent-check claude|codex [--entry 启动器]  真实 Agent 界面验收：只启动、输入后删除、调整窗口、退出，不发送任何提示词；须用户授权后运行
public enum TermHarborApp {
    public static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var controller: AppController!
    private(set) var launcher: LauncherWindowController!
    private(set) var sessionWindows: [UUID: SessionWindowController] = [:]

    static func argument(_ flag: String) -> String? {
        let args = CommandLine.arguments
        return args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    /// 测试模式的数据目录要求：已指定、不是正式数据目录、尚不存在或为空目录。返回 nil 表示可以使用。
    static func testDataRootProblem(_ root: URL?) -> String? {
        guard let root else { return "--data-root is not specified" }
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        if path == TerminalPaths.default().root.standardizedFileURL.resolvingSymlinksInPath().path { return "--data-root cannot be the production data directory" }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        guard isDirectory.boolValue else { return "--data-root is not a directory: \(path)" }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return contents.isEmpty ? nil : "--data-root is not an empty directory: \(path)"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        var options = AppController.Options()
        options.dataRoot = Self.argument("--data-root").map { URL(fileURLWithPath: $0, isDirectory: true) }
        // 测试模式会新建、删除配置并启动替身：必须指定一个尚不存在或为空的独立数据目录，绝不落到正式数据。
        if ["--ui-selftest", "--terminal-check", "--agent-check", "--history-check"].contains(where: args.contains) {
            if let problem = Self.testDataRootProblem(options.dataRoot) {
                FileHandle.standardError.write(Data(("TermHarbor test mode refused: " + problem + "\n").utf8))
                exit(2)
            }
        }
        // 自检与终端检查只读取替身历史（数据目录下的 agents/），绝不读取用户真实的 CLI 记录。
        if ["--ui-selftest", "--terminal-check"].contains(where: args.contains), let root = options.dataRoot {
            let agents = root.appendingPathComponent("agents", isDirectory: true)
            options.agentRoots = AgentDataRoots(claudeProjects: agents.appendingPathComponent("claude/projects", isDirectory: true),
                                                codexSessions: agents.appendingPathComponent("codex/sessions", isDirectory: true),
                                                grokSessions: agents.appendingPathComponent("grok/sessions", isDirectory: true))
        }
        do {
            controller = try AppController(options: options)
        } catch {
            let alert = NSAlert()
            alert.messageText = L("TermHarbor cannot start")
            alert.informativeText = L10n.translate((error as? LocalizedError)?.errorDescription ?? "\(error)")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        NSApp.mainMenu = buildMenu()
        controller.terminals.onFocus = { [weak self] page in self?.sessionWindows[page.profileID]?.display(page) }
        controller.terminals.onTitle = { [weak self] page in
            guard let self else { return }
            controller.manager.terminalTitleChanged(page.title, at: TerminalLocation(windowID: page.id, tty: page.tty))
            sessionWindows[page.profileID]?.titleChanged(page)
        }
        launcher = LauncherWindowController(app: controller)
        launcher.openProfile = { [weak self] in self?.open(profile: $0) }
        launcher.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        if args.contains("--ui-selftest"), let report = Self.argument("--report") {
            SessionWindowController.persistLayout = false
            controller.startTimer()
            SelfTest(delegate: self, reportDir: URL(fileURLWithPath: report, isDirectory: true)).start()
            return
        }
        if let cli = Self.argument("--agent-check"), let report = Self.argument("--report") {
            SessionWindowController.persistLayout = false
            controller.startTimer()
            TerminalCheck(delegate: self, reportDir: URL(fileURLWithPath: report, isDirectory: true))
                .startAgent(cli: cli, entry: Self.argument("--entry") ?? cli)
            return
        }
        if args.contains("--history-check"), let report = Self.argument("--report") {
            TerminalCheck(delegate: self, reportDir: URL(fileURLWithPath: report, isDirectory: true)).startHistory()
            return
        }
        if args.contains("--terminal-check"), let report = Self.argument("--report") {
            SessionWindowController.persistLayout = false
            controller.startTimer()
            TerminalCheck(delegate: self, reportDir: URL(fileURLWithPath: report, isDirectory: true)).start()
            return
        }
        // 重新打开 App：上次的终端页已随进程结束。先在原工作目录恢复为普通 shell 页（须在第一次核对之前读取），
        // 并打开这些页所属配置的窗口；有恢复的页时收起启动器。
        controller.restorePreviousPages { [weak self] profiles in
            guard let self else { return }
            for profile in profiles { self.showWindow(for: profile) }
            if !profiles.isEmpty { self.launcher.window?.orderOut(nil) }
        }
        controller.refresh()
        controller.startTimer()
        controller.warmHistory()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 终端页随 TermHarbor 进程存在：仍有程序运行时先询问，确认后结束它们再退出。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = controller?.terminals.runningCount ?? 0
        guard running > 0 else { return .terminateNow }
        guard controller.confirm(L("%@ pages are still running", String(running)), L("Quitting TermHarbor also ends the programs in these pages."), L("Quit")) else { return .terminateCancel }
        controller.terminals.terminateAll()
        return .terminateNow
    }

    /// Dock 图标右键菜单：打开配置后启动器会自动收起，从这里叫回。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: L("Launcher"), action: #selector(showLauncher), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showLauncher() }
        return true
    }

    // MARK: 窗口

    /// 首页点击配置：打开该配置的终端窗口；若此配置还没有进行中的终端页，直接新建一个。
    /// 打开后收起启动器（不关闭），需要时用 ⌘L 叫回。
    func open(profile: LaunchProfile) {
        let window = showWindow(for: profile)
        if !controller.hasActiveSession(profileID: profile.id) { window.addSession() }
        launcher.window?.orderOut(nil)
    }

    @discardableResult
    func showWindow(for profile: LaunchProfile) -> SessionWindowController {
        if let existing = sessionWindows[profile.id], existing.snapshot.cli == profile.cli, existing.problem == nil {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        sessionWindows[profile.id]?.close()
        let window = SessionWindowController(app: controller, profile: profile)
        window.showLauncher = { [weak self] in self?.showLauncher() }
        window.onClose = { [weak self] in self?.sessionWindows[profile.id] = nil }
        sessionWindows[profile.id] = window
        window.showWindow(nil)
        return window
    }

    @objc func showLauncher() {
        if case .editor = launcher.mode {} else { launcher.show(.home) }
        launcher.showWindow(nil)
        launcher.window?.makeKeyAndOrderFront(nil)
    }

    @objc func newSessionInKeyWindow() {
        (NSApp.keyWindow?.windowController as? SessionWindowController)?.addSession()
    }

    // MARK: 菜单

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = target
            return i
        }
        add("TermHarbor", [
            item(L("About TermHarbor"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item(L("Hide TermHarbor"), #selector(NSApplication.hide(_:)), "h"),
            item(L("Quit TermHarbor"), #selector(NSApplication.terminate(_:)), "q"),
        ])
        add(L("File"), [
            item(L("Launcher"), #selector(showLauncher), "l", target: self),
            item(L("New Terminal Page"), #selector(newSessionInKeyWindow), "n", target: self),
            .separator(),
            item(L("Close Window"), #selector(NSWindow.performClose(_:)), "w"),
        ])
        add(L("Edit"), [
            item(L("Cut"), #selector(NSText.cut(_:)), "x"),
            item(L("Copy"), #selector(NSText.copy(_:)), "c"),
            item(L("Paste"), #selector(NSText.paste(_:)), "v"),
            item(L("Select All"), #selector(NSText.selectAll(_:)), "a"),
        ])
        let windowMenu = NSMenu(title: L("Window"))
        windowMenu.addItem(item(L("Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"))
        let windowItem = NSMenuItem(title: L("Window"), action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return main
    }
}
