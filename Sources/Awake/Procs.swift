import Darwin

struct ProcInfo: Sendable {
    let pid: pid_t
    let ppid: pid_t
    let pgid: pid_t
    let start: UInt64
    let name: String
    let comm: String
    let path: String
    let hasTerminal: Bool
    let isStopped: Bool
    let isTraced: Bool
    let cpuNanos: UInt64
}

enum Procs {
    static func all() -> [ProcInfo] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let uid = getuid()
        var result: [ProcInfo] = []
        result.reserveCapacity(Int(count))
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(count)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { continue }
            let path = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 ? String(decoding: pathBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
            var task = proc_taskinfo()
            let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
            var cpu: UInt64 = 0
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize {
                cpu = (task.pti_total_user + task.pti_total_system) * UInt64(timebase.numer) / UInt64(timebase.denom)
            }
            let comm = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            result.append(ProcInfo(
                pid: pid,
                ppid: pid_t(info.pbi_ppid),
                pgid: pid_t(info.pbi_pgid),
                start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                name: path.isEmpty ? comm : String(path.split(separator: "/").last ?? ""),
                comm: comm,
                path: path,
                hasTerminal: info.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0,
                isStopped: info.pbi_status == UInt32(SSTOP),
                isTraced: info.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0,
                cpuNanos: cpu
            ))
        }
        return result
    }
}
