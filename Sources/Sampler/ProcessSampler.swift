import Darwin
import Foundation

/// libproc 封装：一次遍历拿全量进程快照，CPU% 用 rusage 差分。
final class ProcessSampler {
    private var previous: [pid_t: UInt64] = [:]
    /// 磁盘速率差分按 PID 记录：详情面板和“检查”窗口可能同时采样不同进程
    private var detailPrevious: [pid_t: (read: UInt64, write: UInt64, time: UInt64)] = [:]
    private var pathCache: [pid_t: (startTime: UInt64, path: String)] = [:]
    private var userNames: [uid_t: String] = [:]
    private var architectureCache: [String: String] = [:]
    private var lastSampleTime: UInt64 = 0

    func sample() -> [ProcessInfo] {
        var count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }

        let capacity = Int(count)
        let buffer = UnsafeMutablePointer<pid_t>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        count = proc_listallpids(buffer, Int32(capacity * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }

        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastSampleTime == 0 ? 0 : now - lastSampleTime
        lastSampleTime = now

        var result: [ProcessInfo] = []
        result.reserveCapacity(Int(count))
        var alivePids = Set<pid_t>(minimumCapacity: Int(count))

        for index in 0..<Int(count) {
            let pid = buffer[index]
            guard pid > 0 else { continue }

            // 一次 PROC_PIDTASKALLINFO 同时拿 BSD + TASK 信息（比两次 proc_pidinfo 便宜）
            var taskAll = proc_taskallinfo()
            guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &taskAll, Int32(MemoryLayout<proc_taskallinfo>.size)) > 0 else { continue }
            let bsd = taskAll.pbsd
            let task = taskAll.ptinfo

            alivePids.insert(pid)

            let cpuTime = task.pti_total_user + task.pti_total_system

            var cpuPercent: Double = 0
            if let previous = previous[pid], elapsed > 0, cpuTime >= previous {
                cpuPercent = Double(cpuTime - previous) / Double(elapsed) * 100.0
            }
            previous[pid] = cpuTime

            let startKey = UInt64(bsd.pbi_start_tvsec)
            let path: String
            if let cached = pathCache[pid], cached.startTime == startKey {
                path = cached.path
            } else {
                var pathBuffer = [CChar](repeating: 0, count: 1024)
                var resolved = ""
                if proc_pidpath(pid, &pathBuffer, 1024) > 0 {
                    resolved = String(cString: pathBuffer)
                }
                pathCache[pid] = (startKey, resolved)
                path = resolved
            }

            let uid = bsd.pbi_uid
            let userName: String
            if let cached = userNames[uid] {
                userName = cached
            } else {
                var name = "未知"
                if let passwd = getpwuid(uid) {
                    name = String(cString: passwd.pointee.pw_name)
                }
                userNames[uid] = name
                userName = name
            }

            let appBundle = Self.appBundlePath(from: path)
            let fallbackName = withUnsafeBytes(of: bsd.pbi_comm) { raw in
                String(bytes: raw.prefix(while: { $0 != 0 }), encoding: .utf8) ?? "未知"
            }
            let name = Self.displayName(path: path, fallback: fallbackName, appBundlePath: appBundle)

            // 列表用 resident 近似内存占用；Footprint / 磁盘 IO 在详情按需用 rusage 取
            let resident = task.pti_resident_size
            let footprint = resident
            let threads = task.pti_threadnum
            let faults = UInt64(task.pti_faults)
            let priority = task.pti_priority
            let policy = task.pti_policy

            let startTime = Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec) + TimeInterval(bsd.pbi_start_tvusec) / 1_000_000.0)

            result.append(ProcessInfo(
                pid: pid,
                ppid: pid_t(bsd.pbi_ppid),
                uid: uid,
                userName: userName,
                name: name,
                executablePath: path,
                appBundlePath: appBundle,
                status: Int32(bsd.pbi_status),
                cpuPercent: cpuPercent,
                cpuTimeNanos: cpuTime,
                footprint: footprint,
                resident: resident,
                threads: threads,
                faults: faults,
                priority: priority,
                policy: policy,
                startTime: startTime,
                diskBytesRead: 0,
                diskBytesWritten: 0,
                diskReadPerSecond: 0,
                diskWritePerSecond: 0
            ))
        }

        previous = previous.filter { alivePids.contains($0.key) }
        pathCache = pathCache.filter { alivePids.contains($0.key) }

        return result
    }

    /// 详情按需采样：只对当前选中的 PID 调 rusage（Footprint / 峰值 / 磁盘 IO 差分）。
    /// 只在 UI 线程调用；path 由快照传入，避免与采样队列共享 pathCache。
    func detail(pid: pid_t, path: String) -> ProcessDetail? {
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) { pointer in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UnsafeMutableRawPointer?.self))
        } == 0
        guard ok else { return nil }

        let now = DispatchTime.now().uptimeNanoseconds
        let read = usage.ri_diskio_bytesread
        let write = usage.ri_diskio_byteswritten
        var readRate: Double = 0
        var writeRate: Double = 0
        if let previous = detailPrevious[pid], now > previous.time {
            let elapsed = Double(now - previous.time) / 1_000_000_000.0
            if read >= previous.read { readRate = Double(read - previous.read) / elapsed }
            if write >= previous.write { writeRate = Double(write - previous.write) / elapsed }
        }
        detailPrevious[pid] = (read, write, now)
        if detailPrevious.count > 64, let current = detailPrevious[pid] {
            detailPrevious = [pid: current]
        }

        return ProcessDetail(
            footprint: usage.ri_phys_footprint,
            resident: usage.ri_resident_size,
            peakFootprint: usage.ri_lifetime_max_phys_footprint,
            architecture: architecture(pid: pid, path: path),
            diskBytesRead: read,
            diskBytesWritten: write,
            diskReadPerSecond: readRate,
            diskWritePerSecond: writeRate
        )
    }

    // MARK: - 体系结构

    /// 按 Mach-O 头识别架构（按路径缓存），Rosetta 运行时附加标注。
    private func architecture(pid: pid_t, path: String) -> String {
        guard !path.isEmpty else { return "不可用" }
        let base: String
        if let cached = architectureCache[path] {
            base = cached
        } else {
            base = Self.machoArchitecture(path: path)
            if architectureCache.count > 128 { architectureCache.removeAll() }
            architectureCache[path] = base
        }
        if base == "x64", Self.isTranslated(pid: pid) { return "x64（Rosetta）" }
        return base
    }

    private static func machoArchitecture(path: String) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "不可用" }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return "不可用" }
        if header[0] == 0x23, header[1] == 0x21 { return "脚本" } // "#!"

        // 文件按小端存储时，0xfeedfacf / 0xfeedface 为单架构 Mach-O
        let magic = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        if magic == 0xfeedfacf || magic == 0xfeedface {
            let cpu = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            return cpuName(cpu)
        }
        // 通用二进制：文件中的 FAT magic 为大端 0xcafebabe，架构表紧随其后
        if UInt32(bigEndian: magic) == 0xcafebabe {
            let count = Int(UInt32(bigEndian: header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
            }))
            guard count > 0, count < 64,
                  let table = try? handle.read(upToCount: count * 20),
                  table.count == count * 20 else { return "通用" }
            let names = Set((0..<count).map { index in
                let cpu = table.withUnsafeBytes {
                    UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: index * 20, as: UInt32.self))
                }
                return cpuName(cpu)
            })
            return names.count == 1 ? names.first! : "通用"
        }
        return "未知"
    }

    private static func cpuName(_ cpu: UInt32) -> String {
        switch cpu {
        case 0x0100_0007: return "x64"
        case 0x0100_000C: return "arm64"
        case 7: return "x86"
        case 12: return "arm"
        case 0x0100_0012: return "ppc64"
        default: return "未知"
        }
    }

    private static func isTranslated(pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var processInfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &processInfo, &size, nil, 0) == 0 else { return false }
        return processInfo.kp_proc.p_flag & P_TRANSLATED != 0
    }

    static func appBundlePath(from path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.upperBound].dropLast())
    }

    static func displayName(path: String, fallback: String, appBundlePath: String?) -> String {
        if let bundle = appBundlePath {
            let last = (bundle as NSString).lastPathComponent
            return last.hasSuffix(".app") ? String(last.dropLast(4)) : last
        }
        let base = (path as NSString).lastPathComponent
        return base.isEmpty ? fallback : base
    }
}