import Foundation
import Testing
@testable import TermHarborCore

/// 启动器解析（只有一条规则）：路径在管理器侧确认；命令名与 Terminal 一样在登录 shell 的 PATH 中查找。
/// 所有可执行文件都是临时假脚本，测试中从不执行。
@Test func commandNamesUseTheLoginShellAndPathsResolveExplicitly() throws {
    let f = try Fixture()
    let first = try f.directory("first dir")
    let spaced = try f.directory("Cli Tools 工具")
    try Fixture.makeExecutable(first + "/codex", mode: 0o644)          // 不可执行
    try Fixture.makeExecutable(spaced + "/my agent")
    let coordinator = LaunchCoordinator(store: f.store, executor: f.executor, environment: LaunchEnvironment(homeDirectory: f.home))

    // 命令名：预览用登录 shell 查找（这里注入替身）；找不到明确报错。
    let lookup: (String) -> String? = { $0 == "grok" ? f.pathDir + "/grok" : nil }
    #expect(try coordinator.resolveEntry("grok", lookup: lookup) == EntryResolution(entry: "grok", executablePath: f.pathDir + "/grok", method: .loginShell))
    #expect(throws: LaunchError.commandNotFound("claude-guard")) { try coordinator.resolveEntry("claude-guard", lookup: lookup) }
    #expect(throws: LaunchError.entryMustBeAbsolute("codex --profile x")) { try coordinator.resolveEntry("codex --profile x", lookup: lookup) }
    // 路径：含空格照常；不可执行报错。
    #expect(try coordinator.resolveEntry(spaced + "/my agent", lookup: lookup)
            == EntryResolution(entry: spaced + "/my agent", executablePath: spaced + "/my agent", method: .path))
    #expect(throws: LaunchError.entryNotExecutable(first + "/codex")) { try coordinator.resolveEntry(first + "/codex", lookup: lookup) }

    // 启动：命令名交给终端页中的 helper 查找（请求只带命令名）；路径带解析结果。
    let named = try f.store.create(ProfileDraft(name: "Grok", cli: .grok, entry: "grok"))
    _ = try coordinator.startNewSession(profileID: named.id)
    #expect(f.executor.requests.last?.commandName == "grok" && f.executor.requests.last?.argv == ["grok"])
    let path = try f.store.create(ProfileDraft(name: "Agent", cli: .codex, entry: spaced + "/my agent"))
    _ = try coordinator.startNewSession(profileID: path.id)
    #expect(f.executor.requests.last?.argv == [spaced + "/my agent"] + CodexTitle.launchArguments && f.executor.requests.last?.commandName == nil)

    // 启动器不能为空；旧版本保存的空启动器读回时补成该 CLI 的默认命令。
    #expect(throws: ProfileError.invalidEntry("Launcher cannot be empty")) { try ProfileDraft(name: "x", cli: .codex, entry: "  ").validated() }
    let legacy = Data(#"{"id":"\#(UUID().uuidString)","name":"舊","cli":"grok","entry":""}"#.utf8)
    #expect(try JSONDecoder().decode(LaunchProfile.self, from: legacy).entry == "grok")

    // 回归（盲测 D1）：只写在 .zshrc 中的 PATH（如 Grok 安装器加入的 ~/.grok/bin），表单预览也能找到。
    let zdot = try f.directory("zdotdir")
    let onlyInRC = try f.directory("only in zshrc")
    try Fixture.makeExecutable(onlyInRC + "/rc-only-cli")
    try "export PATH=\"\(onlyInRC):$PATH\"\n".write(toFile: zdot + "/.zshrc", atomically: true, encoding: .utf8)
    let env = ["HOME": f.home, "ZDOTDIR": zdot, "PATH": "/usr/bin:/bin"]
    #expect(LoginShellLookup.find("rc-only-cli", shell: "/bin/zsh", environment: env) == onlyInRC + "/rc-only-cli")
    #expect(LoginShellLookup.find("no-such-cli-xyz", shell: "/bin/zsh", environment: env) == nil)
}
