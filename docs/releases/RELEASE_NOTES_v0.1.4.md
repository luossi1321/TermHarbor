# TermHarbor v0.1.4

适用于 Apple 芯片 Mac，macOS 14 或更高版本。构建号为 12。应用采用临时签名（ad-hoc），尚未经过 Apple 公证。

## 安装

下载 `TermHarbor-v0.1.4.dmg`，打开后把 TermHarbor 拖入「应用程序」。ZIP 内含同一个应用。如果正在使用旧版，请先保存终端中的工作并退出旧版。

如需校验，下载同一发布页上的 `SHA256SUMS.txt`，在下载目录运行 `shasum -a 256 TermHarbor-v0.1.4.dmg`，与校验文件中的 DMG 一行比对。

## 本版变化

- **重新打开后恢复终端页。** 与 Terminal.app 相同：正常退出、崩溃或强制关机后再打开 TermHarbor，上次仍打开的终端页全部恢复，并自动打开所属配置的窗口。其中的 CLI 已中断，每页是停在原工作路径的普通 shell，页首显示「已恢復 · 工作路徑：…」，左栏标记「已恢復」。CLI 不会自动启动。上次已关闭或启动失败的页不恢复。
- **启动器自动收起。** 在启动器首页打开一个配置后，启动器自动隐藏；在 Dock 的 TermHarbor 图标上点右键选「啟動器」即可找回，也可用 ⌘L。
- **构建产物不再出现在 Spotlight 中。** `build-app.sh` 把应用输出到 `<输出目录>/app.noindex/`，搜索 TermHarbor 时只出现「应用程序」中安装的那一个。
