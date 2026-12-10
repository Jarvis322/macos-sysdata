import Darwin
import Foundation

/// The processes running now, read through libproc and sysctl rather than
/// by spawning `pgrep` or `ps`.
enum RunningProcesses {
    /// How many processes match. `arguments` reads the command line only when
    /// asked, since most checks decide on the name alone.
    static func count(where matches: (_ name: String, _ arguments: () -> String) -> Bool) -> Int {
        var count = proc_listallpids(nil, 0)
        guard count > 0 else { return 0 }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        count = pids.withUnsafeMutableBytes { raw in
            proc_listallpids(raw.baseAddress, Int32(raw.count))
        }
        guard count > 0 else { return 0 }
        var nameBuffer = [CChar](repeating: 0, count: 256)
        var matched = 0
        for pid in pids.prefix(min(Int(count), pids.count)) where pid > 0 {
            guard proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 else { continue }
            let name = nameBuffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if matches(name, { arguments(of: pid) }) { matched += 1 }
        }
        return matched
    }

    /// The process's command line, its arguments joined by spaces, or empty
    /// when it cannot be read (another user's process).
    static func arguments(of pid: pid_t) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return "" }
        // argc, then the executable path and the arguments, NUL-separated.
        return buffer.dropFirst(MemoryLayout<Int32>.size).prefix(size - MemoryLayout<Int32>.size)
            .split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: " ")
    }
}
