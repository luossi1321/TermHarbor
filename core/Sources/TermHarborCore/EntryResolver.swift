import Foundation

/// 启动器的解析规则（只有一条路径）：
/// - 含 `/` 的是路径：`~/` 开头按家目录展开，展开后必须是绝对路径，启动前在管理器侧确认存在且可执行；
/// - 不含 `/` 的是命令名：与 Terminal 一样，在用户登录 shell（交互式，读取 `.zprofile` 与 `.zshrc`）的 PATH 中查找。
///   启动时由终端页中的 helper 查找（找不到时该页以退出码 127 失败）；配置表单的预览用 `LoginShellLookup` 做同样的查找。
/// - 入口原文整体当作一个文件名或命令名，不按空格拆分参数，不做 shell 展开；
/// - 找不到或不可执行时报错，绝不改用其他入口。
enum EntryResolver {
    static func resolvePath(_ entry: String, homeDirectory: String) throws -> String {
        let fm = FileManager.default
        var path = entry
        if path.hasPrefix("~/") {
            path = (homeDirectory as NSString).appendingPathComponent(String(path.dropFirst(2)))
        }
        guard path.hasPrefix("/") else { throw LaunchError.entryMustBeAbsolute(entry) }
        path = URL(fileURLWithPath: path).standardized.path
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw LaunchError.entryNotFound(entry)
        }
        guard !isDirectory.boolValue, fm.isExecutableFile(atPath: path) else {
            throw LaunchError.entryNotExecutable(path)
        }
        return path
    }

    /// 在给定目录列表中按序查找命令名，取第一个可执行文件（跳过同名目录与不可执行文件）。
    static func find(_ name: String, in directories: [String]) -> String? {
        let fm = FileManager.default
        for directory in directories where directory.hasPrefix("/") {
            let candidate = (directory as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue, fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

/// 启动器解析结果，可直接展示给用户核对（如“codex → /opt/homebrew/bin/codex”）。
public struct EntryResolution: Equatable, Sendable {
    public enum Method: Equatable, Sendable {
        /// 配置中填写的是路径。
        case path
        /// 配置中填写的是命令名，在登录 shell 的 PATH 中找到。
        case loginShell
    }

    /// 配置中的启动器原文。
    public let entry: String
    /// 解析得到的可执行文件绝对路径（不跟随符号链接，保留用户可识别的路径）。
    public let executablePath: String
    public let method: Method

    public init(entry: String, executablePath: String, method: Method) {
        self.entry = entry
        self.executablePath = executablePath
        self.method = method
    }
}

/// 在用户登录 shell 的 PATH 中查找命令名，供配置表单预览。
/// 与终端页启动时完全相同：取交互式登录 shell（读取 `.zprofile` 与 `.zshrc`）得到的 PATH，再按目录顺序找可执行文件，
/// 与 helper 的做法一致。shell 中的别名与函数不算（helper 直接执行文件，不经过它们）。
/// 会执行用户的 shell 启动文件，耗时约零点几秒，只在表单中按需调用，不在启动路径上使用。
public enum LoginShellLookup {
    public static var userShell: String { String(cString: getpwuid(getuid())!.pointee.pw_shell) }

    /// 返回绝对路径；找不到、shell 出错或超时（默认 5 秒）时返回 nil。
    public static func find(_ name: String, shell: String = userShell, environment: [String: String]? = nil, timeout: TimeInterval = 5) -> String? {
        guard LaunchHelper.isPlainCommand(name), let path = loginPATH(shell: shell, environment: environment, timeout: timeout) else { return nil }
        return EntryResolver.find(name, in: path.split(separator: ":").map(String.init))
    }

    /// 登录 shell 的 PATH。shell 启动文件可能先打印其他内容，因此用标记行定位。
    static func loginPATH(shell: String, environment: [String: String]?, timeout: TimeInterval) -> String? {
        let marker = "TERMHARBOR_PATH="
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf '\\n%s%s\\n' '\(marker)' \"$PATH\""]
        var env = environment ?? ProcessInfo.processInfo.environment
        env["TERM"] = "dumb"
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { process.terminate(); return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).last { $0.hasPrefix(marker) }.map { String($0.dropFirst(marker.count)) }
    }
}

/// 按 CLI 类型生成参数数组（不含 argv[0]）。
///
/// 依据本机 CLI 帮助与技术报告：
/// - Claude Code：新建 `--session-id <UUID>`（预先绑定会话 ID）；
/// - Codex、Grok：新建不带参数；cwd 由进程工作目录决定，不追加 `--cd`。
enum ArgumentPolicy {
    static func newSessionArguments(cli: CLIKind, nativeSessionID: NativeSessionID?) -> [String] {
        switch cli {
        case .claudeCode:
            guard let id = nativeSessionID else { return [] }
            return ["--session-id", id.value]
        case .codex:
            // 让 Codex 在终端标题中写出当前工作目录与对话 ID（见 CodexTitle），用于记录工作目录。
            return CodexTitle.launchArguments
        case .grok:
            return []
        }
    }

    /// 新建时是否由 TermHarbor 预先分配 CLI 会话 ID。
    static func preassignsNativeSessionID(_ cli: CLIKind) -> Bool {
        cli == .claudeCode
    }
}
