import AppKit
import SwiftTerm
import TermHarborCore

/// 某一配置的终端窗口（A 版布局，见 archive/ui-demo/design-previews）：
/// 左侧管理栏（“終端視窗”、配置名 + “＋”、单行终端页列表、底部当前路径，可拖宽 176–390、可收合），
/// 右侧标题栏显示 CLI 名称，下方为内嵌终端页（SwiftTerm）。
/// 按钮全部经 AppController 调用真实的会话管理器；“＋”直接以本配置新建，点击列表切换终端页（不重新启动）。
final class SessionWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                     NSMenuDelegate, NSSplitViewDelegate {
    static let sidebarColor = NSColor(srgbRed: 28 / 255, green: 30 / 255, blue: 32 / 255, alpha: 1)
    /// 标题列（红黄绿按钮、「終端視窗」、收合按钮、CLI 名称所在的最上方一条）：白底深色字（用户要求）。
    /// 记住侧栏宽度与窗口位置（写入用户默认设置）。自检与终端检查关闭，避免改动用户自己的布局。
    static var persistLayout = true
    static let titleStripColor = NSColor.white
    static let titleTextColor = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
    static let selectedColor = NSColor(srgbRed: 0.176, green: 0.239, blue: 0.216, alpha: 1)

    let app: AppController
    let snapshot: LaunchProfile
    var showLauncher: () -> Void = {}
    var onClose: () -> Void = {}

    let table = NSTableView()
    private(set) var addButton: NSButton!
    let toggle = NSButton()
    let split = TitledSplitView()
    let side = NSView()
    let host = NSView()
    /// 打开文件树的按钮，位于标题条中收合按钮的左侧。
    let filesButton = NSButton()
    private(set) lazy var filePanel = FileTreePanel(app: app, profile: { [weak self] in self?.currentProfile })
    private var panelVisible: NSLayoutConstraint!
    private var panelHidden: NSLayoutConstraint!
    private let groupLabel = NSTextField.label("", font: .systemFont(ofSize: 13, weight: .semibold))
    private let cliLabel = NSTextField.label("", font: .systemFont(ofSize: 12, weight: .medium))
    let pathLabel = NSTextField.label("", font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: Theme.muted)
    let placeholder = NSTextField.label("", font: Theme.bodyFont, color: Theme.muted)
    private(set) var sessions: [ManagedSession] = []
    private(set) var selectedID: UUID?
    private var lastWidth: CGFloat = 200
    private var message: (text: String, token: Int)?
    private var messageToken = 0

    init(app: AppController, profile: LaunchProfile) {
        self.app = app
        self.snapshot = profile
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // 窗口本身用浅色外观：标题栏的边框与红黄绿按钮与 Terminal.app 的白色标题栏一致（深色外观会在白色标题栏外描一圈深色边）。
        // 窗口内容（左栏、终端、菜单、对话框以外的视图）仍为深色。
        window.appearance = NSAppearance(named: .aqua)
        window.contentView?.appearance = Theme.dark
        window.minSize = NSSize(width: 560, height: 300)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        if Self.persistLayout { window.setFrameAutosaveName("TermHarborWindow-\(profile.id.uuidString)") }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(reload), name: AppController.sessionsChanged, object: nil)
        center.addObserver(self, selector: #selector(reload), name: AppController.profilesChanged, object: nil)
        center.addObserver(forName: AppController.message, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            if let profile = note.userInfo?["profileID"] as? UUID, profile != self.snapshot.id { return }
            self.showStatus(note.userInfo?["text"] as? String ?? "")
        }
        reload()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var currentProfile: LaunchProfile? { app.profile(id: snapshot.id) }
    var problem: String? { SessionPresentation.profileProblem(snapshot: snapshot, current: currentProfile) }

    // MARK: 布局

    private func build() {
        guard let window else { return }
        let content = window.contentView!
        // 终端区使用 Terminal 描述档的背景色；左栏为深灰；右侧标题栏略浅。
        content.wantsLayer = true
        content.layer?.backgroundColor = TerminalLook.current.background.withAlphaComponent(1).cgColor
        side.wantsLayer = true
        side.layer?.backgroundColor = Self.sidebarColor.cgColor
        let right = NSView()
        let strip = NSView()
        strip.wantsLayer = true
        strip.layer?.backgroundColor = Self.titleStripColor.cgColor
        // 左栏顶部同样是白色标题列，与右侧标题条连成一条。
        let sideStrip = NSView()
        sideStrip.wantsLayer = true
        sideStrip.layer?.backgroundColor = Self.titleStripColor.cgColor

        let title = NSTextField.label(L("Terminal Window"), font: .systemFont(ofSize: 12, weight: .medium), color: Self.titleTextColor)
        cliLabel.textColor = Self.titleTextColor
        toggle.contentTintColor = Self.titleTextColor
        toggle.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: L("Collapse or expand the sidebar"))
        toggle.isBordered = false
        toggle.target = self
        toggle.action = #selector(toggleSide)
        toggle.toolTip = L("Collapse or expand the sidebar")
        // 不用标题栏附件（NSTitlebarAccessoryViewController）：加了附件后系统会自己绘制标题栏背景，盖住下面的标题列颜色。
        // 收合按钮直接放在右侧标题条中。

        addButton = NSButton(title: "＋", target: self, action: #selector(addSession))
        addButton.isBordered = false
        addButton.attributedTitle = NSAttributedString(string: "＋", attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: Theme.muted])
        addButton.setAccessibilityLabel(L("New Terminal Page"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("session"))
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 31
        table.intercellSpacing = .zero
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        pathLabel.lineBreakMode = .byTruncatingHead
        placeholder.alignment = .center
        placeholder.maximumNumberOfLines = 3

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(side)
        split.addArrangedSubview(right)
        // 侧栏略高于终端（窗口缩放时终端先变），但必须低于拖动分隔线的优先级 490，否则拖不动（见 NSSplitView.h）。
        split.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)
        split.pin(to: content)
        for v in [sideStrip, title, groupLabel, addButton!, scroll, pathLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            side.addSubview(v)
        }
        filesButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: L("Project Files"))
        filesButton.isBordered = false
        filesButton.contentTintColor = Self.titleTextColor
        filesButton.target = self
        filesButton.action = #selector(toggleFiles)
        filesButton.toolTip = L("Project files and conversations")
        filesButton.setButtonType(.pushOnPushOff)
        filePanel.isHidden = true
        for v in [strip, cliLabel, toggle, filesButton, host, placeholder, filePanel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            right.addSubview(v)
        }
        NSLayoutConstraint.activate([
            sideStrip.leadingAnchor.constraint(equalTo: side.leadingAnchor), sideStrip.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            sideStrip.topAnchor.constraint(equalTo: side.topAnchor), sideStrip.heightAnchor.constraint(equalToConstant: 35),
            title.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 77),
            title.centerYAnchor.constraint(equalTo: side.topAnchor, constant: 17),
            title.trailingAnchor.constraint(lessThanOrEqualTo: side.trailingAnchor, constant: -8),
            groupLabel.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 14),
            groupLabel.topAnchor.constraint(equalTo: side.topAnchor, constant: 50),
            groupLabel.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -6),
            addButton.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -10),
            addButton.centerYAnchor.constraint(equalTo: groupLabel.centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 24),
            scroll.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 7),
            scroll.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -7),
            scroll.topAnchor.constraint(equalTo: groupLabel.bottomAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: pathLabel.topAnchor, constant: -12),
            pathLabel.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 13),
            pathLabel.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -10),
            pathLabel.bottomAnchor.constraint(equalTo: side.bottomAnchor, constant: -11),
            strip.leadingAnchor.constraint(equalTo: right.leadingAnchor), strip.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            strip.topAnchor.constraint(equalTo: right.topAnchor), strip.heightAnchor.constraint(equalToConstant: 35),
            cliLabel.centerXAnchor.constraint(equalTo: right.centerXAnchor),
            cliLabel.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            toggle.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -10),
            filesButton.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -4),
            filesButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            filesButton.widthAnchor.constraint(equalToConstant: 28), filesButton.heightAnchor.constraint(equalToConstant: 24),
            filePanel.topAnchor.constraint(equalTo: strip.bottomAnchor),
            filePanel.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            filePanel.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            filePanel.widthAnchor.constraint(equalToConstant: 300),
            toggle.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            toggle.widthAnchor.constraint(equalToConstant: 28), toggle.heightAnchor.constraint(equalToConstant: 24),
            host.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 4),
            host.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: 2), host.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: host.centerXAnchor), placeholder.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -40),
        ])
        panelHidden = host.trailingAnchor.constraint(equalTo: right.trailingAnchor)
        panelVisible = host.trailingAnchor.constraint(equalTo: filePanel.leadingAnchor)
        panelHidden.isActive = true
        column.width = 186
        content.layoutSubtreeIfNeeded()
        if Self.persistLayout { split.autosaveName = "TermHarborSidebar" }
        if !Self.persistLayout || UserDefaults.standard.object(forKey: "NSSplitView Subview Frames TermHarborSidebar") == nil {
            split.setPosition(200, ofDividerAt: 0)
        }
        window.center()
    }

    // MARK: 侧栏

    @objc func toggleSide() {
        if side.isHidden {
            side.isHidden = false
            split.adjustSubviews()
            split.setPosition(lastWidth, ofDividerAt: 0)
        } else {
            lastWidth = side.frame.width
            side.isHidden = true
            split.adjustSubviews()
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { 176 }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat { 390 }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
    /// 细分隔线只有 1pt，难以按中；两侧各放宽 4pt 作为拖动区域。
    func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        drawnRect.insetBy(dx: -4, dy: 0)
    }

    // MARK: 数据

    @objc func reload() {
        let current = currentProfile
        let name = current?.name ?? snapshot.name
        groupLabel.stringValue = name
        cliLabel.stringValue = snapshot.cli.displayName
        window?.title = name
        let problem = self.problem
        let creating = app.isCreating(profileID: snapshot.id)
        addButton.isEnabled = problem == nil && !creating
        addButton.toolTip = problem ?? (creating ? L("Creating…") : L("New terminal page with “%@”", name))
        sessions = app.sessions(profileID: snapshot.id)
        if selectedID.map({ id in !sessions.contains { $0.id == id } }) ?? true {
            selectedID = sessions.last(where: { page(for: $0) != nil })?.id
        }
        table.reloadData()
        if let id = selectedID, let row = sessions.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        showSelectedPage()
        updatePath()
    }

    /// 左栏显示的名称：用户改过的名称 > 终端中程序设置的标题（恢复页尚未运行 CLI 时不用 shell 的标题）（与 Terminal.app 窗口标题相同的来源）> “終端頁 N”。
    func name(of s: ManagedSession) -> String {
        if s.displayName == nil, s.restoredFrom == nil || s.evidence.cliObserved, let title = page(for: s)?.title, !title.isEmpty {
            // Codex 的标题是 TermHarbor 设定的「目录 | 对话 ID」（用于记录工作目录），左栏改显示目录名。
            if s.cli == .codex, s.restoredFrom == nil, CodexTitle.parse(title, home: app.home) != nil {
                return (s.currentDirectory as NSString).lastPathComponent
            }
            return title
        }
        return SessionPresentation.name(s, index: nameIndex(s))
    }

    /// 程序标题改变：只重画对应的行，不重新核对会话。
    func titleChanged(_ page: EmbeddedTerminals.Page) {
        guard let row = sessions.firstIndex(where: { self.page(for: $0) === page }) else { return }
        table.reloadData(forRowIndexes: [row], columnIndexes: [0])
    }

    /// 默认名称“終端頁 N”的序号：按本次运行中新建的先后，关闭其他页不影响。
    func nameIndex(_ s: ManagedSession) -> Int {
        app.runSessions(profileID: snapshot.id).firstIndex { $0.id == s.id } ?? 0
    }

    func page(for s: ManagedSession) -> EmbeddedTerminals.Page? {
        guard s.terminalState == .open, let location = s.terminal?.location,
              let page = app.terminals.page(id: location.windowID), page.tty == location.tty else { return nil }
        return page
    }

    /// 只显示选中会话的终端页，其他页隐藏。
    private func showSelectedPage() {
        let selected = sessions.first { $0.id == selectedID }
        let visible = selected.flatMap(page(for:))
        for page in app.terminals.pages(profileID: snapshot.id) {
            if page.view.superview !== host {
                page.view.removeFromSuperview()
                page.view.translatesAutoresizingMaskIntoConstraints = false
                host.addSubview(page.view)
                page.view.pin(to: host)
            }
            page.view.isHidden = page !== visible
        }
        if let visible, window?.isKeyWindow == true, window?.firstResponder !== visible.view {
            window?.makeFirstResponder(visible.view)
        }
        placeholder.isHidden = visible != nil
        guard visible == nil else { return }
        if let problem {
            placeholder.stringValue = problem
        } else if sessions.isEmpty {
            placeholder.stringValue = app.isCreating(profileID: snapshot.id) ? L("Opening a terminal page…") : L("Click “＋” on the left to open a new page with this profile")
        } else if let s = selected, let index = sessions.firstIndex(of: s) {
            placeholder.stringValue = "「\(name(of: s))」" + (s.terminalState == .open ? L("Starting…") : L("Closed"))
        } else {
            placeholder.stringValue = L("Choose a terminal page on the left")
        }
    }

    /// 会话管理器切换到某页时（经 AppDelegate）调用。
    func display(_ page: EmbeddedTerminals.Page) {
        if let s = sessions.first(where: { self.page(for: $0) === page }) { selectedID = s.id }
        reload()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(page.view)
    }

    /// 打开或关闭文件树面板。打开时目录树显示当前终端页的实际工作目录，并读取对话历史。
    @objc func toggleFiles() {
        let show = filePanel.isHidden
        filePanel.isHidden = !show
        filesButton.state = show ? .on : .off
        panelHidden.isActive = !show
        panelVisible.isActive = show
        if show {
            updatePanelRoot()
            filePanel.reloadHistory()
        }
        filePanel.setWatching(show)
    }

    /// 面板的目录：当前选中终端页的实际工作目录（未知时用启动目录，再退回家目录）。
    private func updatePanelRoot() {
        guard !filePanel.isHidden else { return }
        let s = sessions.first { $0.id == selectedID }
        filePanel.show(root: URL(fileURLWithPath: s?.currentDirectory ?? app.home, isDirectory: true))
        filePanel.updatePreview()
    }

    private func updatePath() {
        updatePanelRoot()
        pathLabel.textColor = Theme.muted
        if let message {
            pathLabel.stringValue = message.text
            pathLabel.textColor = Theme.fg
            pathLabel.toolTip = message.text
        } else if let problem {
            pathLabel.stringValue = problem
            pathLabel.textColor = Theme.danger
        } else if let s = sessions.first(where: { $0.id == selectedID }) {
            pathLabel.stringValue = SessionPresentation.directory(s, home: app.home)
            pathLabel.toolTip = (s.actualDirectory ?? s.launchDirectory) + "\n" + SessionPresentation.status(s).text
        } else {
            pathLabel.stringValue = "~"
        }
    }

    /// 底部临时提示：6 秒后恢复显示路径。
    func showStatus(_ text: String) {
        guard !text.isEmpty else { return }
        messageToken += 1
        let token = messageToken
        message = (text, token)
        updatePath()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.message?.token == token else { return }
            self.message = nil
            self.updatePath()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sessions.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SessionRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: SessionCell.id, owner: nil) as? SessionCell) ?? SessionCell()
        let s = sessions[row]
        cell.show(s, name: name(of: s))
        cell.closeButton.isHidden = !SessionPresentation.canClose(s)
        cell.onClose = { [weak self] in self?.app.close(sessionID: s.id) }
        return cell
    }

    // MARK: 动作（全部经 AppController 调用真实的会话管理器）

    @objc func addSession() {
        // 双击、三击等连击（系统连击间隔内的重复点击）只算一次。
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown, event.clickCount > 1 { return }
        guard problem == nil, let current = currentProfile else { reload(); return }
        app.createSession(snapshot: LaunchProfile(id: snapshot.id, name: current.name, cli: snapshot.cli, entry: current.entry)) { [weak self] result in
            guard let self else { return }
            if case .success(let s) = result {
                self.selectedID = s.id
                self.focus(s.id)
            }
            self.reload()
        }
        reload()
    }

    @objc func rowClicked() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard row >= 0, row < sessions.count else { return }
        let s = sessions[row]
        selectedID = s.id
        reload()
        if page(for: s) != nil { focus(s.id) }
    }

    /// 切换到会话的终端页（不重新启动）。
    func focus(_ id: UUID, completion: ((Error?) -> Void)? = nil) {
        app.focus(sessionID: id, completion: completion)
    }

    @objc func openLauncher() { showLauncher() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard row >= 0, row < sessions.count else { return }
        let s = sessions[row]
        func item(_ title: String, _ action: Selector, _ enabled: Bool) {
            let i = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            i.target = self
            i.representedObject = s.id
            i.isEnabled = enabled
            menu.addItem(i)
        }
        item(L("Rename…"), #selector(menuRename(_:)), true)
        menu.addItem(.separator())
        item(L("Close Page…"), #selector(menuClose(_:)), SessionPresentation.canClose(s))
        item(L("Remove from List"), #selector(menuForget(_:)), SessionPresentation.canForget(s))
    }

    @objc func menuRename(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        rename(id)
    }

    func rename(_ id: UUID, completion: ((Error?) -> Void)? = nil) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let current = name(of: sessions[index])
        guard let name = app.prompt(L("Rename Terminal Page"), current), name != current else { completion?(nil); return }
        app.rename(sessionID: id, to: name, completion: completion)
    }

    @objc func menuClose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        app.close(sessionID: id)
    }

    @objc func menuForget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        app.forget(sessionID: id)
    }

    func windowWillClose(_ notification: Notification) {
        filePanel.setWatching(false)
        NotificationCenter.default.removeObserver(self)
        onClose()
    }
}

/// 选中行：A 版的深绿底色。
final class SessionRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        SessionWindowController.selectedColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 0.5), xRadius: 4, yRadius: 4).fill()
    }
    override var isEmphasized: Bool { get { false } set {} }
}

/// 单行终端页：名称；右侧只在非运行时显示简短状态（已結束 / 啟動中 / 失敗 / 未知）。
final class SessionCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("SessionCell")
    private let name = NSTextField.label("", font: .systemFont(ofSize: 13))
    private let badge = NSTextField.label("", font: .systemFont(ofSize: 11), color: Theme.muted)
    /// 关闭按钮：与上方“＋”同一 x（列表左右各内缩 7，＋ 宽 24、距侧栏右缘 10，故此处距行右缘 3）。
    let closeButton = NSButton(title: "×", target: nil, action: nil)
    var onClose: () -> Void = {}

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        closeButton.isBordered = false
        closeButton.attributedTitle = NSAttributedString(string: "×", attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: Theme.muted])
        closeButton.setAccessibilityLabel(L("Close Page"))
        closeButton.toolTip = L("Close Page")
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        for v in [name, badge, closeButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),
            badge.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
        ])
    }

    @objc private func closeClicked() { onClose() }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ s: ManagedSession, name title: String) {
        name.stringValue = title
        let (text, tone) = SessionPresentation.status(s)
        badge.stringValue = SessionPresentation.badge(s)
        name.textColor = tone == .ended ? Theme.muted : Theme.fg
        badge.textColor = tone == .problem ? Theme.danger : Theme.muted
        toolTip = title + "\n" + text + "\n" + (s.actualDirectory ?? s.launchDirectory)
        setAccessibilityLabel("\(name.stringValue)，\(text)")
    }
}

/// 分隔线在顶部标题列范围内画成标题列颜色，使白色标题列横贯整个窗口、不被细线切开。
final class TitledSplitView: NSSplitView {
    override func drawDivider(in rect: NSRect) {
        super.drawDivider(in: rect)
        var top = rect
        top.size.height = min(35, rect.height)
        if !isFlipped { top.origin.y = rect.maxY - top.height }
        SessionWindowController.titleStripColor.setFill()
        top.fill()
    }
}
