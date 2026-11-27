# TermHarbor v0.1 发布说明

2026-11-27 · 本地发布（未推送、未公证）

TermHarbor 是在 macOS 上集中管理 AI 命令行工具（Claude Code、Codex、Grok）会话的原生应用。v0.1 是 Phase 1（Step 1–6）全部经用户验收后的第一个版本。使用方法见 [USER_GUIDE.md](../USER_GUIDE.md)。

## 产物

| 文件 | 说明 |
|---|---|
| `dist/release/0.1/TermHarbor-v0.1.dmg` | 磁盘映像，打开后把 TermHarbor 拖到「应用程序」 |
| `dist/release/0.1/TermHarbor-v0.1.zip` | 同一应用的 zip 包 |
| `dist/release/0.1/SHA256SUMS.txt` | 两个文件的 SHA-256 |

版本：`CFBundleShortVersionString` 0.1，`CFBundleVersion` 8，bundle ID `local.termharbor.app`，最低 macOS 14。

重新打包：`packaging/make-release.sh`（先构建并验证应用，再生成上述三个文件）。2026-11-27 发布后，产物按版本移入 `dist/release/0.1/`，文件内容未变。

应用图标：由用户提供的 `packaging/icon/TermHarbor_Icon.svg` 派生出 `packaging/icon/AppIcon-squircle.svg`，再生成 `AppIcon.icns`。派生版去掉了标题栏与三个按钮、提示符上移，并把作品铺满 macOS 标准圆角方形（外形按本机 Terminal 图标的轮廓描出）；原图四周透明、不是标准形状时，macOS 26 及以后会给图标加一层灰白底板。build 6 加入图标，build 7 去掉底板，build 8 去掉标题栏并校正圆角；三次都只改了图标，程序与 build 5 相同。

## 主要功能

- **启动器**：
  - 配置的新增、编辑、复制、删除，表单只有名称、CLI 类型、启动器三栏；
  - 启动器栏可留空，留空时在默认登录环境中执行该 CLI 的默认命令。
- **单一窗口**（A 版布局）：
  - 左栏为终端页列表：「＋」新建，每行有「×」，名称跟随程序设置的标题；
  - 右侧为内嵌终端（SwiftTerm 1.99.4），字体与配色沿用 Terminal.app 当前描述文件；
  - 标题栏为白色。
- **启动管线**：
  - 登录 shell → `termharbor-launch` → 用户的启动器（例如自定义启动脚本 → claude）；
  - 用 PID、启动时间与 TTY 识别会话；
  - 关闭运行中的页前需要确认，后台作业会一并结束。
- **项目文件与对话**（标题栏的文件夹按钮）：
  - 只显示与当前窗口 CLI 相同的对话；
  - 目录树只列有对话的文件夹；
  - 可搜索、预览，并以当前窗口的配置 Resume；已在 TermHarbor 中打开的对话直接切换。
  - 对话记录一律只读。
- **安全**：
  - 启动器失败时报告原因，不改用其他命令；
  - 启动器没有转发会话 ID 时，判定为失败；
  - 不凭命令名推断 CLI 本体，也不凭启动链声称已在沙箱中；
  - 同一数据目录只允许一个实例写入。
- **程序内部为英文**：界面文字集中在 `zh-Hant.lproj/Localizable.strings`。

## 发布前验证（本版本构建）

| 检查 | 结果 |
|---|---|
| `swift test` | 22/22 通过 |
| `--ui-selftest` | 46 项，0 失败（1 项按预期未验证） |
| `--terminal-check` | 40 项，0 失败（2 项按预期未验证：真实输入法、真实 guard 网络验证） |
| 签名 | `codesign --verify --strict` 通过（zip 解压后再次验证） |
| 磁盘映像 | `hdiutil verify` 通过 |

真实环境验收（Step 4.5、Step 5，由 Grok 在非沙箱终端运行）见验收记录。

## 已知限制

- **签名**：应用为本机临时签名（ad-hoc），没有开发者证书，也没有经过 Apple 公证。在其他 Mac 上首次打开会被 Gatekeeper 拦截，需要在「系统设置 › 隐私与安全性」中选择「仍要打开」，或右键「打开」。
- **终端页的生命周期**：终端页随 TermHarbor 进程存在，退出应用会结束其中的程序（退出前会询问）。
- **Codex**：会话运行在 `codex app-server` 守护进程中，关闭页只断开界面，正在进行的任务会继续。会话 ID 按时间与目录对应（较弱的证据）。
- **自定义启动器**：脚本需要转发参数，TermHarbor 才能传递会话 ID。
- **尚未验证**：
  - Codex 的真实 Resume（额度用完，待补验）；
  - 真实 Seatbelt 生效与代理白名单；
  - VoiceOver、全屏、多个 Space、多显示器。
