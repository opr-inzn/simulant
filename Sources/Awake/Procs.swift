import Darwin

struct ProcInfo: Sendable {
    let pid: pid_t
    let ppid: pid_t
    let start: UInt64
    let name: String
    let path: String
    let hasTerminal: Bool
    let cpuNanos: UInt64
}

enum Procs {
    static func all() -> [ProcInfo] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        var result: [ProcInfo] = []
        result.reserveCapacity(Int(count))
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(count)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            let path = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 ? String(decoding: pathBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
            var task = proc_taskinfo()
            let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
            var cpu: UInt64 = 0
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize {
                cpu = (task.pti_total_user + task.pti_total_system) * UInt64(timebase.numer) / UInt64(timebase.denom)
            }
            let name = path.isEmpty ? withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : String(path.split(separator: "/").last ?? "")
            result.append(ProcInfo(pid: pid, ppid: pid_t(info.pbi_ppid), start: info.pbi_start_tvsec, name: name, path: path, hasTerminal: info.pbi_flags & 0x2 != 0, cpuNanos: cpu))
        }
        return result
    }
}
