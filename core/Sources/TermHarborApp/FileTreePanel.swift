import AppKit
import TermHarborCore

/// 文件树面板（Step 5，对应原型的「專案檔案」抽屉），在终端右侧展开。
/// - 上：当前终端页实际工作目录的目录树。延迟展开、不跟随符号链接、不显示隐藏文件；点击文件只做选中。
/// - 中：对话搜索。未输入时列出与该目录相关的对话，输入后搜索所有 CLI 的对话。
/// - 下：所选对话的预览。点击列表中的对话即复制它的工作目录路径（不在应用内 Resume）。
final class FileTreePanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    /// 目录树的节点：只包含有对话的目录，以及通往它们的上层目录（用户要求：没有对话的文件夹与文件一律不显示）。
    final class Node {
        let path: String
        var children: [Node] = []
        /// 工作目录正好是本目录的对话数。
        var own = 0
        /// 本目录及其下所有目录的对话数。
        var total = 0
        /// 显示名称（家目录显示为“~”，其他位置的目录显示完整路径）。
        var label: String?
        init(path: String, label: String? = nil) { self.path = path; self.label = label }
        var name: String { label ?? (path as NSString).lastPathComponent }

        /// 由对话的工作目录构造根目录下的树。返回根节点（根本身可能也有对话）。
        static func build(root: String, entries: [HistoryEntry]) -> Node {
            let rootNode = Node(path: root)
            for e in entries {
                guard let cwd = e.cwd else { continue }
                let real = HistoryIndex.real(cwd)
                guard real == root || real.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { continue }
                var node = rootNode
                node.total += 1
                let rest = real.dropFirst(root.count).split(separator: "/")
                for part in rest {
                    let path = (node.path as NSString).appendingPathComponent(String(part))
                    let next = node.children.first { $0.path == path } ?? { let n = Node(path: path); node.children.append(n); return n }()
                    next.total += 1
                    node = next
                }
                node.own += 1
            }
            rootNode.sort()
            return rootNode
        }

        private func sort() {
            children.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            children.forEach { $0.sort() }
        }
    }

    let app: AppController
    /// 当前窗口的配置（只列出同一 CLI 的对话）。
    var profile: () -> LaunchProfile?
    /// 复制路径用的剪贴板（自检时换成私有剪贴板，不覆盖用户的剪贴板）。
    var pasteboard = NSPasteboard.general

    let rootLabel = NSTextField.label("", font: .systemFont(ofSize: 11), color: Theme.muted)
    let outline = NSOutlineView()
    let search = NSSearchField()
    let results = NSTableView()
    let listLabel = NSTextField.label("", font: .systemFont(ofSize: 11, weight: .semibold), color: Theme.muted)
    let preview = NSTextView()
    let copyHint = NSTextField.label("", font: .systemFont(ofSize: 11), color: Theme.muted)

    private(set) var root: URL?
    private var tree = Node(path: "/")
    /// 在目录树中选中的目录；nil 表示整个根目录。
    private(set) var folder: Node?
    private(set) var entries: [HistoryEntry] = []
    private(set) var shown: [HistoryEntry] = []
    private(set) var selected: HistoryEntry?

    init(app: AppController, profile: @escaping () -> LaunchProfile?) {
        self.app = app
        self.profile = profile
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = SessionWindowController.sidebarColor.cgColor
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let title = NSTextField.label(L("Project Files"), font: .systemFont(ofSize: 12, weight: .semibold))
        rootLabel.lineBreakMode = .byTruncatingHead

        let column = NSTableColumn(identifier: .init("file"))
        // 欄宽跟随面板宽度（否则欄比可见区域宽，右侧的对话数会被截掉）。
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.rowHeight = 20
        outline.indentationPerLevel = 12
        outline.dataSource = self
        outline.delegate = self
        outline.style = .plain
        let treeScroll = NSScrollView()
        treeScroll.documentView = outline
        treeScroll.drawsBackground = false
        treeScroll.hasVerticalScroller = true
        treeScroll.autohidesScrollers = true

        search.placeholderString = L("Search conversations…")
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged)

        let resultColumn = NSTableColumn(identifier: .init("history"))
        resultColumn.resizingMask = .autoresizingMask
        results.addTableColumn(resultColumn)
        results.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        results.headerView = nil
        results.backgroundColor = .clear
        results.rowHeight = 36
        results.style = .plain
        results.dataSource = self
        results.delegate = self
        results.target = self
        results.action = #selector(rowClicked)
        let resultScroll = NSScrollView()
        resultScroll.documentView = results
        resultScroll.drawsBackground = false
        resultScroll.hasVerticalScroller = true
        resultScroll.autohidesScrollers = true

        preview.isEditable = false
        preview.isSelectable = true
        preview.drawsBackground = false
        preview.textContainerInset = NSSize(width: 2, height: 4)
        let previewScroll = NSScrollView()
        previewScroll.documentView = preview
        previewScroll.drawsBackground = false
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        preview.autoresizingMask = [.width]
        preview.isVerticallyResizable = true

        copyHint.maximumNumberOfLines = 2
        copyHint.lineBreakMode = .byTruncatingMiddle

        let separator = NSBox()
        separator.boxType = .separator
        for v in [title, rootLabel, treeScroll, separator, search, listLabel, resultScroll, previewScroll, copyHint] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            rootLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rootLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            treeScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            treeScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            treeScroll.topAnchor.constraint(equalTo: rootLabel.bottomAnchor, constant: 6),
            treeScroll.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.34),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            separator.topAnchor.constraint(equalTo: treeScroll.bottomAnchor, constant: 6),
            search.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            search.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            listLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            listLabel.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 6),
            resultScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            resultScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            resultScroll.topAnchor.constraint(equalTo: listLabel.bottomAnchor, constant: 4),
            resultScroll.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.24),
            previewScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            previewScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            previewScroll.topAnchor.constraint(equalTo: resultScroll.bottomAnchor, constant: 6),
            previewScroll.bottomAnchor.constraint(equalTo: copyHint.topAnchor, constant: -6),
            copyHint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            copyHint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            copyHint.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    // MARK: 数据

    /// 换成某目录（当前终端页的实际工作目录）。
    func show(root newRoot: URL) {
        guard newRoot.standardizedFileURL != root?.standardizedFileURL else { return }
        root = newRoot
        revealRoot()
    }

    /// 重新读取对话历史。
    /// 面板打开期间的定时检查：每 5 秒在后台找新出现的对话（例如面板打开后才新建、又被关掉的终端页）。
    private var watchTimer: Timer?
    private var checking = false

    /// 面板显示时开始定时检查，收起时停止。
    func setWatching(_ on: Bool) {
        watchTimer?.invalidate()
        watchTimer = nil
        guard on else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkForNewConversations() }
    }

    private func checkForNewConversations() {
        guard !checking, !isHidden else { return }
        checking = true
        app.loadHistory(newOnly: true) { [weak self] entries in
            guard let self else { return }
            self.checking = false
            self.apply(entries)
        }
    }

    /// 先立即显示上一次读取的结果，再在后台刷新，完成后更新（完整读取可能要数秒，期间面板不留空白）。
    func reloadHistory(completion: (() -> Void)? = nil) {
        let cached = app.history.cachedEntries()
        if !cached.isEmpty {
            apply(cached, refilter: true)
        } else if entries.isEmpty {
            rootLabel.stringValue = L("Loading conversations…")
        }
        app.loadHistory { [weak self] entries in
            guard let self else { return }
            self.apply(entries, refilter: true)
            completion?()
        }
    }

    /// 只显示与当前窗口 CLI 相同的对话（用户要求：Claude 与 Codex 的对话不互通，按启动时选的配置区分）。
    /// `refilter`：对话没有变化时也按搜索框当前的内容重新筛选（打开面板时使用；盲测 D4：清空搜索框后列表停在「搜尋結果（0）」，
    /// 收起再打开也不恢复）。定时检查不用它，以免每 5 秒重设选中行、把正在阅读的预览滚回顶部。
    private func apply(_ all: [HistoryEntry], refilter: Bool = false) {
        let next = Self.visible(all, cli: profile()?.cli)
        guard next != entries || tree.children.isEmpty else {
            if refilter { applyFilter() }
            return
        }
        entries = next
        rebuildTree()
    }

    /// 面板列出的对话：与窗口 CLI 相同，且工作目录仍然存在。
    /// 目录已被删除的对话（多为自动化任务的临时目录）不显示（用户决定）；目录重新出现后会再次列出。没有记录目录的对话照常显示。
    nonisolated static func visible(_ entries: [HistoryEntry], cli: CLIKind?) -> [HistoryEntry] {
        entries.filter { e in
            guard e.cli == cli else { return false }
            guard let cwd = e.cwd else { return true }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// 目录树涵盖本机该 CLI 的全部对话：
    /// 第一层为“~”（家目录，含工作目录就是家目录的对话）与“其他位置”（家目录之外的对话目录）。
    private func rebuildTree() {
        let home = HistoryIndex.real(app.home)
        let homeNode = Node.build(root: home, entries: entries)
        homeNode.label = "~"
        let outside = entries.filter { !Self.isInside($0, home) }
        var top = homeNode.total > 0 ? [homeNode] : []
        if !outside.isEmpty {
            let other = Node(path: "", label: L("Other Locations"))
            var byPath: [String: Node] = [:]
            for e in outside {
                let path = e.cwd.map(HistoryIndex.real) ?? "(unknown directory)"
                // 长路径只显示最后两层（完整路径见提示）。
                let parts = path.split(separator: "/")
                let short = parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : path
                let node = byPath[path] ?? { let n = Node(path: path, label: short); byPath[path] = n; return n }()
                node.own += 1; node.total += 1; other.total += 1
            }
            other.children = byPath.values.sorted { $0.path < $1.path }
            top.append(other)
        }
        tree = Node(path: "/")
        tree.children = top
        tree.total = entries.count
        rootLabel.stringValue = L("All %@ conversations on this Mac: %@", profile()?.cli.displayName ?? "", String(entries.count))
        if let f = folder { folder = Self.find(f.path, in: tree) }
        outline.reloadData()
        top.forEach { outline.expandItem($0) }
        outline.sizeLastColumnToFit()
        revealRoot()
        applyFilter()
    }

    private static func isInside(_ e: HistoryEntry, _ dir: String) -> Bool {
        guard let cwd = e.cwd else { return false }
        let c = HistoryIndex.real(cwd)
        return c == dir || c.hasPrefix(dir.hasSuffix("/") ? dir : dir + "/")
    }

    /// 展开到当前终端页的工作目录（只展开，不选中，不影响下方列表）。
    private func revealRoot() {
        guard let root else { return }
        let target = HistoryIndex.real(root.path)
        var node: Node? = tree.children.first { $0.label == "~" }
        while let n = node {
            outline.expandItem(n)
            node = n.children.first { target == $0.path || target.hasPrefix($0.path + "/") }
        }
    }

    private static func find(_ path: String, in node: Node) -> Node? {
        if node.path == path { return node }
        for c in node.children { if let n = find(path, in: c) { return n } }
        return nil
    }

    /// 目录树中可见的目录（测试用）。
    var treePaths: [String] {
        var result: [String] = []
        func walk(_ n: Node) { for c in n.children { result.append(c.path); walk(c) } }
        walk(tree)
        return result
    }

    @objc func searchChanged() { applyFilter() }
    func controlTextDidChange(_ obj: Notification) { applyFilter() }

    func applyFilter() {
        let query = search.stringValue.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            if let folder {
                // “其他位置”（路径为空）列出家目录之外的全部对话；其余目录列出该目录及其下的对话。
                shown = folder.path.isEmpty ? entries.filter { !Self.isInside($0, HistoryIndex.real(app.home)) }
                    : HistoryIndex.related(entries, to: folder.path)
                listLabel.stringValue = L("Conversations in “%@” (%@)", folder.name, String(shown.count))
            } else {
                shown = entries
                listLabel.stringValue = L("All conversations (%@)", String(shown.count))
            }
        } else {
            shown = HistoryIndex.search(entries, query: query)
            listLabel.stringValue = L("Search results (%@)", String(shown.count))
        }
        results.reloadData()
        results.sizeLastColumnToFit()
        if let selected, let row = shown.firstIndex(where: { $0.id == selected.id }) {
            results.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            select(nil)
        }
    }

    func select(_ entry: HistoryEntry?) {
        selected = entry
        updatePreview()
    }

    func updatePreview() {
        guard let e = selected else {
            preview.string = ""
            copyHint.stringValue = shown.isEmpty ? "" : L("Click a conversation to copy its folder path")
            return
        }
        let text = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, _ color: NSColor) { text.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])) }
        add(Self.title(e) + "\n", .systemFont(ofSize: 12, weight: .semibold), Theme.fg)
        add("\(e.cli.displayName) · \(Self.time(e.updatedAt)) · \(e.cwd.map { SessionPresentation.abbreviate($0, home: app.home) } ?? L("(unknown directory)"))\n\n",
            .systemFont(ofSize: 11), Theme.muted)
        for m in e.recent {
            add(m.role == .user ? L("You") + "\n" : e.cli.displayName + "\n", .systemFont(ofSize: 11, weight: .semibold), m.role == .user ? Theme.mint : Theme.muted)
            add(m.text + "\n\n", .systemFont(ofSize: 11), Theme.fg)
        }
        preview.textStorage?.setAttributedString(text)
        preview.scrollToBeginningOfDocument(nil)
    }

    /// 点击对话：把它的工作目录复制到剪贴板（用户决定：不在应用内 Resume，由用户自行 cd 后恢复）。
    @objc func rowClicked() {
        let row = results.clickedRow >= 0 ? results.clickedRow : results.selectedRow
        guard row >= 0, row < shown.count else { return }
        copyPath(of: shown[row])
    }

    func copyPath(of e: HistoryEntry) {
        guard let cwd = e.cwd else { copyHint.stringValue = L("The record has no working directory"); return }
        pasteboard.clearContents()
        pasteboard.setString(cwd, forType: .string)
        copyHint.stringValue = L("Path copied: %@", SessionPresentation.abbreviate(cwd, home: app.home))
    }

    static func title(_ e: HistoryEntry) -> String { e.title.isEmpty ? L("(Untitled)") : e.title }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hant")
        f.dateFormat = Calendar.current.isDateInToday(date) ? L("'Today' HH:mm") : "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    // MARK: 目录树

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Node) ?? tree).children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node) ?? tree).children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !((item as? Node)?.children.isEmpty ?? true) }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let cell = NSTableCellView()
        let icon = NSImageView(image: NSImage(systemSymbolName: "folder", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = Theme.muted
        let label = NSTextField.label(node.name, font: .systemFont(ofSize: 12))
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let count = NSTextField.label("\(node.total)", font: .systemFont(ofSize: 11), color: Theme.muted)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [icon, label, count] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            count.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            count.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.toolTip = node.path + "\n" + L("%@ conversations", String(node.total))
        return cell
    }

    /// 选中目录：下方只列出该目录（含其下）的对话；取消选中则列出整个根目录的对话。
    func outlineViewSelectionDidChange(_ notification: Notification) {
        folder = outline.item(atRow: outline.selectedRow) as? Node
        search.stringValue = ""
        applyFilter()
    }

    // MARK: 对话列表

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        let cell = NSTableCellView()
        let title = NSTextField.label(Self.title(e), font: .systemFont(ofSize: 12))
        let sub = NSTextField.label("\(e.cli.displayName) · \(Self.time(e.updatedAt))" + (app.openSession(for: e) != nil ? L(" · open") : ""),
                                    font: .systemFont(ofSize: 10), color: Theme.muted)
        for v in [title, sub] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 3),
            sub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
        ])
        cell.toolTip = e.title + (e.cwd.map { "\n" + $0 } ?? "")
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SessionRowView() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = results.selectedRow
        select(row >= 0 && row < shown.count ? shown[row] : nil)
    }
}
