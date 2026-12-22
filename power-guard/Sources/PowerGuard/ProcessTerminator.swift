import Cocoa
import Darwin
import Foundation

struct TerminationReport {
    let success: Bool
    let terminatedCount: Int
    let survivingPIDs: [pid_t]
    let message: String
}

/// 安全彻底地停止目标应用及其关联后台进程树：
/// 1. 过滤系统保护与非本用户 PID
/// 2. 展开当前最新进程树（含新派生子进程）
/// 3. 先优雅退出（NSRunningApplication.terminate + SIGTERM），等待 1.8 秒后对顽固残留执行 SIGKILL
enum ProcessTerminator {
    static func terminate(group: AppGroupMetrics, completion: @escaping (TerminationReport) -> Void) {
        if group.isSystemProtected {
            completion(TerminationReport(
                success: false,
                terminatedCount: 0,
                survivingPIDs: group.pids,
                message: "「\(group.displayName)」属于系统受保护进程，已拦截终止操作。"
            ))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let myUID = getuid()
            let myPID = getpid()

            // 1. 扩展最新进程树，避免遗漏采样后刚拉起的子进程
            var targetPIDs = Set(group.pids)
            targetPIDs.insert(group.rootPID)
            let expanded = expandDescendants(of: targetPIDs, uid: myUID, exclude: myPID)
            targetPIDs.formUnion(expanded)

            // 过滤仅保留存活的、属于当前用户的进程
            let validPIDs = targetPIDs.filter { pid in
                pid > 1 && pid != myPID && isOwnedAliveProcess(pid: pid, uid: myUID)
            }

            guard !validPIDs.isEmpty else {
                DispatchQueue.main.async {
                    completion(TerminationReport(
                        success: true,
                        terminatedCount: 0,
                        survivingPIDs: [],
                        message: "「\(group.displayName)」的后台进程已自行退出。"
                    ))
                }
                return
            }

            // 2. 对 GUI 应用优先发送优雅退出请求
            if let bid = group.bundleID {
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                for app in apps where app.processIdentifier != myPID {
                    app.terminate()
                }
            }

            // 3. 对整个进程树发送 SIGTERM
            for pid in validPIDs {
                _ = Darwin.kill(pid, SIGTERM)
            }

            // 4. 等待最多 1.8 秒，让进程体面保存状态退出
            let deadline = Date().addingTimeInterval(1.8)
            var remaining = validPIDs.filter { isOwnedAliveProcess(pid: $0, uid: myUID) }
            while !remaining.isEmpty && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.15)
                remaining = remaining.filter { isOwnedAliveProcess(pid: $0, uid: myUID) }
            }

            // 5. 若仍有顽固残留，升级 SIGKILL
            if !remaining.isEmpty {
                if let bid = group.bundleID {
                    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                    for app in apps where app.processIdentifier != myPID {
                        app.forceTerminate()
                    }
                }
                for pid in remaining {
                    _ = Darwin.kill(pid, SIGKILL)
                }
                Thread.sleep(forTimeInterval: 0.35)
                remaining = remaining.filter { isOwnedAliveProcess(pid: $0, uid: myUID) }
            }

            let killedCount = validPIDs.count - remaining.count
            let report: TerminationReport
            if remaining.isEmpty {
                report = TerminationReport(
                    success: true,
                    terminatedCount: killedCount,
                    survivingPIDs: [],
                    message: "已成功停止「\(group.displayName)」（共清理 \(killedCount) 个进程）。"
                )
            } else {
                report = TerminationReport(
                    success: false,
                    terminatedCount: killedCount,
                    survivingPIDs: Array(remaining).sorted(),
                    message: "已清理 \(killedCount) 个进程，但仍有 \(remaining.count) 个进程未退出（可能受系统守护或更高权限保护）。"
                )
            }

            DispatchQueue.main.async {
                completion(report)
            }
        }
    }

    private static func isOwnedAliveProcess(pid: pid_t, uid: uid_t) -> Bool {
        var bsd = proc_bsdinfo()
        let sz = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard sz == MemoryLayout<proc_bsdinfo>.size else { return false }
        return bsd.pbi_uid == uid
    }

    private static func expandDescendants(of roots: Set<pid_t>, uid: uid_t, exclude: pid_t) -> Set<pid_t> {
        var pidBuf = [pid_t](repeating: 0, count: 4096)
        let bytes = proc_listallpids(&pidBuf, Int32(pidBuf.count * MemoryLayout<pid_t>.size))
        let count = max(0, Int(bytes) / MemoryLayout<pid_t>.size)

        var childrenByParent: [pid_t: [pid_t]] = [:]
        for i in 0..<count {
            let p = pidBuf[i]
            if p <= 1 || p == exclude { continue }
            var bsd = proc_bsdinfo()
            let sz = proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
            if sz == MemoryLayout<proc_bsdinfo>.size && bsd.pbi_uid == uid {
                childrenByParent[pid_t(bsd.pbi_ppid), default: []].append(p)
            }
        }

        var result = Set<pid_t>()
        var queue = Array(roots)
        var visited = roots
        while !queue.isEmpty {
            let cur = queue.removeFirst()
            for child in childrenByParent[cur] ?? [] {
                if !visited.contains(child) {
                    visited.insert(child)
                    result.insert(child)
                    queue.append(child)
                }
            }
        }
        return result
    }
}
