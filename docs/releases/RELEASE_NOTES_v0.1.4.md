# TermHarbor v0.1.4

适用于 Apple 芯片 Mac，macOS 14 或更高版本。构建号为 13（替换此前撤下的构建 12）。应用采用临时签名（ad-hoc），尚未经过 Apple 公证。

## 安装

下载 `TermHarbor-v0.1.4.dmg`，打开后把 TermHarbor 拖入「应用程序」。ZIP 内含同一个应用。如果正在使用旧版，请先保存终端中的工作并退出旧版。

如需校验，下载同一发布页上的 `SHA256SUMS.txt`，在下载目录运行 `shasum -a 256 TermHarbor-v0.1.4.dmg`，与校验文件中的 DMG 一行比对。

## 本版变化

- **重新打开后恢复终端页。** 与 Terminal.app 相同：正常退出、崩溃或强制关机后再打开 TermHarbor，上次仍打开的终端页全部恢复，并自动打开所属配置的窗口。其中的 CLI 已中断，每页是停在原工作路径的普通 shell，页首显示「已恢復 · 工作路徑：…」，左栏标记「已恢復」。CLI 不会自动启动。上次已关闭或启动失败的页不恢复。
- **恢复到真实的工作路径。** 构建 12 在断电或强制关机后，恢复的页全部停在家目录。原因是只记录了启动脚本的目录：Claude Code 内用 `/cd` 切换目录只改变 CLI 进程本身；Codex 的对话在守护进程中运行，CLI 进程的目录始终是家目录。构建 13 改为读取 CLI 进程的目录；Codex 页启动时附加 `-c tui.terminal_title=["current-dir","thread-id"]`，由 Codex 在终端标题中写出当前目录与对话 ID，再按对话 ID 从 Codex 本地记录中取得完整路径（只对该次启动生效，不修改 `~/.codex/config.toml`）。Codex 页左栏显示目录名。构建 12 中已经记成家目录的页无法追溯。
- **启动器自动收起。** 在启动器首页打开一个配置后，启动器自动隐藏；在 Dock 的 TermHarbor 图标上点右键选「啟動器」即可找回，也可用 ⌘L。
- **构建产物不再出现在 Spotlight 中。** `build-app.sh` 把应用输出到 `<输出目录>/app.noindex/`，搜索 TermHarbor 时只出现「应用程序」中安装的那一个。
