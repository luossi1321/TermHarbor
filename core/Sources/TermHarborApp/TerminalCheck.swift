import AppKit
import Carbon
import SwiftTerm
import TermHarborCore

/// 终端兼容性检查（`--terminal-check`，Step 4.5）。
///
/// 在真实窗口中经真实启动管线（登录 shell → termharbor-launch → 启动器）打开内嵌终端页，
/// 启动器是本检查写出的**替身 TUI**（/usr/bin/python3 脚本，不联网、不是 Agent）。
/// - 输入：向窗口发送真实的 NSEvent 键盘事件；输入法走 SwiftTerm 的 NSTextInputClient 接口（setMarkedText / insertText）。
///   替身 TUI 以原始模式读取，并把收到的每段字节以十六进制写入日志，用来核对终端实际发给程序的内容。
/// - 输出与渲染：替身 TUI 按控制文件输出颜色、光标定位、清屏、备用屏幕、大量输出、快速刷新等序列；
///   通过视图的选取文本读取终端实际内容，并把终端视图实际绘制的像素存成 PNG（同时检查像素颜色）。
/// - PTY：直接读取伪终端主端的 TIOCGWINSZ，并与替身 TUI 收到 SIGWINCH 后读到的尺寸核对。
/// 剪贴板测试会临时写入系统剪贴板，结束后恢复原内容。
@MainActor
final class TerminalCheck {
    struct Check: Encodable { let category: String; let name: String; let result: String; let detail: String }

    let delegate: AppDelegate
    let reportDir: URL
    private var checks: [Check] = []
    private var app: AppController { delegate.controller }
    private let fm = FileManager.default
    private var control: URL!
    private var logs: URL!

    init(delegate: AppDelegate, reportDir: URL) {
        self.delegate = delegate
        self.reportDir = reportDir
    }

    func start() {
        Task { @MainActor in
            do { try await run() } catch { check("check", "aborted", false, "\(error)") }
            finish()
        }
    }

    // MARK: 工具

    private func check(_ category: String, _ name: String, _ passed: Bool?, _ detail: String = "") {
        let result = passed == nil ? "unverified" : (passed! ? "passed" : "failed")
        checks.append(Check(category: category, name: name, result: result, detail: detail))
        print((passed == nil ? "○ " : passed! ? "✔ " : "✘ ") + "[\(category)] " + name + (detail.isEmpty ? "" : " — " + detail))
    }

    /// 只记录环境信息，不计入通过 / 失败。
    private func note(_ name: String, _ detail: String) {
        checks.append(Check(category: "environment", name: name, result: "note", detail: detail))
        print("· [environment] " + name + " — " + detail)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            await pause(0.1)
        }
        return condition()
    }

    private func refresh() async { await withCheckedContinuation { c in app.refresh { c.resume() } } }
    private func settle() async { await withCheckedContinuation { c in app.afterQueued { c.resume() } } }

    private struct TUI {
        let page: EmbeddedTerminals.Page
        let session: ManagedSession
        let pid: Int32
        var view: LocalProcessTerminalView { page.view }
    }

    /// 替身 TUI 的日志（每行一条：START / SIZE / IN <hex> / SIGINT / EOF / DONE <命令>）。
    private func log(_ tui: TUI) -> [String] {
        ((try? String(contentsOf: logs.appendingPathComponent("\(tui.pid).log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// 自某行起收到的全部输入字节。
    private func input(_ tui: TUI, after line: Int) -> [UInt8] {
        log(tui).dropFirst(line).filter { $0.hasPrefix("IN ") }.flatMap { hexBytes(String($0.dropFirst(3))) }
    }

    private func hexBytes(_ hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex, let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) {
            if let b = UInt8(hex[i..<j], radix: 16) { bytes.append(b) }
            i = j
        }
        return bytes
    }

    /// 向替身 TUI 发出一条命令，并等它在日志中写出 DONE。
    @discardableResult
    private func command(_ tui: TUI, _ text: String, timeout: Double = 15) async -> Bool {
        let name = text.split(separator: " ").first.map(String.init) ?? text
        let before = log(tui).filter { $0 == "DONE \(name)" }.count
        fm.createFile(atPath: control.appendingPathComponent("\(tui.pid).cmd").path, contents: Data(text.utf8))
        let ok = await wait(timeout) { log(tui).filter { $0 == "DONE \(name)" }.count > before }
        await pause(0.3)   // 让终端视图处理完输出
        return ok
    }

    /// 终端视图当前缓冲区（含回滚）的文本：通过视图自身的“全选”读取，读完取消选取。
    private func screenText(_ view: LocalProcessTerminalView) -> String {
        view.selectAll()
        let text = view.getSelection() ?? ""
        view.selectNone()
        return text
    }

    /// 终端视图实际绘制出的像素。SwiftTerm 绘制时背景透明（背景由窗口在其后方绘制），
    /// 因此存档的 PNG 把视图绘制结果叠在描述文件背景色上，与屏幕所见一致；像素检查使用视图自身的绘制结果。
    private func capture(_ view: NSView, _ name: String) -> NSBitmapImageRep? {
        view.window?.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let composed = NSImage(size: view.bounds.size, flipped: false) { rect in
            TerminalLook.current.background.withAlphaComponent(1).setFill()
            rect.fill()
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            return true
        }
        if let tiff = composed.tiffRepresentation, let out = NSBitmapImageRep(data: tiff) {
            try? out.representation(using: .png, properties: [:])?.write(to: reportDir.appendingPathComponent(name + ".png"))
        }
        return rep
    }

    /// 整个窗口的画面：窗口截图拍不到 SwiftTerm 的内容，因此把可见终端页的绘制结果贴回它在窗口中的位置。
    private func captureWindow(_ window: NSWindow, terminal: NSView, _ name: String) {
        guard let frameView = window.contentView?.superview,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds),
              let term = terminal.bitmapImageRepForCachingDisplay(in: terminal.bounds) else { return }
        window.displayIfNeeded()
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        terminal.cacheDisplay(in: terminal.bounds, to: term)
        let rect = terminal.convert(terminal.bounds, to: frameView)
        let composed = NSImage(size: frameView.bounds.size, flipped: false) { bounds in
            rep.draw(in: bounds)
            TerminalLook.current.background.withAlphaComponent(1).setFill()
            rect.fill()
            term.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            return true
        }
        if let tiff = composed.tiffRepresentation, let out = NSBitmapImageRep(data: tiff) {
            try? out.representation(using: .png, properties: [:])?.write(to: reportDir.appendingPathComponent(name + ".png"))
        }
    }

    /// 视图绘制结果中接近指定颜色、且不透明度 ≥ 0.5 的像素数。
    /// 颜色先换算到图片自己的色彩空间（通常为 Display P3）再逐通道比较。
    private func pixels(_ rep: NSBitmapImageRep, near target: NSColor, tolerance: CGFloat = 0.12, excluding other: NSColor? = nil) -> Int {
        guard let t = target.usingColorSpace(rep.colorSpace) else { return 0 }
        let o = other?.usingColorSpace(rep.colorSpace)
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent >= 0.5 else { continue }
                if let o, abs(c.redComponent - o.redComponent) <= 0.05, abs(c.greenComponent - o.greenComponent) <= 0.05, abs(c.blueComponent - o.blueComponent) <= 0.05 { continue }
                if abs(c.redComponent - t.redComponent) <= tolerance, abs(c.greenComponent - t.greenComponent) <= tolerance,
                   abs(c.blueComponent - t.blueComponent) <= tolerance { count += 1 }
            }
        }
        return count
    }

    /// 伪终端主端当前的窗口尺寸（列, 行）。
    private func ptySize(_ view: LocalProcessTerminalView) -> (Int, Int)? {
        guard let fd = view.process?.childfd, fd >= 0 else { return nil }
        var ws = winsize()
        guard ioctl(fd, TIOCGWINSZ, &ws) == 0 else { return nil }
        return (Int(ws.ws_col), Int(ws.ws_row))
    }

    private func key(_ view: NSView, _ characters: String, _ ignoring: String, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        guard let window = view.window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: keyCode) else { return }
        window.makeFirstResponder(view)
        window.sendEvent(event)
    }

    private func currentInputSource() -> String {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "unknown" }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    // MARK: 真实 Agent（须用户授权后运行）

    /// 真实 Claude Code / Codex 的界面验收。只做：启动 → 等待 TUI → 输入文字再全部删除 → 调整窗口 → 双击 Ctrl+C 退出。
    /// **不按回车、不发送任何提示词、不按方向键（避免调出历史）**；出现信任目录等确认框时不作答，按 Esc 退出并记为未验证。
    func startAgent(cli: String, entry: String) {
        Task { @MainActor in
            do { try await runAgent(cli: cli, entry: entry) } catch { check("Agent", "aborted", false, "\(error)") }
            finish(mode: "Real agent (\(cli), launcher \"\(entry)\"): launch and local interaction only, no prompts sent", file: "agent-check-\(cli)-report.json")
        }
    }

    private func runAgent(cli: String, entry: String) async throws {
        try fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
        app.confirm = { _, _, _ in true }
        let kind: CLIKind = cli == "codex" ? .codex : .claudeCode
        let category = kind == .codex ? "Codex" : "Claude"
        let profile = try app.saveProfile(id: nil, draft: ProfileDraft(name: "Step 4.5 real \(kind.displayName)", cli: kind, entry: entry))
        delegate.open(profile: profile)
        guard let window = delegate.sessionWindows[profile.id], let nsWindow = window.window else { check(category, "open the terminal window", false); return }
        nsWindow.setContentSize(NSSize(width: 980, height: 600))
        await settle()
        _ = await wait(60) { app.sessions(profileID: profile.id).first?.evidence.cliObserved == true || app.sessions(profileID: profile.id).first.map { if case .failed = $0.status { return true }; return false } == true }
        await refresh()
        guard let s0 = app.sessions(profileID: profile.id).first, let page = window.page(for: s0) else { check(category, "launch", false, "no session or page"); return }
        let view = page.view
        check(category, "Launched through \"\(entry)\"; the \(kind.defaultCommand) process itself was seen", s0.status == .running && s0.evidence.cliObserved,
              "\(s0.status)，PID \(s0.process.map { String($0.pid) } ?? "-")，TTY \(page.tty)")
        _ = await wait(30) { screenText(view).trimmingCharacters(in: .whitespacesAndNewlines).count > 40 }
        await pause(3)
        let startText = screenText(view)
        try? startText.write(to: reportDir.appendingPathComponent("agent-\(cli)-01-start.txt"), atomically: true, encoding: .utf8)
        if let w = view.window { captureWindow(w, terminal: view, "agent-\(cli)-01-start") }
        // 如果 Claude 显示目录信任提示，只对家目录选择
        // “Yes, I trust this folder”（↓ 再回车，菜单内移动，不会调出历史）。其他确认框一律按 Esc 拒绝并停止。
        if startText.contains("Yes, I trust this folder") {
            guard startText.contains(app.home) else {
                key(view, "\u{1b}", "\u{1b}", 53)
                check(category, "TUI start screen", nil, "Trust prompt for a folder other than home: pressed Esc and stopped")
                return
            }
            let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
            key(view, down, down, 125, [.function, .numericPad])
            await pause(0.5)
            key(view, "\r", "\r", 36)
            let passed = await wait(30) { !screenText(view).contains("Yes, I trust this folder") }
            await pause(3)
            check(category, "Home folder trust prompt: trusted, main screen shown", passed)
            guard passed else { return }
        } else if startText.range(of: "trust", options: .caseInsensitive) != nil || startText.contains("信任") {
            key(view, "\u{1b}", "\u{1b}", 53)
            check(category, "TUI start screen", nil, "Another confirmation appeared: pressed Esc and stopped (no settings changed)")
            return
        }
        let mainText = screenText(view)
        try? mainText.write(to: reportDir.appendingPathComponent("agent-\(cli)-01b-main.txt"), atomically: true, encoding: .utf8)
        if let w = view.window { captureWindow(w, terminal: view, "agent-\(cli)-01b-main") }
        check(category, "TUI screen drawn (text in the .txt and .png of the same name)", mainText.trimmingCharacters(in: .whitespacesAndNewlines).count > 40)

        // 身份
        await refresh()
        let s1 = app.manager.registry.session(id: s0.id) ?? s0
        check(category, "PID / TTY match the page; working directory is home",
              s1.terminal?.location.tty == page.tty && s1.process.flatMap { SystemProcessInspector().snapshot(pid: $0.pid)?.tty } == page.tty
              && s1.actualDirectory == app.home && s1.directorySource == .observed,
              "PID \(s1.process.map { String($0.pid) } ?? "-"), controlling terminal \(s1.process.flatMap { SystemProcessInspector().snapshot(pid: $0.pid)?.tty } ?? "-"), directory \(s1.actualDirectory ?? "-")（\(s1.directorySource)）")
        // 只有“已指派”（argv 已传出）不算确认：须在 CLI 的记录中找到，或由 CLI 进程打开。
        check(category, "Native session ID", s1.nativeSessionID != nil && s1.nativeSessionEvidence != .assigned ? true : nil,
              "\(s1.nativeSessionID.map { "\($0)" } ?? "not known yet"), evidence \(s1.nativeSessionEvidence)")
        if kind == .claudeCode {
            check(category, "Guard evidence: registration matches the PID; sandbox is inferred from the guard chain (not measured)",
                  entry.hasSuffix("claude-guard") ? (s1.evidence.guardRegistered == true && s1.evidence.sandbox == .inferredFromGuardChain) : nil,
                  "guard registered \(s1.evidence.guardRegistered.map { $0 ? "yes" : "no" } ?? "no conclusion"), sandbox \(s1.evidence.sandbox)")
        }

        // 输入：英文与中文进入输入框，再全部删除（不按回车）
        let probe = "termharbor probe"
        for ch in probe { key(view, String(ch), String(ch), 0) }
        view.insertText("中文測試", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(1.5)
        let typedText = screenText(view)
        if let w = view.window { captureWindow(w, terminal: view, "agent-\(cli)-02-typed") }
        check(category, "Typed English and Chinese text appear in the TUI input box", typedText.contains(probe) && typedText.contains("中文測試"))
        for _ in 0..<(probe.count + 8) { key(view, "\u{7f}", "\u{7f}", 51); await pause(0.03) }
        await pause(1.0)
        let erased = screenText(view)
        check(category, "Backspace removes all input (nothing sent)", !erased.contains("termharbor") && !erased.contains("中文測試"))

        // 重绘：放大窗口、拖动侧栏
        let before = ptySize(view)
        nsWindow.setContentSize(NSSize(width: 1180, height: 720))
        window.split.setPosition(300, ofDividerAt: 0)
        await pause(2.0)
        let after = ptySize(view)
        let redrawn = screenText(view)
        if let w = view.window { captureWindow(w, terminal: view, "agent-\(cli)-03-resized") }
        check(category, "After resizing the window and sidebar the PTY size updates and the TUI redraws", before != nil && after != nil && before! != after! && redrawn.trimmingCharacters(in: .whitespacesAndNewlines).count > 40,
              "\(before.map { "\($0.0)×\($0.1)" } ?? "?") → \(after.map { "\($0.0)×\($0.1)" } ?? "?")")

        // 退出：输入框为空时连按两次 Ctrl+C
        for _ in 0..<2 { key(view, "\u{3}", "c", 8, .control); await pause(0.6) }
        var exited = await wait(10) { page.ended }
        if !exited { key(view, "\u{3}", "c", 8, .control); exited = await wait(10) { page.ended } }
        await refresh()
        let s2 = app.manager.registry.session(id: s0.id)
        if let w = view.window { captureWindow(w, terminal: view, "agent-\(cli)-04-exited") }
        check(category, "After Ctrl+C the session is exited with its exit status recorded and the screen kept", exited && s2?.status == .exited,
              s2.map { "\($0.status), exit code \($0.evidence.exitCode.map(String.init) ?? "-"), signal \($0.evidence.exitSignal.map(String.init) ?? "-")" } ?? "?")
        if !exited { app.close(sessionID: s0.id) }
    }

    // MARK: 真实历史只读统计（须用户授权后运行）

    /// 只读解析本机真实的 Claude / Codex / Grok 记录，只报告数量、耗时与缺失字段的计数，不输出任何标题或对话内容。
    func startHistory() {
        Task { @MainActor in
            try? fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
            let started = Date()
            let entries = await withCheckedContinuation { c in app.loadHistory { c.resume(returning: $0) } }
            let first = Date().timeIntervalSince(started)
            let again = Date()
            _ = await withCheckedContinuation { c in app.loadHistory { c.resume(returning: $0) } }
            let cached = Date().timeIntervalSince(again)
            for cli in CLIKind.allCases {
                let list = entries.filter { $0.cli == cli }
                check("history", "\(cli.displayName): conversations parsed", list.isEmpty ? nil : true,
                      "\(list.count); without directory \(list.filter { $0.cwd == nil }.count), without visible messages \(list.filter { $0.recent.isEmpty }.count), untitled \(list.filter { $0.title.isEmpty }.count)")
            }
            check("history", "First read takes < 10 s", first < 10, String(format: "%.2f s", first))
            check("history", "Second read (cached) takes < 1 s", cached < 1, String(format: "%.2f s", cached))
            finish(mode: "Real history, read-only counts (no conversation content)", file: "history-check-report.json")
        }
    }

    // MARK: 替身 TUI

    private func writeTUI() throws -> String {
        let dir = app.paths.root.appendingPathComponent("stand-in tui it's", isDirectory: true)
        control = dir.appendingPathComponent("control", isDirectory: true)
        logs = dir.appendingPathComponent("logs", isDirectory: true)
        try fm.createDirectory(at: control, withIntermediateDirectories: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("stand-in tui").path
        fm.createFile(atPath: path, contents: Data(#"""
        #!/usr/bin/python3
        # Stand-in TUI for the TermHarbor terminal check: not an agent, no network.
        import os, sys, tty, termios, signal, select, fcntl, struct, time
        HERE = os.path.dirname(os.path.abspath(__file__))
        PID = os.getpid()
        LOG = open(os.path.join(HERE, 'logs', '%d.log' % PID), 'a', buffering=1)
        CMD = os.path.join(HERE, 'control', '%d.cmd' % PID)
        FD = 0
        def size():
            r, c = struct.unpack('hh', fcntl.ioctl(FD, termios.TIOCGWINSZ, b'\0' * 4))
            return c, r
        signal.signal(signal.SIGWINCH, lambda *a: LOG.write('SIZE %d %d\n' % size()))
        signal.signal(signal.SIGINT, lambda *a: LOG.write('SIGINT\n'))
        out = sys.stdout.buffer
        def w(s):
            out.write(s.replace('\n', '\r\n').encode()); out.flush()
        COOKED = termios.tcgetattr(FD)
        LOG.write('START %d %d\n' % size())
        w('TermHarbor terminal-check stand-in TUI  pid=%d  tty=%s\n' % (PID, os.ttyname(FD)))
        tty.setraw(FD)
        mode = 'raw'
        def handle(cmd):
            global mode
            name, _, arg = cmd.partition(' ')
            if name == 'colors':
                w('\x1b[31mRED\x1b[0m \x1b[32mGREEN\x1b[0m \x1b[38;5;208mORANGE256\x1b[0m '
                  '\x1b[38;2;10;200;30mTRUECOLOR\x1b[0m \x1b[1mBOLD\x1b[0m \x1b[4mUNDER\x1b[0m \x1b[7mREVERSE\x1b[0m\n'
                  '\x1b[48;2;220;30;30m          \x1b[0m 中文寬字元ABC ✓\n')
            elif name == 'cursor':
                w('\x1b[2J\x1b[H')
                w('\x1b[5;10HAT-5-10\x1b[10;1HROW-10\x1b[3;3HXX\x1b[3;3HYY\x1b[8;1Hline-8-to-clear\x1b[8;1H\x1b[2KCLEARED-8\n')
            elif name == 'paste-on':
                w('\x1b[?2004h')
            elif name == 'paste-off':
                w('\x1b[?2004l')
            elif name == 'clear':
                w('\x1b[2J\x1b[3J\x1b[HAFTER-CLEAR\n')
            elif name == 'alt-on':
                w('\x1b[?1049h\x1b[2J\x1b[HALT-SCREEN-CONTENT\n')
            elif name == 'alt-off':
                w('\x1b[?1049l')
            elif name == 'redraw':
                n = int(arg)
                for i in range(n):
                    w('\x1b[H' + ''.join('frame %05d row %02d\x1b[K\n' % (i, r) for r in range(5)))
            elif name == 'flood':
                n = int(arg)
                chunk = []
                for i in range(n):
                    chunk.append('flood line %07d abcdefghijklmnopqrstuvwxyz 中文 0123456789\n' % i)
                    if len(chunk) == 500:
                        w(''.join(chunk)); chunk = []
                w(''.join(chunk) + 'FLOOD-END\n')
            elif name == 'spin':
                n = int(arg)
                for i in range(n):
                    w('\rprogress %06d' % i)
                w('\nSPIN-END\n')
            elif name == 'tick':
                for i in range(int(arg)):
                    w('tick %03d\n' % i); time.sleep(0.1)
                w('TICK-END\n')
            elif name == 'mark':
                w(arg + '\n')
            elif name == 'bgjob':
                import subprocess
                p = subprocess.Popen(['/bin/sleep', '300'], preexec_fn=os.setpgrp)   # another process group, same controlling terminal
                LOG.write('BG %d\n' % p.pid)
            elif name == 'cooked':
                termios.tcsetattr(FD, termios.TCSANOW, COOKED); mode = 'cooked'
            elif name == 'exit':
                termios.tcsetattr(FD, termios.TCSANOW, COOKED)
                LOG.write('DONE exit\n'); sys.exit(int(arg))
            elif name == 'kill':
                LOG.write('DONE kill\n'); os.kill(PID, signal.SIGKILL)
            LOG.write('DONE %s\n' % name)
        while True:
            try:
                r, _, _ = select.select([FD], [], [], 0.05)
            except InterruptedError:
                continue
            if r:
                data = os.read(FD, 4096)
                if not data:
                    LOG.write('EOF\n'); termios.tcsetattr(FD, termios.TCSANOW, COOKED); sys.exit(0)
                LOG.write('IN %s\n' % data.hex())
            if os.path.exists(CMD):
                with open(CMD) as f: cmd = f.read().strip()
                os.remove(CMD)
                handle(cmd)
        """#.utf8), attributes: [.posixPermissions: 0o755])
        return path
    }

    // MARK: 流程

    private func run() async throws {
        try fm.createDirectory(at: reportDir, withIntermediateDirectories: true)
        app.confirm = { _, _, _ in true }
        let tuiPath = try writeTUI()
        note("Current keyboard input source", currentInputSource())

        let profile = try app.saveProfile(id: nil, draft: ProfileDraft(name: "Stand-in TUI", cli: .claudeCode, entry: tuiPath))
        delegate.open(profile: profile)
        guard let window = delegate.sessionWindows[profile.id] else { check("environment", "open the terminal window", false); return }
        window.window?.setContentSize(NSSize(width: 980, height: 600))
        window.window?.makeKeyAndOrderFront(nil)

        func newTUI(_ index: Int) async -> TUI? {
            if index > 0 { window.addSession(); await settle() }
            _ = await wait(30) { app.sessions(profileID: profile.id).count > index && app.sessions(profileID: profile.id)[index].process != nil }
            await refresh()
            let sessions = app.sessions(profileID: profile.id)
            guard sessions.count > index, let pid = sessions[index].process?.pid, let page = window.page(for: sessions[index]) else { return nil }
            _ = await wait(10) { log(TUI(page: page, session: sessions[index], pid: pid)).contains { $0.hasPrefix("START") } }
            return TUI(page: page, session: sessions[index], pid: pid)
        }
        guard let a = await newTUI(0) else { check("environment", "launch the stand-in TUI", false); return }
        check("process", "Stand-in TUI launched through the real pipeline (login shell → helper → launcher)", a.session.status == .running && a.session.evidence.helperStarted,
              "pid=\(a.pid) tty=\(a.page.tty)")
        _ = await wait(5) { screenText(a.view).contains("terminal-check stand-in TUI") }
        let banner = screenText(a.view)
        check("rendering", "The terminal shows the program's ASCII output", banner.contains("TermHarbor terminal-check stand-in TUI") && banner.contains("pid=\(a.pid)"),
              banner.split(separator: "\n").first.map(String.init) ?? "")

        // 1. 输入：英文、退格、方向键、组合键、回车、Tab、Esc
        var mark = log(a).count
        for (ch, code) in [("a", UInt16(0)), ("b", 11), ("c", 8)] { key(a.view, ch, ch, code) }
        key(a.view, "\u{7f}", "\u{7f}", 51)                                       // 退格
        key(a.view, String(UnicodeScalar(NSUpArrowFunctionKey)!), String(UnicodeScalar(NSUpArrowFunctionKey)!), 126, [.function, .numericPad])
        key(a.view, String(UnicodeScalar(NSDownArrowFunctionKey)!), String(UnicodeScalar(NSDownArrowFunctionKey)!), 125, [.function, .numericPad])
        key(a.view, String(UnicodeScalar(NSRightArrowFunctionKey)!), String(UnicodeScalar(NSRightArrowFunctionKey)!), 124, [.function, .numericPad])
        key(a.view, String(UnicodeScalar(NSLeftArrowFunctionKey)!), String(UnicodeScalar(NSLeftArrowFunctionKey)!), 123, [.function, .numericPad])
        await pause(0.6)
        let typed = input(a, after: mark)
        check("input", "Letters a b c arrive unchanged", Array(typed.prefix(3)) == Array("abc".utf8), hex(typed))
        check("input", "Backspace sends 0x7f", typed.count > 3 && typed[3] == 0x7f, hex(typed))
        let arrows: [UInt8] = Array(typed.dropFirst(4))
        let normal: [UInt8] = [0x1b, 0x5b, 0x41, 0x1b, 0x5b, 0x42, 0x1b, 0x5b, 0x43, 0x1b, 0x5b, 0x44]
        check("input", "Arrow keys ↑↓→← send ESC [ A/B/C/D", arrows == normal, hex(arrows))

        mark = log(a).count
        key(a.view, "\u{1}", "a", 0, .control)    // Ctrl+A
        key(a.view, "\u{5}", "e", 14, .control)   // Ctrl+E
        key(a.view, "\u{15}", "u", 32, .control)  // Ctrl+U
        key(a.view, "\u{c}", "l", 37, .control)   // Ctrl+L
        key(a.view, "\t", "\t", 48)               // Tab
        key(a.view, "\u{1b}", "\u{1b}", 53)       // Esc
        key(a.view, "\r", "\r", 36)               // 回车
        key(a.view, "\u{3}", "c", 8, .control)    // Ctrl+C（原始模式下应作为 0x03 送达，不产生信号）
        await pause(0.6)
        let combos = input(a, after: mark)
        check("input", "Ctrl+A/E/U/L, Tab, Esc, Return and raw-mode Ctrl+C send their control characters",
              combos == [0x01, 0x05, 0x15, 0x0c, 0x09, 0x1b, 0x0d, 0x03], hex(combos))

        // 2. 输入法：经 NSTextInputClient 的组字（marked text）与提交
        mark = log(a).count
        a.view.window?.makeFirstResponder(a.view)
        let noReplacement = NSRange(location: NSNotFound, length: 0)
        for preedit in ["ㄓㄨㄥ", "zhong wen"] {
            a.view.setMarkedText(preedit, selectedRange: NSRange(location: preedit.utf16.count, length: 0),
                                 replacementRange: noReplacement)
        }
        let anchor = a.view.firstRect(forCharacterRange: a.view.markedRange(), actualRange: nil)
        let visible = a.view.window?.convertToScreen(a.view.convert(a.view.visibleRect, to: nil))
        check("input", "Marked text supplies an on-screen candidate anchor inside the terminal",
              a.view.hasMarkedText() && !anchor.isEmpty && visible?.intersects(anchor) == true)
        await pause(0.3)
        let duringComposition = input(a, after: mark)
        let selected = "中文，句號。"
        a.view.insertText(selected, replacementRange: noReplacement)
        await pause(0.5)
        let committed = input(a, after: mark)
        check("input", "Preedit sends no bytes; committing sends Chinese and full-width punctuation exactly once",
              duringComposition.isEmpty && !a.view.hasMarkedText() && committed == Array(selected.utf8), hex(committed))
        mark = log(a).count
        key(a.view, "\r", "\r", 36)
        await pause(0.3)
        check("input", "A separate Return after the text commit sends one carriage return",
              input(a, after: mark) == [0x0d])
        check("input", "Real Chinese input method (switching input sources, candidate window)", nil, "Needs an on-screen check with a real input method; this check only uses SwiftTerm's NSTextInputClient interface")

        // 3. 渲染：颜色、宽字元
        await command(a, "colors")
        let afterColors = screenText(a.view)
        check("rendering", "Color line and wide Chinese characters are correct", afterColors.contains("RED GREEN ORANGE256 TRUECOLOR BOLD UNDER REVERSE") && afterColors.contains("中文寬字元ABC ✓"))
        if let rep = capture(a.view, "terminal-01-colors") {
            let look = TerminalLook.current
            let red = look.palette.count == 16 ? look.palette[1] : NSColor.red
            let truecolor = NSColor(srgbRed: 10 / 255, green: 200 / 255, blue: 30 / 255, alpha: 1)
            let block = NSColor(srgbRed: 220 / 255, green: 30 / 255, blue: 30 / 255, alpha: 1)
            let counts = (pixels(rep, near: red, tolerance: 0.2, excluding: block), pixels(rep, near: truecolor, tolerance: 0.2), pixels(rep, near: block, tolerance: 0.05))
            check("rendering", "The terminal view actually draws ANSI red text, true-color green text and a true-color red block (pixel check)",
                  counts.0 > 10 && counts.1 > 10 && counts.2 > 200,
                  "ANSI red \(counts.0) px, true-color green \(counts.1), red block \(counts.2)")
        } else {
            check("rendering", "Terminal view drawing (pixel check)", false, "could not capture the terminal view")
        }

        // 4. 光标定位、清行、清屏
        await command(a, "cursor")
        let cursorText = screenText(a.view).components(separatedBy: "\n")
        let row5 = cursorText.count > 4 ? cursorText[4] : ""
        let row3 = cursorText.count > 2 ? cursorText[2] : ""
        let row8 = cursorText.count > 7 ? cursorText[7] : ""
        check("rendering", "Cursor positioning (CUP) writes to the given cell; overwrite and erase-line (EL) are correct",
              row5.hasPrefix(String(repeating: " ", count: 9) + "AT-5-10") && row3.hasPrefix("  YY") && row8.hasPrefix("CLEARED-8") && !row8.contains("line-8"),
              "row 3 \"\(row3)\" row 5 \"\(row5)\" row 8 \"\(row8)\"")
        _ = capture(a.view, "terminal-02-cursor")
        await command(a, "clear")
        let cleared = screenText(a.view)
        check("rendering", "After clear screen (ED 2/3) only new content remains", cleared.contains("AFTER-CLEAR") && !cleared.contains("AT-5-10") && !cleared.contains("TRUECOLOR"),
              cleared.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80).description)

        // 5. 备用屏幕
        await command(a, "mark MAIN-SCREEN-MARK")
        await command(a, "alt-on")
        let alt = screenText(a.view)
        _ = capture(a.view, "terminal-03-alternate")
        await command(a, "alt-off")
        let restored = screenText(a.view)
        check("rendering", "Alternate screen (1049) shows only its content and restores the main screen on exit",
              alt.contains("ALT-SCREEN-CONTENT") && !alt.contains("MAIN-SCREEN-MARK") && restored.contains("MAIN-SCREEN-MARK") && !restored.contains("ALT-SCREEN-CONTENT"))

        // 6. 重绘、快速刷新、大量输出（同时测主线程最长停顿）
        var longestStall = 0.0
        var last = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            let now = Date()
            longestStall = max(longestStall, now.timeIntervalSince(last))
            last = now
        }
        RunLoop.main.add(timer, forMode: .common)
        var started = Date()
        await command(a, "redraw 2000", timeout: 60)
        let redrawTime = Date().timeIntervalSince(started)
        let redrawn = screenText(a.view)
        check("rendering", "After 2000 in-place redraws the last frame shows with no leftovers",
              redrawn.contains("frame 01999 row 00") && redrawn.contains("frame 01999 row 04") && !redrawn.contains("frame 01998"),
              String(format: "%.2f s", redrawTime))
        started = Date()
        await command(a, "spin 20000", timeout: 60)
        let spinTime = Date().timeIntervalSince(started)
        let spun = screenText(a.view)
        check("rendering", "After 20000 fast carriage-return updates the final value shows", spun.contains("progress 019999") && spun.contains("SPIN-END"), String(format: "%.2f s", spinTime))
        started = Date()
        let floodDone = await command(a, "flood 100000", timeout: 120)
        let floodTime = Date().timeIntervalSince(started)
        await pause(0.5)
        let flooded = screenText(a.view)
        timer.invalidate()
        check("performance", "Flooding 100000 lines (about 7 MB) completes with the last lines correct",
              floodDone && flooded.contains("flood line 0099999") && flooded.contains("FLOOD-END"), String(format: "%.1f s", floodTime))
        check("performance", "Longest main-thread stall during output < 1 s (UI does not freeze)", longestStall < 1.0, String(format: "%.0f ms", longestStall * 1000))
        _ = capture(a.view, "terminal-04-after-flood")

        // 7. 滚轮：大量输出后向上滚动进入回滚区
        let bottom = a.view.scrollPosition
        if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 30, wheel2: 0, wheel3: 0), let ev = NSEvent(cgEvent: cg) {
            a.view.scrollWheel(with: ev)
        }
        await pause(0.4)
        let scrolled = a.view.scrollPosition
        check("input", "Scrolling up with the wheel enters the scrollback", a.view.canScroll && scrolled < bottom, String(format: "position %.4f → %.4f", bottom, scrolled))
        _ = capture(a.view, "terminal-05-scrolled")
        await command(a, "mark SCROLL-BACK-TO-BOTTOM")
        a.view.scroll(toPosition: 1)

        // 8. 复制与粘贴（临时使用系统剪贴板，结束后恢复）
        let pasteboard = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
        }
        await command(a, "clear")
        await command(a, "mark COPY-ME-复制")
        a.view.selectAll()
        a.view.copy(self)
        a.view.selectNone()
        let copied = pasteboard.string(forType: .string) ?? ""
        check("input", "Select all and copy to the clipboard", copied.contains("COPY-ME-复制"), copied.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60).description)
        pasteboard.clearContents()
        let multiline = "第一行，中文。\n第二行！"
        await command(a, "paste-on")
        pasteboard.setString(multiline, forType: .string)
        mark = log(a).count
        a.view.paste(self)
        await pause(0.5)
        let pasted = input(a, after: mark)
        let expectedPaste = "\u{1b}[200~" + multiline + "\u{1b}[201~"
        check("input", "Bracketed paste preserves two Chinese lines without a trailing Return",
              pasted == Array(expectedPaste.utf8), hex(pasted))
        await command(a, "paste-off")
        pasteboard.clearContents()
        if !saved.isEmpty {
            pasteboard.writeObjects(saved.map { types in
                let item = NSPasteboardItem()
                for (t, d) in types { item.setData(d, forType: t) }
                return item
            })
        }
        check("environment", "Clipboard restored to its contents before the test", saved.isEmpty || pasteboard.pasteboardItems?.count == saved.count)

        // 9. PTY 尺寸：改窗口大小、拖侧栏
        func sizeLines() -> [String] { log(a).filter { $0.hasPrefix("SIZE ") || $0.hasPrefix("START ") } }
        let before = ptySize(a.view)
        window.window?.setContentSize(NSSize(width: 1180, height: 720))
        await pause(1.0)
        let bigger = ptySize(a.view)
        let lastReported = sizeLines().last ?? ""
        check("PTY", "Enlarging the window grows the PTY; the program gets SIGWINCH and reads the same size",
              before != nil && bigger != nil && bigger!.0 > before!.0 && bigger!.1 > before!.1 && lastReported == "SIZE \(bigger!.0) \(bigger!.1)",
              "\(before.map { "\($0.0)×\($0.1)" } ?? "?") → \(bigger.map { "\($0.0)×\($0.1)" } ?? "?"); program: \(lastReported)")
        window.split.setPosition(360, ofDividerAt: 0)
        await pause(1.0)
        let narrower = ptySize(a.view)
        let reportedAfterSplit = sizeLines().last ?? ""
        check("PTY", "Widening the sidebar reduces columns, keeps rows, and the program gets the new size",
              bigger != nil && narrower != nil && narrower!.0 < bigger!.0 && narrower!.1 == bigger!.1 && reportedAfterSplit == "SIZE \(narrower!.0) \(narrower!.1)",
              "\(bigger.map { "\($0.0)×\($0.1)" } ?? "?") → \(narrower.map { "\($0.0)×\($0.1)" } ?? "?"); program: \(reportedAfterSplit)")
        await command(a, "mark AFTER-RESIZE")
        let resizedText = screenText(a.view)
        check("PTY", "After resizing, content stays readable and new output works", resizedText.contains("AFTER-RESIZE") && resizedText.contains("COPY-ME-复制"))
        _ = capture(a.view, "terminal-06-resized")
        window.split.setPosition(200, ofDividerAt: 0)
        window.window?.setContentSize(NSSize(width: 980, height: 600))
        await pause(0.8)

        // 10. 多页：切换后进程继续运行、画面保留、焦点在可见页
        guard let b = await newTUI(1) else { check("process", "launch a second stand-in TUI", false); return }
        await command(b, "mark PAGE-B-MARK")
        window.display(a.page)
        fm.createFile(atPath: control.appendingPathComponent("\(b.pid).cmd").path, contents: Data("tick 20".utf8))   // B 在后台输出
        await pause(0.3)
        let focusOnA = window.window?.firstResponder === a.view && !a.view.isHidden && b.view.isHidden
        _ = await wait(10) { log(b).contains("DONE tick") }
        await pause(0.3)
        window.display(b.page)
        await pause(0.3)
        let bText = screenText(b.view)
        let aText = screenText(a.view)
        check("process", "Switching pages focuses the visible page; hidden pages keep running and keep their output",
              focusOnA && window.window?.firstResponder === b.view && bText.contains("tick 019") && bText.contains("TICK-END") && bText.contains("PAGE-B-MARK")
              && aText.contains("AFTER-RESIZE") && !aText.contains("PAGE-B-MARK"))

        // 11. Ctrl+C / Ctrl+D（行模式）、正常与异常退出
        await command(b, "cooked")
        mark = log(b).count
        key(b.view, "\u{3}", "c", 8, .control)
        _ = await wait(3) { log(b).dropFirst(mark).contains("SIGINT") }
        check("process", "In line mode Ctrl+C sends SIGINT to the foreground program", log(b).dropFirst(mark).contains("SIGINT"))
        key(b.view, "\u{4}", "d", 2, .control)
        let eof = await wait(5) { log(b).contains("EOF") }
        _ = await wait(10) { app.manager.registry.session(id: b.session.id)?.status == .exited }
        await refresh()
        let bState = app.manager.registry.session(id: b.session.id)
        check("process", "Ctrl+D at line start sends EOF and the program exits normally (exit code 0)", eof && bState?.status == .exited && bState?.evidence.exitCode == 0,
              "\(bState.map { "\($0.status), exit code \($0.evidence.exitCode.map(String.init) ?? "-")" } ?? "?")")

        guard let c = await newTUI(2), let d = await newTUI(3) else { check("process", "launch the third and fourth stand-in TUIs", false); return }
        await command(c, "mark PAGE-C-LAST-OUTPUT")
        await command(d, "mark PAGE-D-LAST-OUTPUT")
        fm.createFile(atPath: control.appendingPathComponent("\(c.pid).cmd").path, contents: Data("exit 3".utf8))
        fm.createFile(atPath: control.appendingPathComponent("\(d.pid).cmd").path, contents: Data("kill".utf8))
        _ = await wait(15) {
            [c, d].allSatisfy { t in
                guard let s = app.manager.registry.session(id: t.session.id) else { return false }
                return s.status != .running && s.status != .pending && s.status != .dispatched
            }
        }
        await refresh()
        let cState = app.manager.registry.session(id: c.session.id)
        let dState = app.manager.registry.session(id: d.session.id)
        check("process", "An abnormal exit (exit code 3) is recorded", cState?.evidence.exitCode == 3, describe(cState))
        check("process", "Termination by signal (SIGKILL) is recorded", dState?.evidence.exitSignal == 9, describe(dState))
        let cPage = window.page(for: cState ?? c.session)
        let dPage = window.page(for: dState ?? d.session)
        check("process", "After exits each page keeps its own last screen and is marked ended, without mix-ups",
              cPage.map { screenText($0.view) }?.contains("PAGE-C-LAST-OUTPUT") == true && dPage.map { screenText($0.view) }?.contains("PAGE-D-LAST-OUTPUT") == true
              && cPage.map { screenText($0.view) }?.contains("PAGE-D-LAST-OUTPUT") == false
              && [cState, dState].allSatisfy { $0.map { SessionPresentation.badge($0) } == L("Ended") || $0.map { SessionPresentation.badge($0) } == L("Failed") },
              [cState, dState].map { $0.map { SessionPresentation.badge($0) } ?? "?" }.joined(separator: ", "))
        let aState = app.manager.registry.session(id: a.session.id)
        check("process", "Exits of other pages do not affect running pages", aState?.status == .running)
        if let cPage, let w = window.window { window.display(cPage); await pause(0.4); captureWindow(w, terminal: cPage.view, "terminal-07-window-after-exits") }

        // 12. 安全失败行为（全部为替身：不运行真实 claude-guard，不联网）
        let safety = app.paths.root.appendingPathComponent("safety-stand-ins", isDirectory: true)
        let failingGuardDir = safety.appendingPathComponent("egress-fails", isDirectory: true)
        let passingGuardDir = safety.appendingPathComponent("egress-passes", isDirectory: true)
        try fm.createDirectory(at: failingGuardDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: passingGuardDir, withIntermediateDirectories: true)
        // 名称与真实 claude-guard 相同，以触发同样的失败原因映射；同目录放一个名为 claude 的替身，用来确认不会被改用。
        let failingGuard = failingGuardDir.appendingPathComponent("claude-guard").path
        fm.createFile(atPath: failingGuard, contents: Data("""
        #!/bin/sh
        # Stand-in: simulates a claude-guard egress check failure (the real script exits 69 without starting claude).
        printf 'stand-in claude-guard: egress check failed\n' >&2
        exit 69
        """.utf8), attributes: [.posixPermissions: 0o755])
        try? fm.copyItem(atPath: "/bin/sleep", toPath: failingGuardDir.appendingPathComponent("claude").path)
        // 通过的替身：exec 到同目录名为 claude 的二进制（/bin/sleep 的副本），用来观察证据链而不启动真实 Claude。
        let passingGuard = passingGuardDir.appendingPathComponent("claude-guard").path
        fm.createFile(atPath: passingGuard, contents: Data("""
        #!/bin/sh
        # Stand-in: no egress check, no registration, no Seatbelt; exec the stand-in claude (a copy of /bin/sleep).
        exec "${0%/*}/claude" 120
        """.utf8), attributes: [.posixPermissions: 0o755])
        let standInClaude = passingGuardDir.appendingPathComponent("claude").path
        try? fm.copyItem(atPath: "/bin/sleep", toPath: standInClaude)
        // 复制出的系统二进制会被 macOS 拒绝执行，需改为本机临时签名。
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", standInClaude]
        try? sign.run()
        sign.waitUntilExit()

        func launch(_ name: String, _ entry: String) async throws -> (LaunchProfile, ManagedSession?) {
            let p = try app.saveProfile(id: nil, draft: ProfileDraft(name: name, cli: .claudeCode, entry: entry))
            delegate.open(profile: p)
            await settle()
            _ = await wait(30) {
                guard let s = app.sessions(profileID: p.id).first else { return false }
                return s.status != .pending && s.status != .dispatched
            }
            _ = await wait(10) { app.sessions(profileID: p.id).first.map { $0.status != .running } ?? true }   // 失败的替身会很快结束
            await refresh()
            return (p, app.manager.registry.all().first { $0.profileID == p.id })
        }
        let (failProfile, failed) = try await launch("Stand-in guard fails", failingGuard)
        let failedReason: String = { if case .failed(let r)? = failed?.status { return r }; return "" }()
        let allForFail = app.manager.registry.all().filter { $0.profileID == failProfile.id }
        let claudeRunning = SystemProcessInspector().userProcesses().contains { pid in
            SystemProcessInspector().arguments(pid: pid)?.first?.hasPrefix(failingGuardDir.path) == true
        }
        check("safety", "A guard failure (exit code 69) is reported with its reason",
              failedReason.contains("exit code 69") && failedReason.contains("egress check failed") && failed.map { SessionPresentation.badge($0) } == L("Failed"), failedReason)
        check("safety", "After a guard failure there is no fallback to plain claude and no retry (one launch, no stand-in claude process)",
              allForFail.count == 1 && failed?.evidence.cliObserved == false && !claudeRunning,
              "sessions \(allForFail.count), CLI process seen: \(failed?.evidence.cliObserved == true ? "yes" : "no")")

        // 唯一的页已失败：从首页再次打开该配置时新建一页（失败页不算进行中）。
        delegate.open(profile: failProfile)
        await settle()
        _ = await wait(15) { app.manager.registry.all().filter { $0.profileID == failProfile.id }.count == 2 }
        check("process", "When the only page has failed, reopening the profile from home creates a new page", app.manager.registry.all().filter { $0.profileID == failProfile.id }.count == 2)

        let (_, chain) = try await launch("Stand-in guard passes", passingGuard)
        _ = await wait(10) { chain.flatMap { app.manager.registry.session(id: $0.id) }?.evidence.cliObserved == true }
        await refresh()
        let chainNow = chain.flatMap { app.manager.registry.session(id: $0.id) }
        check("safety", "Launch-chain evidence is honest: claude seen, but without a guard registration no sandbox is inferred",
              chainNow?.status == .running && chainNow?.evidence.helperStarted == true && chainNow?.evidence.cliObserved == true
              && chainNow?.evidence.guardRegistered != true && chainNow?.evidence.sandbox == LaunchEvidence.Sandbox.none,
              chainNow.map { "status \($0.status), guard registered \($0.evidence.guardRegistered.map { $0 ? "yes" : "no" } ?? "no conclusion"), sandbox \($0.evidence.sandbox)" } ?? "?")

        // 命令名与 Terminal 一样在登录环境的 PATH 中查找：找不到时该页以退出码 127 失败，不改用其他命令。
        var missing: ManagedSession?
        if let p = try? app.saveProfile(id: nil, draft: ProfileDraft(name: "Missing launcher", cli: .claudeCode, entry: "termharbor-no-such-cli-\(UUID().uuidString.prefix(8))")) {
            let result: Result<ManagedSession, Error> = await withCheckedContinuation { c in app.createSession(snapshot: p) { c.resume(returning: $0) } }
            if case .success(let s) = result {
                _ = await wait(15) { if case .failed = app.manager.registry.session(id: s.id)?.status { return true } else { return false } }
                missing = app.manager.registry.session(id: s.id)
            }
        }
        let missingFailed: Bool = { if case .failed = missing?.status { return true } else { return false } }()
        check("safety", "A missing command fails its page with exit code 127, with no substitute command",
              missingFailed && missing?.evidence.exitCode == 127 && missing?.evidence.cliObserved != true,
              missing.map { "\($0.status), exit code \($0.evidence.exitCode.map(String.init) ?? "-")" } ?? "no session")
        check("safety", "Real claude-guard egress check, Seatbelt enforcement and proxy allow-list", nil, "Needs a real Claude with network access and separate user authorization")

        // 关闭运行中的页：其中另一进程组的后台作业也随之结束
        await command(a, "bgjob")
        let bgPID = log(a).last { $0.hasPrefix("BG ") }.flatMap { Int32($0.dropFirst(3)) }
        let bgAlive = bgPID.map { kill($0, 0) == 0 } ?? false
        app.close(sessionID: a.session.id)
        _ = await wait(8) { bgPID.map { kill($0, 0) != 0 } ?? false }
        check("process", "Closing a page also ends background jobs in another process group", bgAlive && bgPID.map { kill($0, 0) != 0 } == true,
              "background job PID \(bgPID.map(String.init) ?? "-"), alive before close: \(bgAlive ? "yes" : "no")")

        // 收尾：结束仍在运行的页
        for s in app.manager.registry.all() where SessionPresentation.canClose(s) { app.close(sessionID: s.id) }
        _ = await wait(15) { !app.manager.registry.all().contains { $0.status == .running } }
        await refresh()
        check("process", "Cleanup: every page created by the check has ended", !app.manager.registry.all().contains { $0.status == .running })
    }

    private func describe(_ s: ManagedSession?) -> String {
        guard let s else { return "?" }
        return "\(s.status), exit code \(s.evidence.exitCode.map(String.init) ?? "-"), signal \(s.evidence.exitSignal.map(String.init) ?? "-"), badge \"\(SessionPresentation.badge(s))\""
    }

    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }

    private func finish(mode: String = "Real embedded terminal (SwiftTerm) + real launch pipeline + real key events (stand-in TUI, no network)",
                        file: String = "terminal-check-report.json") {
        struct Report: Encodable { let mode: String; let checks: [Check] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let report = Report(mode: mode, checks: checks)
        try? encoder.encode(report).write(to: reportDir.appendingPathComponent(file))
        let failed = checks.filter { $0.result == "failed" }.count
        print("Total \(checks.count) checks, \(failed) failed. Report: \(reportDir.path)")
        exit(failed == 0 ? 0 : 1)
    }
}
