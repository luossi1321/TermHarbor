import Darwin
import Foundation

/// 用公开的 Darwin 接口读取进程信息：
/// - `sysctl(KERN_PROC_PID)`：PID、启动时间、父进程、控制终端、状态、所属用户；
/// - `sysctl(KERN_PROCARGS2)`：argv；
/// - `proc_pidpath`：当前进程映像；
/// - `proc_pidinfo(PROC_PIDVNODEPATHINFO / PROC_PIDLISTFDS / PROC_PIDFDVNODEPATHINFO)`：cwd 与打开的文件；
/// - `proc_listallpids` / `proc_listchildpids`：进程列表与子进程。
/// 只读取当前用户自己的进程，不注入、不发送信号。
public final class SystemProcessInspector: ProcessInspecting, @unchecked Sendable {
    public static let terminalExecutable = "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"

    public init() {}

    public func snapshot(pid: Int32) -> ProcessSnapshot? {
        guard let info = Self.kinfo(pid), info.kp_eproc.e_ucred.cr_uid == getuid() else { return nil }
        if info.kp_proc.p_stat == SZOMB { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let identity = ProcessIdentity(pid: pid, startMicroseconds: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
        return ProcessSnapshot(identity: identity, tty: Self.ttyPath(info.kp_eproc.e_tdev), cwd: Self.cwd(of: pid),
                               executablePath: Self.executablePath(pid), parentPID: info.kp_eproc.e_ppid)
    }

    public func terminalInstance() -> ProcessIdentity? {
        for pid in userProcesses() where Self.executablePath(pid) == Self.terminalExecutable {
            if let snapshot = snapshot(pid: pid) { return snapshot.identity }
        }
        return nil
    }

    public func userProcesses() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        let uid = getuid()
        return pids.prefix(Int(filled)).filter { $0 > 0 && Self.kinfo($0)?.kp_eproc.e_ucred.cr_uid == uid }
    }

    public func children(pid: Int32) -> [Int32] {
        var pids = [Int32](repeating: 0, count: 256)
        // proc_listpids 返回写入的字节数。
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(bitPattern: pid), $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<Int32>.stride).filter { $0 > 0 }
    }

    public func arguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // 布局：argc(int32) | 可执行路径 \0 | 填充 \0… | argv[0] \0 … argv[argc-1] \0 | 环境变量…
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while result.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            result.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return result.count == Int(argc) ? result : nil
    }

    public func openFiles(pid: Int32) -> [String] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if !path.isEmpty { paths.append(path) }
        }
        return paths
    }

    /// 当前进程自身的身份（helper 回报用）。
    public static func currentIdentity() -> ProcessIdentity? {
        SystemProcessInspector().snapshot(pid: getpid())?.identity
    }

    private static func kinfo(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0,
              info.kp_proc.p_pid == pid else { return nil }
        return info
    }

    private static func executablePath(_ pid: Int32) -> String? {
        var path = [UInt8](repeating: 0, count: 4096)
        guard path.withUnsafeMutableBytes({ proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }) > 0 else { return nil }
        return String(decoding: path.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func ttyPath(_ device: dev_t) -> String? {
        guard device != -1, device != 0, let name = devname(device, S_IFCHR) else { return nil }
        let value = String(cString: name)
        return value.hasPrefix("?") ? nil : "/dev/" + value
    }

    private static func cwd(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}
