import Darwin
import Foundation

enum ProcessStats {
    /// The process Ghostty started for a surface (usually `login` and the shell below it),
    /// found by walking up from the foreground process until the parent is Ghostty.
    static func rootPID(fromForeground pid: pid_t) -> pid_t? {
        let ghostty = getpid()
        var current = pid
        for _ in 0..<32 {
            guard let parent = parentPID(current) else { return nil }
            if parent == ghostty { return current }
            if parent <= 1 { return nil }
            current = parent
        }

        return nil
    }

    static func childPIDs(of pid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 256)
        let result = buffer.withUnsafeMutableBytes { bytes in
            proc_listchildpids(pid, bytes.baseAddress, Int32(bytes.count))
        }
        guard result > 0 else { return [] }

        // Depending on the macOS version the result is a count or a byte size, so read
        // at most the whole buffer and drop the unused zero entries.
        return buffer.prefix(min(Int(result), buffer.count)).filter { $0 > 0 }
    }

    static func descendants(of roots: [pid_t], limit: Int = 2000) -> [pid_t] {
        var seen: Set<pid_t> = []
        var queue = roots
        var result: [pid_t] = []
        while !queue.isEmpty && result.count < limit {
            let pid = queue.removeFirst()
            guard seen.insert(pid).inserted else { continue }
            result.append(pid)
            queue.append(contentsOf: childPIDs(of: pid))
        }

        return result
    }

    /// The current working directory of a process (only readable for our own processes).
    static func cwd(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
        guard let path, !path.isEmpty else { return nil }
        return path
    }

    static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func commandName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }

        var buffer = [UInt8](repeating: 0, count: min(size, 65536))
        var actualSize = buffer.count
        guard sysctl(&mib, u_int(mib.count), &buffer, &actualSize, nil, 0) == 0,
              actualSize > MemoryLayout<Int32>.size else { return [] }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return [] }

        var index = MemoryLayout<Int32>.size
        while index < actualSize && buffer[index] != 0 { index += 1 }
        while index < actualSize && buffer[index] == 0 { index += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(min(argc, 64)))
        while index < actualSize && args.count < Int(argc) {
            let start = index
            while index < actualSize && buffer[index] != 0 { index += 1 }
            if let value = String(bytes: buffer[start..<index], encoding: .utf8) {
                args.append(value)
            }
            index += 1
        }
        return args
    }

    /// Uses sysctl rather than `proc_pidinfo` because the latter is denied for processes
    /// owned by another user, such as the setuid `login` that Ghostty starts shells with.
    private static func parentPID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

}
