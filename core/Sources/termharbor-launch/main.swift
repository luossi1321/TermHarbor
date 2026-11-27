import Darwin
import Foundation
import TermHarborCore

// 用法：termharbor-launch --root <数据目录> <票据 ID>
//
// 由 Terminal 新窗口中的 shell 执行。流程：领取一次性票据 → chdir 到请求中的工作目录 →
// posix_spawn 用户指定的启动器（参数数组原样传递，不经 shell）→ 回报子进程身份 →
// 等待子进程结束 → 回报退出码。helper 以相同退出码退出。
//
// 启动器失败（如 claude-guard 出口检查未通过）时只回报，不重试、不改用其他入口。
// 等待期间 helper 忽略 Ctrl-C / Ctrl-\（由前台的 CLI 自行处理），并把挂断与终止信号转发给子进程。

nonisolated(unsafe) var childPID: pid_t = 0

func failAndExit(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("TermHarbor：\(message)\n".utf8))
    exit(code)
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 3, args[0] == "--root", args[1].hasPrefix("/") else {
    failAndExit("usage: termharbor-launch --root <data directory> <ticket ID>", code: 64)
}
let paths = TerminalPaths(root: URL(fileURLWithPath: args[1], isDirectory: true))
let ticketID = args[2]
let tty: String? = ttyname(STDIN_FILENO).map { String(cString: $0) }

let request: LaunchRequest
do {
    request = try LaunchHelper.claim(ticketID: ticketID, paths: paths, tty: tty)
} catch {
    failAndExit((error as? LocalizedError)?.errorDescription ?? "\(error)", code: 65)
}

nonisolated(unsafe) var resolvedExecutable: String? = nil
func report(_ phase: LaunchReport.Phase, process: ProcessIdentity?, error: String? = nil,
            exitCode: Int32? = nil, exitSignal: Int32? = nil) {
    var value = LaunchReport(ticketID: ticketID, managerSessionID: request.managerSessionID, phase: phase,
                             process: process, tty: tty, error: error, helperPID: getpid(),
                             exitCode: exitCode, exitSignal: exitSignal)
    value.resolvedExecutable = resolvedExecutable
    try? value.write(paths: paths)
}

guard chdir(request.workingDirectory) == 0 else {
    let reason = "Cannot enter working directory \(request.workingDirectory): \(String(cString: strerror(errno)))"
    report(.failed, process: nil, error: reason, exitCode: 66)
    failAndExit(reason, code: 66)
}

// 子进程恢复默认信号处理，不继承 helper 的忽略设置。
var attributes: posix_spawnattr_t? = nil
posix_spawnattr_init(&attributes)
var defaults = sigset_t()
sigemptyset(&defaults)
for sig in [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGTSTP, SIGPIPE] { sigaddset(&defaults, sig) }
posix_spawnattr_setsigdefault(&attributes, &defaults)
var emptyMask = sigset_t()
sigemptyset(&emptyMask)
posix_spawnattr_setsigmask(&attributes, &emptyMask)
posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

// 启动器留空：在本 shell（Terminal 默认登录环境）的 PATH 中查找默认命令，找不到即失败，不改用其他命令。
var executable = request.executablePath
if let name = request.commandName {
    guard let found = LaunchHelper.resolveInTerminalPath(name, path: ProcessInfo.processInfo.environment["PATH"]) else {
        let reason = "Command \(name) not found in the terminal environment's PATH"
        report(.failed, process: nil, error: reason, exitCode: 127)
        failAndExit(reason, code: 127)
    }
    executable = found
}
resolvedExecutable = executable

let argv = request.argv.map { strdup($0) } + [nil]
var pid: pid_t = 0
let spawnResult = posix_spawn(&pid, executable, nil, &attributes, argv, environ)
posix_spawnattr_destroy(&attributes)
guard spawnResult == 0 else {
    let reason = "Cannot execute \(executable): \(String(cString: strerror(spawnResult)))"
    report(.failed, process: nil, error: reason, exitCode: 126)
    failAndExit(reason, code: 126)
}
childPID = pid
signal(SIGINT, SIG_IGN)
signal(SIGQUIT, SIG_IGN)
for sig in [SIGHUP, SIGTERM] {
    signal(sig) { received in if childPID > 0 { kill(childPID, received) } }
}

let started = SystemProcessInspector().snapshot(pid: pid)?.identity
report(.executing, process: started)

var status: Int32 = 0
while waitpid(pid, &status, 0) < 0 {
    if errno != EINTR { failAndExit("Failed to wait for the launcher: \(String(cString: strerror(errno)))", code: 70) }
}
// 等价于 WIFEXITED / WEXITSTATUS / WTERMSIG（Swift 无法直接使用这些宏）。
let termination = status & 0x7f
if termination == 0 {
    let code = (status >> 8) & 0xff
    report(.exited, process: started, exitCode: code)
    exit(code)
} else {
    report(.exited, process: started, exitSignal: termination)
    exit(128 + termination)
}
