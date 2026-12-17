import Darwin
import Foundation

struct SystemTelemetryReading: Sendable {
    let usedMemoryBytes: Int64?
    let cpuUsage: Double?
}

actor SystemTelemetrySampler {
    private let physicalMemoryBytes = Int64(clamping: ProcessInfo.processInfo.physicalMemory)
    private var previousCPUTicks: CPUTicks?

    func sample() -> SystemTelemetryReading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        let ticks = CPUTicks.read(from: host)
        let usage = previousCPUTicks.flatMap { previous in
            ticks?.usage(since: previous)
        }
        previousCPUTicks = ticks

        let usedMemoryBytes = freeMemoryBytes(from: host).map { freeBytes in
            max(0, physicalMemoryBytes - freeBytes)
        }
        return SystemTelemetryReading(usedMemoryBytes: usedMemoryBytes, cpuUsage: usage)
    }

    private func freeMemoryBytes(from host: host_t) -> Int64? {
        var statistics = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }

        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else {
            return nil
        }
        return Int64(statistics.free_count) * Int64(pageSize)
    }
}

private struct CPUTicks {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
    let nice: UInt32

    static func read(from host: host_t) -> CPUTicks? {
        var statistics = host_cpu_load_info_data_t()
        let capacity = MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity else { return nil }

        // Darwin orders the tick counters as user, system, idle, and nice.
        let (user, system, idle, nice) = statistics.cpu_ticks
        return CPUTicks(user: user, system: system, idle: idle, nice: nice)
    }

    func usage(since previous: CPUTicks) -> Double? {
        let busy = UInt64(user &- previous.user) +
            UInt64(system &- previous.system) +
            UInt64(nice &- previous.nice)
        let total = busy + UInt64(idle &- previous.idle)
        guard total > 0 else { return nil }
        return Double(busy) / Double(total)
    }
}
