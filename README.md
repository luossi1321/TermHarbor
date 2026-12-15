# TermHarbor

A native macOS app (Swift / AppKit + [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)) for managing sessions of AI command-line tools: Claude Code, Codex and Grok.

- One window per **launch profile** (CLI type + launcher command). The left sidebar lists that profile's terminal pages; the right side is an embedded terminal.
- Terminal pages run in an interactive login shell, so your `.zprofile` / `.zshrc` environment applies, just like Terminal.app.
- A **Project Files** panel browses your local conversation history by folder (read-only), searches it, and copies a conversation's working directory so you can `cd` there and resume it with the CLI itself.
- Session identity is tracked by PID + start time + TTY, not by window titles.

**Status:** personal project, v0.1.4. The UI is in Traditional Chinese; docs and code comments are in Simplified Chinese. The app is ad-hoc signed and not notarized.

[Download v0.1.4 for Apple silicon](https://github.com/luossi1321/TermHarbor/releases/tag/v0.1.4) (DMG, ZIP and SHA-256 checksums).

**Requirements:** macOS 14 or later; Swift 6 toolchain (Xcode or Command Line Tools) to build.

```sh
cd core && swift test                 # 22 tests, stand-ins only, no network
packaging/build-app.sh                # builds dist/app.noindex/TermHarbor.app (ad-hoc signed)
packaging/make-release.sh             # dmg + zip in dist/release/<version>/
```

See the [project roadmap](ROADMAP.md) for current priorities and release checks.

Licensed under the [MIT License](LICENSE).

---

## 简介

TermHarbor 是 macOS 原生应用，用来集中管理 Claude Code、Codex、Grok 等 AI 命令行工具的会话。

- 每份**启动配置**（CLI 类型 + 启动器）对应一个窗口：左栏是该配置的终端页列表，右侧是内嵌终端（SwiftTerm）。
- 终端页以交互式登录 shell 启动，`.zprofile` 与 `.zshrc` 中的环境与 Terminal 相同。
- 「项目文件」面板按目录浏览本机的对话历史（只读）并支持搜索。点击对话会复制它的工作目录，你可以 `cd` 过去后用 CLI 自己的命令恢复。
- 会话身份以 PID + 启动时间 + TTY 判断，不依赖窗口标题。

界面为繁体中文，文档与代码注释为简体中文。使用方法见 [docs/USER_GUIDE.md](docs/USER_GUIDE.md)，架构与模块见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，各版本变化见 [docs/releases/](docs/releases/)。近期目标和设计取舍见[项目路线图](ROADMAP.md)。

## 构建、测试与打包

需要 macOS 14 或以上，以及 Swift 6 工具链（Xcode 或 Command Line Tools）。

```sh
# 测试：只用替身 Terminal、替身进程与本机脚本，不联网
cd core
swift test
# 在已处于沙箱的终端中运行时：
# swift test --disable-sandbox -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

# 构建应用（ad-hoc 签名）；不带参数时输出 dist/app.noindex/TermHarbor.app
packaging/build-app.sh
packaging/build-app.sh verify-build      # 输出到其他目录

# 发布：生成 dist/release/<版本>/，内含 dmg、zip 与 SHA256SUMS.txt；同版本文件夹已存在时拒绝覆盖
packaging/make-release.sh
```

- 图标使用 macOS 的新图标格式（`packaging/icon/AppIcon.icon`），编译结果已放在 `packaging/icon/compiled/`，日常构建不需要 Xcode。修改图标时运行 `packaging/icon/make-icon.sh`（需要完整 Xcode）。
- 应用的自检参数（`--ui-selftest`、`--terminal-check` 等）见架构说明。测试模式必须用 `--data-root` 指定空目录，不会碰正式数据（`~/Library/Application Support/TermHarbor`）。

## 可选：沙箱启动脚本的登记目录

如果你的 Claude 启动脚本会在通过出口检查后把进程登记到某个目录（每个进程一个 `<PID>.json`，含 `pid` 与 `start`），可以让 TermHarbor 读取它，把「已经过 guard 与沙箱启动」显示为状态：

```sh
defaults write local.termharbor.app GuardRegistryDirectory "~/path/to/registry"
```

未设置时不判断这一项。

## 已知限制

- 应用只有 ad-hoc 签名，没有公证；在其他 Mac 上首次打开会被 Gatekeeper 拦截，需要在「系统设置 › 隐私与安全性」中允许。
- 终端页属于 TermHarbor 进程，退出应用会结束其中的程序（退出前会询问）。
- Codex 会话 ID 按启动时间与目录对应，属于较弱的证据。
- 不在应用内恢复对话；面板只复制工作目录。
- 尚未验证：VoiceOver、全屏、多个 Space、多显示器。

## 许可证

[MIT](LICENSE)。依赖 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)（MIT）。
