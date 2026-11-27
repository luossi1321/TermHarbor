import AppKit
import TermHarborCore

/// 启动器窗口，对应原型 launcher.js：
/// - 首页：只列出用户保存的配置；点击打开该配置的会话窗口；右上 ⚙ 进入配置管理；
/// - 配置管理：列出配置，点击进入编辑；“＋ 新增配置”；右上 × 返回；
/// - 表单：配置名称、CLI 类型、启动器三栏；编辑时有“复制”“删除”；右上 × 取消。
final class LauncherWindowController: NSWindowController, NSWindowDelegate {
    enum Mode: Equatable { case home, settings, editor(id: UUID?, copy: Bool) }

    let app: AppController
    var openProfile: (LaunchProfile) -> Void = { _ in }
    private(set) var mode: Mode = .home
    private var accessory: NSViewController?

    // 表单控件（自检会直接读写）
    let nameField = formField(L("e.g. Local Claude sandbox"))
    let cliPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let entryField = formField("")
    let entryHint = NSTextField.label("", font: Theme.tinyFont, color: Theme.muted)
    let errorLabel = NSTextField.label("", font: Theme.smallFont, color: Theme.danger)
    private(set) var rowButtons: [RowButton] = []
    /// 配置管理页每行右侧的“開啟”按钮（点行本身仍为编辑）。
    private(set) var openButtons: [NSButton] = []
    private(set) var newProfileButton: RowButton?
    private(set) var saveButton: NSButton?
    private(set) var copyButton: NSButton?
    private(set) var deleteButton: NSButton?

    init(app: AppController) {
        self.app = app
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 160),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        styleWindow(window, title: L("Terminal Launcher"))
        super.init(window: window)
        window.delegate = self
        cliPopup.addItems(withTitles: CLIKind.allCases.map(\.displayName))
        cliPopup.translatesAutoresizingMaskIntoConstraints = false
        cliPopup.target = self
        cliPopup.action = #selector(cliChanged)
        entryField.target = self
        entryField.action = #selector(entryChanged)
        NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: entryField, queue: .main) { [weak self] _ in
            self?.errorLabel.stringValue = ""
            self?.entryChanged()
        }
        // 修改名称后，上次保存失败的提示已过期，清除（保存时会重新校验）。
        NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: nameField, queue: .main) { [weak self] _ in
            self?.errorLabel.stringValue = ""
        }
        NotificationCenter.default.addObserver(forName: AppController.profilesChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.mode == .home || self.mode == .settings else { return }
            self.show(self.mode)
        }
        show(.home)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: 模式切换

    func show(_ mode: Mode) {
        self.mode = mode
        rowButtons = []
        openButtons = []
        newProfileButton = nil
        saveButton = nil; copyButton = nil; deleteButton = nil
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        stack.alignment = .leading
        stack.addArrangedSubview(fullWidth(.separator()))
        switch mode {
        case .home:
            setTitle(L("Terminal Launcher"), symbol: "⚙", tooltip: L("Manage Launch Profiles"), action: #selector(showSettings))
            let profiles = app.profiles()
            for (i, p) in profiles.enumerated() {
                if i > 0 { stack.addArrangedSubview(fullWidth(.separator(), alpha: 0.58)) }
                stack.addArrangedSubview(profileRow(p, action: #selector(openRow(_:)), hint: "↵"))
            }
            if profiles.isEmpty {
                let row = RowButton(title: RowButton.plainTitle(L("+ New Launch Profile")), target: self, action: #selector(newProfile))
                newProfileButton = row
                stack.addArrangedSubview(sized(row))
            }
            resize(width: 340, stack: stack)
        case .settings:
            setTitle(L("Launch Profiles"), symbol: "×", tooltip: L("Back to Launcher"), action: #selector(showHome))
            for p in app.profiles() {
                stack.addArrangedSubview(settingsRow(p))
                stack.addArrangedSubview(fullWidth(.separator(), alpha: 0.58))
            }
            let row = RowButton(title: RowButton.plainTitle(L("+ New Profile")), target: self, action: #selector(newProfile))
            newProfileButton = row
            stack.addArrangedSubview(sized(row))
            resize(width: 415, stack: stack)
        case .editor(let id, let copy):
            let updating = id != nil && !copy
            setTitle(updating ? L("Edit Profile") : copy ? L("Duplicate Profile") : L("New Profile"), symbol: "×", tooltip: L("Cancel"), action: #selector(showSettings))
            stack.addArrangedSubview(form(updating: updating))
            resize(width: 415, stack: stack)
            window?.makeFirstResponder(nameField)
        }
    }

    private func setTitle(_ title: String, symbol: String, tooltip: String, action: Selector) {
        window?.title = title
        if let accessory, let index = window?.titlebarAccessoryViewControllers.firstIndex(of: accessory as! NSTitlebarAccessoryViewController) {
            window?.removeTitlebarAccessoryViewController(at: index)
        }
        let controller = titlebarButton(symbol, tooltip: tooltip, target: self, action: action)
        window?.addTitlebarAccessoryViewController(controller as! NSTitlebarAccessoryViewController)
        accessory = controller
    }

    private func profileRow(_ p: LaunchProfile, action: Selector, hint: String) -> NSView {
        let (glyph, color) = Theme.glyph(for: p.cli)
        let row = RowButton(title: RowButton.profileTitle(glyph: glyph, color: color, name: p.name), target: self, action: action)
        row.identifier = NSUserInterfaceItemIdentifier(p.id.uuidString)
        row.trailingHint = hint
        row.toolTip = p.cli.displayName + " · " + p.entry
        row.setAccessibilityLabel(p.name)
        rowButtons.append(row)
        return sized(row)
    }

    /// 配置管理页的行：点行编辑；右侧“開啟”直接打开该配置（与首页点击相同）。
    private func settingsRow(_ p: LaunchProfile) -> NSView {
        let row = profileRow(p, action: #selector(editRow(_:)), hint: "")
        (row as? RowButton)?.trailingHint = nil
        row.toolTip = L("Click to edit · ") + (row.toolTip ?? "")
        let open = NSButton(title: L("Open"), target: self, action: #selector(openRow(_:)))
        open.isBordered = false
        open.identifier = NSUserInterfaceItemIdentifier(p.id.uuidString)
        open.attributedTitle = NSAttributedString(string: L("Open"), attributes: [.font: Theme.bodyFont, .foregroundColor: Theme.mint])
        open.toolTip = L("Open the terminal window of “%@”", p.name)
        open.setAccessibilityLabel(L("Open %@", p.name))
        open.translatesAutoresizingMaskIntoConstraints = false
        openButtons.append(open)
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)
        container.addSubview(open)
        row.pin(to: container)
        NSLayoutConstraint.activate([
            open.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            open.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    private func sized(_ row: NSView) -> NSView {
        row.heightAnchor.constraint(equalToConstant: 50).isActive = true
        return row
    }

    private func fullWidth(_ view: NSView, alpha: CGFloat = 1) -> NSView {
        view.alphaValue = alpha
        return view
    }

    private func resize(width: CGFloat, stack: NSStackView) {
        guard let window else { return }
        let container = NSView()
        container.addSubview(stack)
        stack.pin(to: container, insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        window.contentView = container
        container.widthAnchor.constraint(equalToConstant: width).isActive = true
        container.layoutSubtreeIfNeeded()
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: width, height: max(container.fittingSize.height, 50)))
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }

    // MARK: 表单

    private func form(updating: Bool) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 4
        box.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        func label(_ text: String) -> NSTextField { .label(text, font: Theme.smallFont) }
        box.addArrangedSubview(label(L("Profile Name")))
        box.addArrangedSubview(nameField)
        box.setCustomSpacing(12, after: nameField)
        box.addArrangedSubview(label(L("CLI Type")))
        box.addArrangedSubview(cliPopup)
        box.setCustomSpacing(12, after: cliPopup)
        box.addArrangedSubview(label(L("Launcher")))
        box.addArrangedSubview(entryField)
        box.addArrangedSubview(entryHint)
        box.addArrangedSubview(errorLabel)
        for field in [nameField, cliPopup, entryField, entryHint, errorLabel] as [NSView] {
            field.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -32).isActive = true
        }
        entryHint.lineBreakMode = .byTruncatingMiddle
        errorLabel.maximumNumberOfLines = 2
        errorLabel.lineBreakMode = .byWordWrapping

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.addArrangedSubview(NSView())
        if updating {
            let copy = formButton(L("Duplicate"), primary: false, target: self, action: #selector(copyProfile))
            let delete = formButton(L("Delete"), primary: false, target: self, action: #selector(deleteProfile))
            copyButton = copy; deleteButton = delete
            actions.addArrangedSubview(copy)
            actions.addArrangedSubview(delete)
        }
        let save = formButton(L("Save Profile"), primary: true, target: self, action: #selector(saveProfile))
        save.keyEquivalent = "\r"
        saveButton = save
        actions.addArrangedSubview(save)
        box.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: box.widthAnchor, constant: -32).isActive = true
        box.setCustomSpacing(10, after: errorLabel)
        return box
    }

    private func fill(_ p: LaunchProfile?, nameSuffix: String = "") {
        nameField.stringValue = (p?.name ?? "") + nameSuffix
        cliPopup.selectItem(at: p.flatMap { CLIKind.allCases.firstIndex(of: $0.cli) } ?? 0)
        // 新建配置时启动器预填所选 CLI 的默认命令。
        entryField.stringValue = p?.entry ?? selectedCLI.defaultCommand
        errorLabel.stringValue = ""
        entryChanged()
    }

    private var selectedCLI: CLIKind { CLIKind.allCases[max(cliPopup.indexOfSelectedItem, 0)] }

    private var draft: ProfileDraft {
        ProfileDraft(name: nameField.stringValue, cli: selectedCLI, entry: entryField.stringValue)
    }

    /// 切换 CLI 类型：启动器为空或仍是某个 CLI 的默认命令时，换成新类型的默认命令；用户自己填写的不动。
    @objc func cliChanged() {
        let typed = entryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty || CLIKind.allCases.contains(where: { $0.defaultCommand == typed }) {
            entryField.stringValue = selectedCLI.defaultCommand
        }
        entryChanged()
    }

    private var hintToken = 0

    /// 启动器变化时显示实际会使用的文件。命令名在登录 shell 中查找（与 Terminal 相同），停止输入 0.3 秒后在后台进行。
    @objc func entryChanged() {
        entryField.placeholderString = L("Command name or absolute path")
        let typed = entryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        hintToken += 1
        let token = hintToken
        guard !typed.isEmpty else {
            entryHint.stringValue = L("Enter a command name (looked up as in Terminal) or an absolute path")
            return
        }
        entryHint.stringValue = L("Looking up…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, token == self.hintToken else { return }
            self.app.resolveEntry(typed) { [weak self] text in
                guard let self, token == self.hintToken else { return }
                self.entryHint.stringValue = text
            }
        }
    }

    // MARK: 动作（全部连接真实的 ProfileStore）

    @objc func showHome() { show(.home) }
    @objc func showSettings() { show(.settings) }

    @objc func newProfile() {
        show(.editor(id: nil, copy: false))
        fill(nil)
    }

    @objc func editRow(_ sender: NSButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }), let p = app.profile(id: id) else {
            show(.settings); return
        }
        show(.editor(id: id, copy: false))
        fill(p)
    }

    @objc func openRow(_ sender: NSButton) {
        guard let id = sender.identifier.flatMap({ UUID(uuidString: $0.rawValue) }), let p = app.profile(id: id) else {
            show(.home); app.post(message: L("The profile was deleted; choose again")); return
        }
        openProfile(p)
    }

    @objc func copyProfile() {
        // 与原型一致：以当前表单内容进入“复制配置”，保存时产生新 ID。
        let current = draft
        show(.editor(id: nil, copy: true))
        nameField.stringValue = ProfileDraft.copyName(of: current.name.trimmingCharacters(in: .whitespaces), suffix: L(" Copy"))
        cliPopup.selectItem(at: CLIKind.allCases.firstIndex(of: current.cli) ?? 0)
        entryField.stringValue = current.entry
        entryChanged()
    }

    @objc func deleteProfile() {
        guard case .editor(let id?, false) = mode, let p = app.profile(id: id) else { show(.settings); return }
        guard app.confirm(L("Delete “%@”?", p.name), L("Open sessions are not affected, but no new ones can be created with this profile."), L("Delete")) else { return }
        do { try app.deleteProfile(id: id) } catch { errorLabel.stringValue = app.describe(error); return }
        show(.settings)
    }

    @objc func saveProfile() {
        guard case .editor(let id, let copy) = mode else { return }
        do {
            try app.saveProfile(id: copy ? nil : id, draft: draft)
            // 保存后回到首页，点配置即可开启（用户决定）。
            show(.home)
        } catch {
            errorLabel.stringValue = app.describe(error)
        }
    }
}
