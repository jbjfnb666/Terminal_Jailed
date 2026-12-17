import Foundation

struct ProcessRow {
    var pid: Int32
    var ppid: Int32
    var name: String
    var path: String
    var threads: Int
    var memory: UInt64
}

/// 读取整机与进程指标。
///
/// 优先使用 libproc 的快速进程列表；沙盒只返回很少条目时，
/// 回退到 MetricMeasurement 的性能 trace（ATRC stackshot）。
@MainActor
enum SystemProcessTools {
    private static let telemetry = SystemTelemetrySampler()
    private static var cachedRows: [ProcessRow] = []
    private static var cachedAt = Date.distantPast
    private static var refreshTask: Task<Void, Never>?
    private static let freshSeconds: TimeInterval = 30

    // MARK: - Process list

    static func processes(query: String?, limit: Int) async throws -> String {
        let rows = try await loadRows()
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let filtered = rows.filter { row in
            guard !needle.isEmpty else { return true }
            return row.name.lowercased().contains(needle)
                || String(row.pid).contains(needle)
                || row.path.lowercased().contains(needle)
        }
        guard !filtered.isEmpty else {
            return "没有匹配的进程（共 \(rows.count) 个）"
        }
        let sorted = filtered.sorted {
            if $0.memory == $1.memory { return $0.pid < $1.pid }
            return $0.memory > $1.memory
        }
        let count = max(1, min(limit, 300))
        let lines = sorted.prefix(count).map { row in
            "\(row.pid)\t\(row.ppid)\t\(row.threads)\t\(formatBytes(row.memory))\t\(row.name)\t\(row.path)"
        }
        let header = "PID\tPPID\tTHREADS\tFOOTPRINT\tNAME\tPATH"
        let note = filtered.count > count
            ? "\n仅显示前 \(count) 个，共匹配 \(filtered.count) 个。"
            : ""
        return ([header] + lines).joined(separator: "\n") + note
    }

    /// 终端 `ps` 输出全部进程（不省略、不截断）。`-A`、`aux` 等参数会被忽略；额外参数作为过滤词。
    static func psOutput(filter: String?) async -> String {
        let rows: [ProcessRow]
        do {
            rows = try await loadRows()
        } catch {
            return "ps: \(error.localizedDescription)"
        }
        let needle = filter?.lowercased() ?? ""
        let filtered = rows.filter {
            needle.isEmpty
                || $0.name.lowercased().contains(needle)
                || $0.path.lowercased().contains(needle)
                || String($0.pid) == needle
        }
        let sorted = filtered.sorted { $0.pid < $1.pid }
        var lines = ["  PID  PPID THR    RSS COMMAND"]
        for row in sorted {
            let pid = String(row.pid).leftPadded(to: 5)
            let ppid = String(row.ppid).leftPadded(to: 5)
            let threads = String(row.threads).leftPadded(to: 4)
            let memory = formatBytes(row.memory).leftPadded(to: 7)
            lines.append("\(pid) \(ppid) \(threads) \(memory) \(row.name)\t\(row.path)")
        }
        lines.append("共 \(filtered.count) 个进程" + (filtered.count == rows.count ? "" : "（总计 \(rows.count) 个）"))
        return lines.joined(separator: "\n")
    }

    static func topOutput() async -> String {
        let metrics = await aggregateMetrics()
        guard let rows = try? await loadRows() else { return metrics }
        let sorted = rows.sorted {
            if $0.memory == $1.memory { return $0.pid < $1.pid }
            return $0.memory > $1.memory
        }
        var lines = [metrics, "", "PID\tTHREADS\tFOOTPRINT\tNAME\tPATH"]
        for row in sorted {
            lines.append("\(row.pid)\t\(row.threads)\t\(formatBytes(row.memory))\t\(row.name)\t\(row.path)")
        }
        lines.append("共 \(sorted.count) 个进程")
        return lines.joined(separator: "\n")
    }

    static func loadRows(forceTrace: Bool = false) async throws -> [ProcessRow] {
        if !forceTrace, !cachedRows.isEmpty {
            let age = Date().timeIntervalSince(cachedAt)
            if age >= freshSeconds {
                startRefresh()
            }
            // 进程列表变化慢；先用上次快照，后台刷新，避免工具调用等待 trace。
            return cachedRows
        }

        let (rows, source) = try await fetchRows(forceTrace: forceTrace)
        cachedRows = rows
        cachedAt = Date()
        EngineLog.shared.add("PROC \(source) \(rows.count)")
        return rows
    }

    private static func fetchRows(forceTrace: Bool) async throws -> ([ProcessRow], String) {
        if !forceTrace, let fast = fastRows(), fast.count > 5 {
            return (fast, "fast")
        }
        let url = try await captureTrace()
        let parsed = try await Task.detached(priority: .userInitiated) {
            try ATRCProcessParser.parse(url: url)
        }.value
        let rows = parsed.map { process in
            ProcessRow(pid: process.pid,
                       ppid: process.parentPID ?? 0,
                       name: process.name,
                       path: process.executablePath ?? "",
                       threads: process.threadSummary.count,
                       memory: process.snapshot.physicalFootprintBytes)
        }
        return (rows, "trace")
    }

    private static func startRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor in
            defer { refreshTask = nil }
            do {
                let (rows, source) = try await fetchRows(forceTrace: false)
                cachedRows = rows
                cachedAt = Date()
                EngineLog.shared.add("PROC refresh \(source) \(rows.count)")
            } catch {
                EngineLog.shared.add("PROC refresh failed: \(error.localizedDescription)")
            }
        }
    }

    private static func fastRows() -> [ProcessRow]? {
        guard let raw = FastProcessList() as? [[String: Any]], !raw.isEmpty else {
            return nil
        }
        return raw.compactMap { item in
            guard let pid = (item["pid"] as? NSNumber)?.int32Value else { return nil }
            let ppid = (item["ppid"] as? NSNumber)?.int32Value ?? 0
            let threads = (item["threads"] as? NSNumber)?.intValue ?? 0
            let memory = (item["resident"] as? NSNumber)?.uint64Value ?? 0
            let name = item["name"] as? String ?? "pid-\(pid)"
            let path = item["path"] as? String ?? ""
            return ProcessRow(pid: pid,
                              ppid: ppid,
                              name: name.isEmpty ? "pid-\(pid)" : name,
                              path: path,
                              threads: threads,
                              memory: memory)
        }
    }

    // MARK: - Metrics

    static func metrics(pid: Int32) async throws -> String {
        let sections: [[String: Any]] = try await withCheckedThrowingContinuation { continuation in
            ProcessMetricSampler.fetch(forProcessIdentifier: pid) { sections, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: sections ?? [])
                }
            }
        }
        guard !sections.isEmpty else { return "PID \(pid) 没有返回指标" }
        var lines: [String] = ["PID \(pid) 指标："]
        for section in sections {
            let identifier = section["identifier"] as? String ?? "unknown"
            let samples = section["samples"] as? [[String: Any]] ?? []
            guard !samples.isEmpty else { continue }
            lines.append("[\(identifier)]")
            for sample in samples {
                let tag = sample["tag"] as? String ?? "?"
                let value = (sample["value"] as? NSNumber)?.stringValue ?? "\(sample["value"] ?? "")"
                let unit = sample["unit"] as? String ?? ""
                lines.append("  \(tag) = \(value)\(unit.isEmpty ? "" : " \(unit)")")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 整机指标 + 全部进程信息。
    static func systemMetrics() async -> String {
        let metrics = await aggregateMetrics()
        do {
            let rows = try await loadRows()
            let sorted = rows.sorted {
                if $0.memory == $1.memory { return $0.pid < $1.pid }
                return $0.memory > $1.memory
            }
            var lines = [metrics, "",
                         "PID\tPPID\tTHREADS\tFOOTPRINT\tNAME\tPATH"]
            for row in sorted {
                lines.append("\(row.pid)\t\(row.ppid)\t\(row.threads)\t\(formatBytes(row.memory))\t\(row.name)\t\(row.path)")
            }
            lines.append("共 \(rows.count) 个进程")
            return lines.joined(separator: "\n")
        } catch {
            return metrics + "\n进程列表获取失败：\(error.localizedDescription)"
        }
    }

    static func aggregateMetrics() async -> String {
        _ = await telemetry.sample()
        try? await Task.sleep(nanoseconds: 550_000_000)
        let reading = await telemetry.sample()
        let physical = Int64(clamping: ProcessInfo.processInfo.physicalMemory)
        var lines: [String] = []
        if let cpu = reading.cpuUsage {
            lines.append("CPU \(String(format: "%.1f%%", cpu * 100))")
        } else {
            lines.append("CPU 暂不可用")
        }
        if let used = reading.usedMemoryBytes {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .memory
            lines.append("内存已用 \(formatter.string(fromByteCount: used)) / \(formatter.string(fromByteCount: physical))")
        } else {
            lines.append("内存暂不可用")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    private static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    private static func captureTrace() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            TraceCapture.capture { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? NSError(
                        domain: "Terminal_Jailed.ProcessTrace",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "进程 trace 捕获失败"]
                    ))
                }
            }
        }
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
