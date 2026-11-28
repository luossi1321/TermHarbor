# TermHarbor v0.1.3

适用于 Apple 芯片 Mac，macOS 14 或更高版本。构建号为 11。应用采用临时签名（ad-hoc），尚未经过 Apple 公证。

## 安装

下载 `TermHarbor-v0.1.3.dmg`，打开后把 TermHarbor 拖入「应用程序」。ZIP 内含同一个应用。如果正在使用旧版，请先保存终端中的工作并退出旧版。

如需校验，下载同一发布页上的 `SHA256SUMS.txt`，在下载目录运行 `shasum -a 256 TermHarbor-v0.1.3.dmg`，与校验文件中的 DMG 一行比对。

## 本版变化

- 补充从 v0.1.2 升级的验收流程，覆盖旧配置开页、过期索引重建和原始对话完整性。
- 扩充内嵌终端的中文输入检查，核对组字期间收到的字节、全角标点、独立回车和多行粘贴。系统候选浮窗跨行跟随光标的位置仍待目视确认。
- 新增产品路线图，说明近期验收目标，以及由各 CLI 恢复会话的设计取舍。
- 应用包内附带 TermHarbor 与 SwiftTerm 的许可证文本（`Contents/Resources/Licenses/`）。
