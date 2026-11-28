import Foundation
import Testing
@testable import TermHarborCore

/// Step 5：对话历史（只读解析、搜索、目录关联、缓存）、Codex 会话按时间与目录对应、启动器未转发会话 ID 的检测。
/// 全部使用替身记录，不读取真实的 CLI 数据。
@Test func historyParsesSearchesAndMatchesSessionsWithoutTouchingRealData() throws {
    let t = try TerminalFixture()
    let root = t.base.root.appendingPathComponent("agent data")
    let roots = AgentDataRoots(claudeProjects: root.appendingPathComponent("claude/projects"),
                               codexSessions: root.appendingPathComponent("codex/sessions"),
                               grokSessions: root.appendingPathComponent("grok/sessions"))
    let project = t.base.root.appendingPathComponent("專案 it's").path
    try Fixture.makeDirectory(project)
    func put(_ url: URL, _ lines: [String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.joined(separator: "\n").utf8).write(to: url)
    }
    func json(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self) }

    // Claude：custom-title 优先于 ai-title；跳过 api-request、isMeta、子代理、命令注入与工具块；容忍半行。
    let claudeID = "aaaaaaaa-1111-4222-8333-444455556666"
    let claudeFile = roots.claudeProjects.appendingPathComponent("-proj/\(claudeID).jsonl")
    try put(claudeFile, [
        #"{"type":"api-request","body":"不应出现"}"#,
        json(["type": "ai-title", "aiTitle": "AI 标题", "sessionId": claudeID]),
        json(["type": "custom-title", "customTitle": "我的標題 🧭", "sessionId": claudeID]),
        json(["type": "user", "sessionId": claudeID, "cwd": project, "timestamp": "2026-11-20T01:00:00.000Z",
              "message": ["role": "user", "content": "<command-name>/clear</command-name>"]]),
        json(["type": "user", "isMeta": true, "sessionId": claudeID, "message": ["role": "user", "content": "元信息不应出现"]]),
        json(["type": "user", "sessionId": claudeID, "cwd": project, "timestamp": "2026-11-20T01:00:01.000Z",
              "message": ["role": "user", "content": "請修正登入錯誤"]]),
        json(["type": "assistant", "sessionId": claudeID, "timestamp": "2026-11-20T01:00:09.000Z",
              "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "思考不应出现"], ["type": "text", "text": "已修正"]]]]),
        #"{"type":"user","sessionId":"#,
    ])
    // 子目录中的子代理记录不列为对话。
    try put(roots.claudeProjects.appendingPathComponent("-proj/\(claudeID)/subagents/agent-1.jsonl"),
            [json(["type": "user", "sessionId": "bbbbbbbb-1111-4222-8333-444455556666", "message": ["role": "user", "content": "子代理"]])])
    // Codex：标题来自 session_index；子代理会话不列出。
    let codexID = "0199aaaa-bbbb-7ccc-8ddd-000000000001"
    try put(roots.codexSessions.appendingPathComponent("2026/11/20/rollout-2026-11-20T02-00-00-\(codexID).jsonl"), [
        json(["timestamp": "2026-11-20T02:00:00.000Z", "type": "session_meta", "payload": ["id": codexID, "cwd": project]]),
        json(["timestamp": "2026-11-20T02:00:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "开发者指令不应出现"]]]]),
        json(["timestamp": "2026-11-20T02:00:02.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "# AGENTS.md instructions for /x"]]]]),
        json(["timestamp": "2026-11-20T02:00:03.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "整理 README"]]]]),
    ])
    try put(roots.codexIndex, [json(["id": codexID, "thread_name": "README 整理", "updated_at": "2026-11-20T02:00:03Z"])])
    try put(roots.codexSessions.appendingPathComponent("2026/11/20/rollout-2026-11-20T02-05-00-0199aaaa-bbbb-7ccc-8ddd-000000000009.jsonl"),
            [json(["type": "session_meta", "payload": ["id": "0199aaaa-bbbb-7ccc-8ddd-000000000009", "cwd": project, "thread_spawn": ["parent_thread_id": codexID]]])])
    // Grok：summary.json + chat_history.jsonl，跳过合成消息。
    let grokID = "0199aaaa-bbbb-7ccc-8ddd-000000000003"
    let grokDir = roots.grokSessions.appendingPathComponent("%2Fx/\(grokID)")
    try put(grokDir.appendingPathComponent("summary.json"), [json(["info": ["id": grokID, "cwd": "/elsewhere"], "session_summary": "Grok 摘要", "updated_at": "2026-11-19T00:00:00Z"])])
    try put(grokDir.appendingPathComponent("chat_history.jsonl"), [
        json(["type": "user", "content": "合成", "synthetic_reason": "x"]),
        // Grok 的提问包在 <user_query> 中，旁边是 <user_info> 环境块。
        json(["type": "user", "content": [["type": "text", "text": "<user_info>環境</user_info>"], ["type": "text", "text": "<user_query>\nGrok 問題\n</user_query>"]]])])

    let cacheURL = t.base.root.appendingPathComponent("cache/history.json")
    let index = HistoryIndex(roots: roots, cacheURL: cacheURL)
    let entries = index.refresh()
    #expect(entries.map(\.title) == ["README 整理", "我的標題 🧭", "Grok 摘要"])   // 按更新时间倒序
    #expect(entries.first { $0.cli == .grok }?.recent.map(\.text) == ["Grok 問題"])   // 只取 <user_query> 中的提问
    let claude = try #require(entries.first { $0.cli == .claudeCode })
    #expect(claude.nativeID.value == claudeID && claude.cwd == project)
    #expect(claude.recent.map(\.text) == ["請修正登入錯誤", "已修正"])
    for hidden in ["不应出现", "子代理", "/clear", "AGENTS.md", "合成"] { #expect(!entries.contains { $0.searchText.contains(hidden.lowercased()) }) }
    #expect(HistoryIndex.search(entries, query: "readme 整理").map(\.cli) == [.codex])
    #expect(HistoryIndex.search(entries, query: "登入 已修正").map(\.cli) == [.claudeCode])
    #expect(Set(HistoryIndex.related(entries, to: t.base.root.path).map(\.cli)) == [.claudeCode, .codex])
    // 缓存：再次读取得到相同结果；记录文件从未被修改。
    let before = try Data(contentsOf: claudeFile)
    #expect(HistoryIndex(roots: roots, cacheURL: cacheURL).refresh() == entries)

    // 升级后可丢弃不兼容的索引，并从原始记录重新建立可供下次启动使用的缓存。
    var oldCache = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
    oldCache["version"] = -1
    try JSONSerialization.data(withJSONObject: oldCache).write(to: cacheURL)
    let upgraded = HistoryIndex(roots: roots, cacheURL: cacheURL)
    #expect(upgraded.cachedEntries().isEmpty)
    #expect(upgraded.refresh() == entries)
    #expect(HistoryIndex(roots: roots, cacheURL: cacheURL).cachedEntries() == entries)
    #expect(try Data(contentsOf: claudeFile) == before)
    // 面板打开期间的定时检查（newOnly）：新对话立即出现；已列出、仍在变化的对话不重新解析，留待完整刷新。
    let quick = HistoryIndex(roots: roots, cacheURL: cacheURL)
    _ = quick.refresh()
    try put(claudeFile, [String(decoding: before, as: UTF8.self),
                         json(["type": "user", "sessionId": claudeID, "cwd": project, "message": ["role": "user", "content": "後來的提問"]])])
    try put(roots.claudeProjects.appendingPathComponent("-proj/cccccccc-1111-4222-8333-444455556666.jsonl"),
            [json(["type": "user", "sessionId": "cccccccc-1111-4222-8333-444455556666", "cwd": project, "message": ["role": "user", "content": "新對話"]])])
    let afterQuick = quick.refresh(newOnly: true)
    #expect(afterQuick.contains { $0.title == "新對話" })
    #expect(afterQuick.first { $0.nativeID.value == claudeID }?.recent.map(\.text) == ["請修正登入錯誤", "已修正"])
    #expect(quick.refresh().first { $0.nativeID.value == claudeID }?.recent.last?.text == "後來的提問")

    // 回归：提问只在 event_msg 的 user_message 中（response_item 里只有 AGENTS.md 前言）时，仍取得标题与提问。
    let eventFile = t.base.root.appendingPathComponent("rollout-2026-11-27T12-00-00-0199aaaa-bbbb-7ccc-8ddd-000000000007.jsonl")
    try put(eventFile, [
        json(["type": "session_meta", "payload": ["id": "0199aaaa-bbbb-7ccc-8ddd-000000000007", "cwd": project]]),
        json(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "# AGENTS.md instructions for /x"]]]]),
        json(["type": "event_msg", "payload": ["type": "user_message", "message": "檢查這個專案"]]),
        json(["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "好的"]]]]),
    ])
    let fromEvent = try #require(HistoryIndex.parseCodex(eventFile.path, modified: Date(), titles: [:]))
    #expect(fromEvent.title == "檢查這個專案" && fromEvent.recent.map(\.text) == ["檢查這個專案", "好的"])
    // 回归：source.subagent 标记的派生子代理不列为对话。
    let spawned = t.base.root.appendingPathComponent("rollout-2026-11-27T12-00-01-0199aaaa-bbbb-7ccc-8ddd-000000000008.jsonl")
    try put(spawned, [json(["type": "session_meta", "payload": ["id": "0199aaaa-bbbb-7ccc-8ddd-000000000008", "cwd": project,
                                                               "source": ["subagent": ["thread_spawn": ["parent_thread_id": codexID]]]]])])
    #expect(HistoryIndex.parseCodex(spawned.path, modified: Date(), titles: [:]) == nil)
    // 回归：打开后没有提问的会话（只有 session_meta，或只有 AGENTS.md 前言）不列出，即使 session_index 中有名称。
    let empty = t.base.root.appendingPathComponent("rollout-2026-11-27T18-53-00-0199aaaa-bbbb-7ccc-8ddd-00000000000a.jsonl")
    try put(empty, [json(["type": "session_meta", "payload": ["id": "0199aaaa-bbbb-7ccc-8ddd-00000000000a", "cwd": project]]),
                    json(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "# AGENTS.md instructions for /x"]]]])])
    #expect(HistoryIndex.parseCodex(empty.path, modified: Date(), titles: ["0199aaaa-bbbb-7ccc-8ddd-00000000000a": "名稱"]) == nil)

    // Codex 守护进程：按时间与目录对应；有两个候选或已被认领时不猜。
    let locator = NativeSessionLocator(roots: roots, inspector: t.world)
    // 之前写入的替身记录都是“早已存在”的：把创建时间改到过去。
    if let e = FileManager.default.enumerator(at: roots.codexSessions, includingPropertiesForKeys: nil) {
        while let url = e.nextObject() as? URL {
            try? FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -86400)], ofItemAtPath: url.path)
        }
    }
    let start = Date()
    let liveID = "0199aaaa-bbbb-7ccc-8ddd-000000000005"
    try put(roots.codexSessions.appendingPathComponent("2026/11/27/rollout-2026-11-27T10-00-00-\(liveID).jsonl"),
            [json(["type": "session_meta", "payload": ["id": liveID, "cwd": project]])])
    #expect(locator.matchByTimeAndDirectory(cli: .codex, startedAt: start, directory: project, excluding: [])?.value == liveID)
    #expect(locator.matchByTimeAndDirectory(cli: .codex, startedAt: start, directory: project, excluding: [NativeSessionID(liveID)!]) == nil)
    try put(roots.codexSessions.appendingPathComponent("2026/11/27/rollout-2026-11-27T10-00-01-0199aaaa-bbbb-7ccc-8ddd-000000000006.jsonl"),
            [json(["type": "session_meta", "payload": ["id": "0199aaaa-bbbb-7ccc-8ddd-000000000006", "cwd": project]])])
    #expect(locator.matchByTimeAndDirectory(cli: .codex, startedAt: start, directory: project, excluding: []) == nil)

    // 启动器没有把 --session-id 转发给 CLI（例如以子进程调用、不传 "$@" 的脚本）：不再认定这个会话 ID。
    let wrapper = try t.base.store.create(ProfileDraft(name: "包装脚本", cli: .claudeCode, entry: t.base.guardPath))
    let created = try t.manager.createSession(profileID: wrapper.id, clickID: UUID())
    let assigned = try #require(created.nativeSessionID)
    try put(t.roots.claudeProjects.appendingPathComponent("-p/\(assigned.value).jsonl"), [json(["type": "user", "sessionId": assigned.value])])
    let pid = t.world.windows[0].tabs[0].pid!
    // 回归：记录已经存在，在见到 CLI 本体之前证据已升级为 recordFound，之后仍须检查参数。
    t.manager.refresh()
    #expect(t.session(created.id).nativeSessionEvidence == .recordFound)
    t.world.exec(pid, image: "/bin/zsh")
    let child: Int32 = 7777
    t.world.processes[child] = ProcessSnapshot(identity: ProcessIdentity(pid: child, startMicroseconds: 1), tty: t.world.processes[pid]!.tty,
                                               cwd: project, executablePath: "/opt/homebrew/bin/claude")
    t.world.argv[child] = ["claude"]
    t.world.childMap[pid] = [child]
    t.manager.refresh()
    let s = t.session(created.id)
    #expect(s.evidence.nativeIDInArguments == false && s.nativeSessionID == nil && s.status == .running)
}
