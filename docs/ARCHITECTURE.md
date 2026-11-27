# TermHarbor 架构与模块

本文描述 v0.1（`3f7cc59`，标签 `v0.1`）的现行架构。构建、测试、打包命令见仓库根目录的 [README.md](../README.md)，使用说明见 [USER_GUIDE.md](USER_GUIDE.md)。

TermHarbor 是 macOS 上管理 AI CLI 会话的本地工具：原生 AppKit，每份启动配置一个窗口，左栏是终端页列表，右侧是 SwiftTerm 1.99.4 内嵌终端（A 版布局），右侧可展开「项目文件」面板（对话历史与搜索；点击对话复制其工作目录，恢复对话由用户在终端中自行操作）。Swift Package（`core/`）包含核心库 `TermHarborCore`（配置、启动管线、终端接口、会话身份、对话历史）与应用 `TermHarborApp`（AppKit 界面）。

## 演变说明

Step 2–3 曾通过 Apple Events 控制 Terminal.app（`AppleScriptTerminal`）。Step 4 起改为内嵌终端：终端页属于 TermHarbor 进程，不控制 Terminal.app，不需要自动化权限。下文中「Terminal 实例 / 窗口 / 标签」在内嵌终端中分别对应 TermHarbor 进程、终端页、伪终端 TTY。v0.1 之后已移除 Step 2–3 的 `AppleScriptTerminal`、`TerminalSessionManager.live()` 与验收工具 `termharbor-gui-check` / `termharbor-cli-check`。

## 应用参数（测试用，Finder 启动时不带）

所有测试模式都必须用 `--data-root` 指定一个不存在或为空、且不是正式数据目录的目录，否则拒绝运行。

- `--ui-selftest --report <目录>`：真实内嵌终端与真实启动管线（替身 CLI）跑界面自检并截图。
- `--terminal-check --report <目录>`：替身 TUI 检查终端兼容性（输入、渲染像素、PTY、进程）。
- `--history-check --report <目录>`：只读检查本机对话历史解析。
- `--agent-check claude|codex [--entry 启动器]`：真实 CLI 验收，会联网，须用户授权并在非沙箱终端运行。

## 模块

| 文件 | 内容 |
|---|---|
| `TermHarborCore/LaunchProfile.swift` | 配置模型：稳定 ID、配置名称、CLI 类型、启动器；表单校验 |
| `TermHarborCore/ProfileStore.swift` | JSON 持久化（默认 `~/Library/Application Support/TermHarbor/profiles.json`），原子写入、0600 权限；新增、编辑、复制（新 ID）、删除 |
| `TermHarborCore/LaunchRequest.swift` | 启动请求、CLI 会话 ID、宿主环境、错误类型 |
| `TermHarborCore/EntryResolver.swift` | 启动器解析（路径在管理器侧确认；命令名由 helper 在登录 shell 的 PATH 中查找）、表单预览用的 `LoginShellLookup`、各 CLI 的参数规则 |
| `TermHarborCore/Sessions.swift` | 会话登记：配置快照、启动 cwd 与实际 cwd、CLI 会话 ID、状态、证据 |
| `TermHarborCore/LaunchCoordinator.swift` | 统一启动路径：启动器首页新建、窗口「＋」 |
| `TermHarborCore/LaunchExecutor.swift` | 执行器接口、回执与替身执行器 `MockLaunchExecutor` |
| `TermHarborCore/LaunchTicket.swift` | 数据目录布局、一次性启动票据、helper 回报 |
| `TermHarborCore/TerminalLaunchExecutor.swift` | 写票据并在终端页中运行固定 helper |
| `TermHarborCore/TerminalScripting.swift` | 终端控制接口、进程检查接口与错误类型 |
| `TermHarborCore/TerminalSessionManager.swift` | 新建（防重复点击）、核对、切换、重命名、关闭、移除记录 |
| `TermHarborCore/SystemProcessInspector.swift` | 用 sysctl / libproc 读取 PID、启动时间、控制终端、cwd、argv |
| `TermHarborCore/AgentSessions.swift` | 原生会话 ID 的定位、发现与占用检查（含 Codex 按时间与目录对应）；启动器进程登记读取（均只读） |
| `TermHarborCore/HistoryIndex.swift` | 对话历史只读解析（Claude / Codex / Grok）、搜索、按目录关联、缓存（`history-cache.json`，带版本号） |
| `TermHarborApp/AppController.swift` | 界面与核心的唯一接口：配置 CRUD、新建 / 切换 / 改名 / 关闭 / 移除、后台串行执行、每 2 秒核对；数据目录加锁（`flock`） |
| `TermHarborApp/AppDelegate.swift` | 应用入口逻辑、命令行参数与测试模式的数据目录检查 |
| `TermHarborApp/EmbeddedTerminals.swift` | 内嵌终端页（SwiftTerm `LocalProcessTerminalView`），实现 `TerminalScripting`；关闭页时回收同一 TTY 的后台作业 |
| `TermHarborApp/TerminalLook.swift` | 只读 Terminal.app 默认描述文件的字体与配色；SF Mono 仅在本进程内注册 |
| `TermHarborApp/LauncherWindowController.swift` | 启动器：首页、配置管理、三栏表单 |
| `TermHarborApp/SessionWindowController.swift` | 某一配置的单一窗口：左栏（可拖动、可收起）+ 标题条与终端页 |
| `TermHarborApp/FileTreePanel.swift` | 右侧「项目文件」面板：按对话目录建树（只含本窗口 CLI 的对话）、搜索、预览；点击对话把其工作目录复制到剪贴板 |
| `TermHarborApp/SessionPresentation.swift` | 会话名称、状态、cwd 的显示规则（纯函数） |
| `TermHarborApp/Views.swift`、`Theme.swift` | 通用视图与色板 |
| `TermHarborApp/L10n.swift` | 界面文字本地化：代码只写英文键，繁体中文在 `packaging/zh-Hant.lproj/Localizable.strings`；核心库的英文消息按表中格式翻译 |
| `TermHarborApp/SelfTest.swift` | 界面自检（真实内嵌终端 + 替身 CLI） |
| `TermHarborApp/TerminalCheck.swift` | 终端兼容性检查（替身 TUI）、对话历史检查与真实 Agent 验收 |
| `TermHarbor/` | 应用入口 |
| `termharbor-launch/` | 固定 helper：领取票据 → chdir → posix_spawn 启动器 → 回报身份 → 等待 → 回报退出码 |

## 关键规则

- 首次启动没有任何预置配置，也不探测本机 CLI；配置全部由用户新增。
- 新建会话的初始 cwd 是家目录；会话的实际 cwd 另行记录。
- 每次启动都读取当前配置；从已有会话或窗口发起时，配置已删除或 CLI 类型已变更即拒绝。
- 启动器原文不拆分、不追加参数、找不到时不改用其他入口。参数以数组传递，CLI 会话 ID 只接受 UUID。
- 所有检查在调用执行器前完成；执行器每次请求只调用一次，失败不重试，原因记入会话状态。

## 启动器解析（v0.1.1 起只有一条规则）

启动器必须填写。从 Finder 启动的应用只拿到 launchd 的极简 PATH，因此命令名不在应用进程中查找，而是与 Terminal 一样以用户登录 shell 的环境为准：

- **命令名**（不含 `/`）：启动请求只携带命令名（`commandName`），由终端页中的 helper 在交互式登录 shell（`-l -i`，读取 `.zprofile` 与 `.zshrc`）传下来的 PATH 中按目录顺序查找可执行文件；找不到时回报失败并以退出码 127 结束，不改用其他命令。只认文件，不经过 shell 中同名的别名或函数。含空格等字符的命令名直接拒绝。
- **路径**（含 `/`）：`~/` 按家目录展开，必须是绝对路径；启动前在管理器侧确认存在且可执行，请求记录解析后的绝对路径。
- **表单预览**：`LaunchCoordinator.resolveEntry` 只解析不启动。命令名由 `LoginShellLookup` 取同一个登录 shell 的 PATH 后按相同顺序查找（会运行用户的 shell 启动文件，约零点几秒，在后台执行）。
- 旧版本允许留空（表示默认命令）；`LaunchProfile` 读回空启动器时补成该 CLI 的默认命令。v0.1 及以前按 `/etc/paths`、`/etc/paths.d` 与固定目录构造的搜索路径（`CommandSearchPath`）已删除。

## 会话身份（命名沿用 Step 2–3，内嵌终端中的对应见「演变说明」）

```
配置 ID ─┬─ 会话 ID ─ 请求 ID ─ 票据 ID ─ helper 回报（PID + 启动时间 + TTY）
         └─ 配置快照                         │
Terminal 实例（PID + 启动时间）─ 窗口 ID ─ 标签 TTY ┘
```

- 只有 PID、启动时间、控制终端与绑定 TTY 全部一致，且 Terminal 实例相同、窗口 ID 与 TTY 出现在当前窗口列表中，才算“运行中 / 窗口打开”。
- 窗口标题、索引、会话名称都不参与身份判断。Terminal 重启后窗口 ID 会重新编号，旧绑定一律作废。
- 进程状态（运行中 / 已退出 / 未知 / 失败）与窗口状态（打开 / 已关闭 / 未知）分开记录：CLI 退出后窗口可能仍开着。
- 实际 cwd 来自 `proc_pidinfo` 读取的 CLI 进程目录（`directorySource = observed`）；进程结束后保留最后值并标记 `stale`；从未观察到时为 `launchOnly`，只有启动 cwd。

## 真实 CLI 接入

```
终端页 shell
  └─ termharbor-launch（沙箱外，监管进程，忽略 Ctrl-C，转发挂断/终止）
       └─ 启动器（同一 PID 一直 exec 到 CLI）
            Claude：用户配置的启动器 → claude
            Codex ：codex（不追加任何参数）
```

- 启动器为命令名时，管理器不解析，由终端页中的 helper 按登录 shell 的 PATH 查找后执行（见「启动器解析」），不附加任何沙箱。需要沙箱时，填写相应启动脚本的路径。
- 参数：Claude 新建 `--session-id <UUID>`；Codex、Grok 新建无参数。自定义启动脚本应转发传入参数。v0.1.1 起不再由 TermHarbor 发起 Resume（核心中的 Resume 代码已删除），旧记录中的 `resumed` 证据读回时按 `recordFound` 处理。
- 证据（`ManagedSession.evidence`，只在有直接证据时设置）：
  - `helperStarted`：helper 回报了启动器身份；
  - `guardRegistered`：启动器登记的 PID 和启动时间均与实际进程一致。登记目录用 `defaults write local.termharbor.app GuardRegistryDirectory <目录>` 设置，未设置时不判断这一项；
  - `cliObserved`：同一 PID 的进程映像已变为 CLI 本体；
  - `sandbox = inferredFromGuardChain`：前两项同时成立。这是根据启动链的推断，没有公开接口可回读进程的有效 Seatbelt 规则；
  - `exitCode` / `exitSignal`：helper 回报。未见 CLI 本体且非零退出 → 启动失败，界面显示退出原因。
- 原生会话 ID：Claude 预先指定（`assigned`），见到 `~/.claude/projects/*/<ID>.jsonl` 后为 `recordFound`；Codex 从进程（含子进程）打开的 `~/.codex/sessions/**/rollout-*-<ID>.jsonl` 唯一发现（`openByProcess`）；Codex 会话由 `codex app-server` 守护进程持有、进程上看不到记录文件时，按启动时间与目录唯一对应（`matchedByTimeAndDirectory`），有多个候选或已被认领时不猜。
- 参数转发检查（`nativeIDInArguments`）：对已指定、已找到记录的会话核对 CLI 本体的 argv 是否带有会话 ID；启动器丢掉了 ID 时不再认定这个会话 ID。
- 真实环境验收：应用的 `--agent-check`（见上文「应用参数」），须在非沙箱终端运行并经用户授权。
