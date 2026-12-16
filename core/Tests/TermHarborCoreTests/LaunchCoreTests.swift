import Foundation
import Testing
@testable import TermHarborCore

/// 临时目录夹具：家目录、PATH 目录与启动器路径均含空格；启动器为假脚本，测试中从不执行。
final class Fixture {
    let root: URL
    let home: String
    let pathDir: String
    let guardPath: String
    let storeURL: URL
    let store: ProfileStore
    let executor = MockLaunchExecutor()
    let coordinator: LaunchCoordinator

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermHarbor Tests \(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home dir 家").path
        pathDir = root.appendingPathComponent("bin dir").path
        guardPath = root.appendingPathComponent("My Tools/claude-guard").path
        try Self.makeDirectory(home)
        try Self.makeExecutable(guardPath)
        try Self.makeExecutable(pathDir + "/codex")
        try Self.makeExecutable(pathDir + "/grok")
        storeURL = root.appendingPathComponent("support/profiles.json")
        store = ProfileStore(fileURL: storeURL)
        coordinator = LaunchCoordinator(
            store: store, executor: executor,
            environment: LaunchEnvironment(homeDirectory: home))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func directory(_ name: String) throws -> String {
        let path = root.appendingPathComponent(name).path
        try Self.makeDirectory(path)
        return path
    }

    static func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    static func makeExecutable(_ path: String, mode: Int = 0o755) throws {
        try makeDirectory((path as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\nexit 99\n".utf8),
                                       attributes: [.posixPermissions: mode])
    }
}

@Test func profileCRUDPersistsAndKeepsProfilesIndependent() throws {
    let f = try Fixture()
    // 首次启动：没有任何预置配置，读取也不会生成配置文件。
    #expect(try f.store.all().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: f.storeURL.path))
    let claude = try f.store.create(ProfileDraft(name: "  本机 Claude  ", cli: .claudeCode, entry: f.guardPath))
    let codexA = try f.store.create(ProfileDraft(name: "Codex A", cli: .codex, entry: "codex"))
    let codexB = try f.store.create(ProfileDraft(name: "Codex B", cli: .codex, entry: "codex"))
    #expect(claude.name == "本机 Claude")
    #expect(Set([claude.id, codexA.id, codexB.id]).count == 3)

    let edited = try f.store.update(id: codexA.id, with: ProfileDraft(name: "Codex A2", cli: .codex, entry: "/opt/x/codex"))
    #expect(edited.id == codexA.id)
    let copy = try f.store.duplicate(id: codexA.id)
    #expect(copy.id != codexA.id && copy.name == "Codex A2 Copy" && copy.entry == "/opt/x/codex" && copy.cli == .codex)
    try f.store.delete(id: codexA.id)

    // 其他配置不受影响；重新打开同一文件得到相同内容（模拟重启）。
    let reopened = try ProfileStore(fileURL: f.storeURL).all()
    #expect(reopened == [claude, codexB, copy])
    #expect(try f.store.profile(id: codexA.id) == nil)

    #expect(throws: ProfileError.notFound(codexA.id)) { try f.store.update(id: codexA.id, with: ProfileDraft(name: "x", cli: .codex, entry: "codex")) }
    #expect(throws: ProfileError.self) { try f.store.create(ProfileDraft(name: "   ", cli: .codex, entry: "codex")) }
    #expect(throws: ProfileError.self) { try f.store.create(ProfileDraft(name: "x", cli: .codex, entry: "codex\n--yolo")) }

    let mode = try FileManager.default.attributesOfItem(atPath: f.storeURL.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)

    // 旧版字段（工作目录、沙箱、代理）读取时被忽略；损坏文件报错且不被覆盖。
    let legacy = """
    {"schemaVersion":1,"profiles":[{"id":"\(claude.id)","name":"旧","cli":"claude-code","entry":"claude-guard","cwd":"~/work","sandbox":"x","proxy":"x"}]}
    """
    try Data(legacy.utf8).write(to: f.storeURL)
    #expect(try f.store.all() == [LaunchProfile(id: claude.id, name: "旧", cli: .claudeCode, entry: "claude-guard")])
    try Data("{oops".utf8).write(to: f.storeURL)
    #expect(throws: ProfileError.self) { try f.store.create(ProfileDraft(name: "x", cli: .codex, entry: "codex")) }
    #expect(try String(contentsOf: f.storeURL, encoding: .utf8) == "{oops")
}

@Test func eachNewSessionProducesExactlyOneRequestWithArgvArray() throws {
    let f = try Fixture()
    let claude = try f.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: f.guardPath))
    let codex = try f.store.create(ProfileDraft(name: "Codex", cli: .codex, entry: "codex"))

    let s1 = try f.coordinator.startNewSession(profileID: claude.id)
    #expect(f.executor.requests.count == 1)
    let r1 = try #require(f.executor.requests.last)
    #expect(r1.profileID == claude.id && r1.cli == .claudeCode)
    #expect(r1.entry == f.guardPath && r1.executablePath == f.guardPath)
    #expect(r1.argv == [f.guardPath, "--session-id", try #require(s1.nativeSessionID).value])
    #expect(r1.workingDirectory == f.home)
    #expect(r1.managerSessionID == s1.id && s1.status == .dispatched && s1.launchDirectory == f.home)

    let s2 = try f.coordinator.startNewSession(profileID: codex.id)
    #expect(f.executor.requests.count == 2)
    let r2 = try #require(f.executor.requests.last)
    // 命令名交给终端页中的 helper 在登录环境的 PATH 中查找；配置原文保持“codex”，不追加 --cd 等参数。
    #expect(r2.entry == "codex" && r2.commandName == "codex" && r2.argv == ["codex"] + CodexTitle.launchArguments)
    #expect(r2.nativeSessionID == nil && s2.nativeSessionID == nil && r2.workingDirectory == f.home)

    // 左栏“＋”：同一配置再开一页，恰好一个新请求，会话 ID 互不相同。
    let s3 = try f.coordinator.startNewSession(inWindowOf: s1.profileSnapshot)
    #expect(f.executor.requests.count == 3)
    #expect(s3.id != s1.id && s3.nativeSessionID != s1.nativeSessionID && s3.profileID == claude.id)
    #expect(Set(f.executor.requests.map(\.requestID)).count == 3)
}

@Test func invalidEntriesAndExecutorFailuresAreReportedWithoutSubstitution() throws {
    let f = try Fixture()
    try Fixture.makeExecutable(f.root.appendingPathComponent("plain.txt").path, mode: 0o644)
    let cases: [(String, LaunchError)] = [
        ("codex --profile example", .entryMustBeAbsolute("codex --profile example")),
        (f.root.appendingPathComponent("missing/claude-guard").path, .entryNotFound(f.root.appendingPathComponent("missing/claude-guard").path)),
        (f.root.appendingPathComponent("plain.txt").path, .entryNotExecutable(f.root.appendingPathComponent("plain.txt").path)),
        (f.root.path, .entryNotExecutable(f.root.path)),
        ("bin/codex", .entryMustBeAbsolute("bin/codex")),
    ]
    for (entry, expected) in cases {
        let p = try f.store.create(ProfileDraft(name: "bad", cli: .claudeCode, entry: entry))
        #expect(throws: expected) { try f.coordinator.startNewSession(profileID: p.id) }
    }
    #expect(f.executor.requests.isEmpty && f.coordinator.registry.all().isEmpty)

    // 执行器失败：只调用一次，不重试；会话记为失败并保留原因。
    let ok = try f.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: f.guardPath))
    f.executor.failNextLaunch("模拟终端拒绝")
    #expect(throws: LaunchError.executorFailed("模拟终端拒绝")) { try f.coordinator.startNewSession(profileID: ok.id) }
    #expect(f.executor.requests.count == 1)
    #expect(f.coordinator.registry.all().map(\.status) == [.failed("模拟终端拒绝")])

    #expect(NativeSessionID("--dangerously-skip-permissions") == nil)
}

@Test func profileEditDeleteAndCLIChangeDoNotRelaunchOldIdentity() throws {
    let f = try Fixture()
    let altGuard = f.root.appendingPathComponent("Other Tools/claude-guard").path
    try Fixture.makeExecutable(altGuard)
    let profile = try f.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: f.guardPath))
    let session = try f.coordinator.startNewSession(profileID: profile.id)
    try f.coordinator.registry.markExited(sessionID: session.id)

    // 编辑启动器：新启动采用新入口，已有会话快照不变。
    try f.store.update(id: profile.id, with: ProfileDraft(name: "Claude 改名", cli: .claudeCode, entry: altGuard))
    let next = try f.coordinator.startNewSession(inWindowOf: session.profileSnapshot)
    #expect(f.executor.requests.last?.executablePath == altGuard)
    #expect(f.coordinator.registry.session(id: session.id)?.profileSnapshot.entry == f.guardPath)
    #expect(next.profileSnapshot.name == "Claude 改名")
    try f.coordinator.registry.markExited(sessionID: next.id)
    let count = f.executor.requests.count

    // 改 CLI 类型：窗口“＋”拒绝。
    try f.store.update(id: profile.id, with: ProfileDraft(name: "Claude 改名", cli: .codex, entry: "codex"))
    let changed = LaunchError.cliTypeChanged(profileID: profile.id, expected: .claudeCode, actual: .codex)
    #expect(throws: changed) { try f.coordinator.startNewSession(inWindowOf: session.profileSnapshot) }

    // 删除后以同名重建：得到新 ID，旧会话仍不能借用。
    try f.store.delete(id: profile.id)
    let recreated = try f.store.create(ProfileDraft(name: "Claude", cli: .claudeCode, entry: f.guardPath))
    #expect(recreated.id != profile.id)
    #expect(throws: LaunchError.profileNotFound(profile.id)) { try f.coordinator.startNewSession(inWindowOf: session.profileSnapshot) }
    #expect(f.executor.requests.count == count)
}
