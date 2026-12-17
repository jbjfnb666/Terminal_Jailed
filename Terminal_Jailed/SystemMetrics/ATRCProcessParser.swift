import Foundation

struct TraceProcess: Identifiable, Equatable, Sendable {
    let uniquePID: UInt64
    let pid: Int32
    let parentPID: Int32?
    let uid: UInt32?
    let gid: UInt32?
    let name: String
    let executableUUID: UUID?
    let executablePath: String?
    let snapshot: TraceTaskSnapshot
    let ioStatistics: TraceIOStatistics?
    let threadSummary: TraceThreadSummary
    let threads: [TraceThread]

    var id: UInt64 { uniquePID }
}

struct TraceTaskSnapshot: Equatable, Sendable {
    let terminatedThreadUserTime: UInt64
    let terminatedThreadSystemTime: UInt64
    let startTimeSeconds: UInt64
    let physicalFootprintBytes: UInt64
    let maximumResidentBytes: UInt64
    let suspendCount: UInt32
    let faults: UInt32
    let pageIns: UInt32
    let copyOnWriteFaults: UInt32
    let wasThrottled: Bool
    let didThrottle: Bool
    let latencyQoS: UInt32

    var startDate: Date? {
        guard startTimeSeconds > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(startTimeSeconds))
    }
}

struct TraceIOStatistics: Equatable, Sendable {
    let diskReadsCount: UInt64
    let diskReadsBytes: UInt64
    let diskWritesCount: UInt64
    let diskWritesBytes: UInt64
    let priorityCounts: [UInt64]
    let priorityBytes: [UInt64]
    let pagingCount: UInt64
    let pagingBytes: UInt64
    let nonPagingCount: UInt64
    let nonPagingBytes: UInt64
    let dataCount: UInt64
    let dataBytes: UInt64
    let metadataCount: UInt64
    let metadataBytes: UInt64
}

struct TraceThread: Identifiable, Equatable, Sendable {
    let threadID: UInt64
    let name: String?
    let waitEvent: UInt64
    let totalSystemCalls: UInt64
    let userTime: UInt64
    let systemTime: UInt64
    let state: UInt32
    let basePriority: Int16
    let scheduledPriority: Int16
    let effectiveQoS: UInt8
    let requestedQoS: UInt8
    let requestedQoSOverride: UInt8
    let ioTier: UInt8

    var id: UInt64 { threadID }
}

enum TraceThreadState: UInt32, CaseIterable, Identifiable, Equatable, Sendable {
    case waiting = 0x01
    case suspended = 0x02
    case running = 0x04
    case uninterruptible = 0x08
    case terminating = 0x30
    case idle = 0x80

    var id: UInt32 { rawValue }
}

struct TraceThreadStateCount: Identifiable, Equatable, Sendable {
    let state: TraceThreadState
    let count: Int

    var id: TraceThreadState { state }
}

struct TraceQoSCount: Identifiable, Equatable, Sendable {
    let qos: UInt8
    let count: Int

    var id: UInt8 { qos }
}

struct TraceThreadSummary: Equatable, Sendable {
    let count: Int
    let totalUserTime: UInt64
    let totalSystemTime: UInt64
    let totalSystemCalls: UInt64
    let minimumBasePriority: Int16?
    let maximumBasePriority: Int16?
    let minimumScheduledPriority: Int16?
    let maximumScheduledPriority: Int16?
    let stateCounts: [TraceThreadStateCount]
    let qosCounts: [TraceQoSCount]

    init(threads: [TraceThread], snapshot: TraceTaskSnapshot) {
        count = threads.count
        totalUserTime = threads.reduce(snapshot.terminatedThreadUserTime) {
            $0.addingReportingOverflow($1.userTime).overflow ? UInt64.max : $0 + $1.userTime
        }
        totalSystemTime = threads.reduce(snapshot.terminatedThreadSystemTime) {
            $0.addingReportingOverflow($1.systemTime).overflow ? UInt64.max : $0 + $1.systemTime
        }
        totalSystemCalls = threads.reduce(0) {
            $0.addingReportingOverflow($1.totalSystemCalls).overflow ? UInt64.max : $0 + $1.totalSystemCalls
        }
        minimumBasePriority = threads.map(\.basePriority).min()
        maximumBasePriority = threads.map(\.basePriority).max()
        minimumScheduledPriority = threads.map(\.scheduledPriority).min()
        maximumScheduledPriority = threads.map(\.scheduledPriority).max()
        stateCounts = TraceThreadState.allCases.compactMap { state in
            let matchingCount = threads.count { ($0.state & state.rawValue) != 0 }
            return matchingCount > 0 ? TraceThreadStateCount(state: state, count: matchingCount) : nil
        }
        let qosHistogram = Dictionary(grouping: threads, by: \.effectiveQoS)
        qosCounts = qosHistogram
            .map { TraceQoSCount(qos: $0.key, count: $0.value.count) }
            .sorted { $0.qos < $1.qos }
    }
}

enum ATRCProcessParserError: LocalizedError {
    case missingStackshot
    case malformedStackshot
    case noProcesses

    var errorDescription: String? {
        switch self {
        case .missingStackshot:
            "the trace does not contain a kcdata stackshot"
        case .malformedStackshot:
            "kcdata stackshot is malformed or truncated"
        case .noProcesses:
            "stackshot did not contain any task snapshots"
        }
    }
}

enum ATRCProcessParser {
    private static let bufferEnd: UInt32 = 0xf191_58ed
    private static let containerBegin: UInt32 = 0x13
    private static let containerEnd: UInt32 = 0x14
    private static let arrayTypeRange: ClosedRange<UInt32> = 0x20...0x2f
    private static let taskContainer: UInt32 = 0x903
    private static let threadContainer: UInt32 = 0x904
    private static let ioStatistics: UInt32 = 0x901
    private static let taskSnapshot: UInt32 = 0x905
    private static let threadSnapshot: UInt32 = 0x906
    private static let threadName: UInt32 = 0x909
    private static let loadInfo64: UInt32 = 0x31
    private static let binaryPlistMagic = Array("bplist00".utf8)

    static func parse(url: URL) throws -> [TraceProcess] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let executablePaths = executablePathMap(in: data)
        let snapshots = try taskSnapshots(in: data)

        let processes = snapshots
            .map { snapshot in
                TraceProcess(
                    uniquePID: snapshot.uniquePID,
                    pid: snapshot.pid,
                    parentPID: snapshot.parentPID,
                    uid: snapshot.uid,
                    gid: snapshot.gid,
                    name: snapshot.name,
                    executableUUID: snapshot.executableUUID,
                    executablePath: snapshot.executableUUID.flatMap { executablePaths[$0] },
                    snapshot: snapshot.snapshot,
                    ioStatistics: snapshot.ioStatistics,
                    threadSummary: TraceThreadSummary(
                        threads: snapshot.threads,
                        snapshot: snapshot.snapshot
                    ),
                    threads: snapshot.threads
                )
            }
            .sorted { lhs, rhs in
                if lhs.pid == rhs.pid { return lhs.uniquePID < rhs.uniquePID }
                return lhs.pid < rhs.pid
            }

        guard !processes.isEmpty else { throw ATRCProcessParserError.noProcesses }
        return processes
    }

    private struct TaskSnapshot {
        let uniquePID: UInt64
        let pid: Int32
        let parentPID: Int32?
        let uid: UInt32?
        let gid: UInt32?
        let name: String
        let executableUUID: UUID?
        let snapshot: TraceTaskSnapshot
        let ioStatistics: TraceIOStatistics?
        let threads: [TraceThread]
    }

    private struct TaskContext {
        let containerID: UInt64
        var executableUUID: UUID?
        var snapshot: TaskSnapshotPayload?
        var ioStatistics: TraceIOStatistics?
        var threads: [TraceThread]
    }

    private struct TaskSnapshotPayload {
        let uniquePID: UInt64
        let pid: Int32
        let parentPID: Int32?
        let uid: UInt32?
        let gid: UInt32?
        let name: String
        let snapshot: TraceTaskSnapshot
    }

    private struct ThreadContext {
        let containerID: UInt64
        var snapshot: ThreadSnapshotPayload?
        var name: String?
    }

    private struct ThreadSnapshotPayload {
        let threadID: UInt64
        let waitEvent: UInt64
        let totalSystemCalls: UInt64
        let userTime: UInt64
        let systemTime: UInt64
        let state: UInt32
        let basePriority: Int16
        let scheduledPriority: Int16
        let effectiveQoS: UInt8
        let requestedQoS: UInt8
        let requestedQoSOverride: UInt8
        let ioTier: UInt8
    }

    private static func taskSnapshots(in data: Data) throws -> [TaskSnapshot] {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else {
                throw ATRCProcessParserError.missingStackshot
            }
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let magicBytes: [UInt8] = [0x07, 0x58, 0xa2, 0x59]
            guard let start = firstOffset(of: magicBytes, in: bytes) else {
                throw ATRCProcessParserError.missingStackshot
            }

            var cursor = start
            var currentTask: TaskContext?
            var currentThread: ThreadContext?
            var snapshots: [TaskSnapshot] = []

            while cursor <= bytes.count - 16 {
                guard
                    let type: UInt32 = readLittleEndian(from: base, at: cursor, limit: bytes.count),
                    let payloadSizeValue: UInt32 = readLittleEndian(from: base, at: cursor + 4, limit: bytes.count),
                    let flags: UInt64 = readLittleEndian(from: base, at: cursor + 8, limit: bytes.count)
                else {
                    throw ATRCProcessParserError.malformedStackshot
                }

                let payloadSize = Int(payloadSizeValue)
                let payloadOffset = cursor + 16
                guard payloadSize >= 0, payloadOffset <= bytes.count - payloadSize else {
                    throw ATRCProcessParserError.malformedStackshot
                }

                if type == containerBegin, payloadSize >= 4 {
                    let containerType: UInt32? = readLittleEndian(
                        from: base,
                        at: payloadOffset,
                        limit: bytes.count
                    )
                    if containerType == taskContainer {
                        currentTask = TaskContext(
                            containerID: flags,
                            executableUUID: nil,
                            snapshot: nil,
                            ioStatistics: nil,
                            threads: []
                        )
                    } else if containerType == threadContainer, currentTask != nil {
                        currentThread = ThreadContext(
                            containerID: flags,
                            snapshot: nil,
                            name: nil
                        )
                    }
                } else if type == containerEnd, currentThread?.containerID == flags {
                    if let threadSnapshot = currentThread?.snapshot {
                        let parsedName = currentThread?.name
                        currentTask?.threads.append(
                            TraceThread(
                                threadID: threadSnapshot.threadID,
                                name: parsedName?.isEmpty == false ? parsedName : nil,
                                waitEvent: threadSnapshot.waitEvent,
                                totalSystemCalls: threadSnapshot.totalSystemCalls,
                                userTime: threadSnapshot.userTime,
                                systemTime: threadSnapshot.systemTime,
                                state: threadSnapshot.state,
                                basePriority: threadSnapshot.basePriority,
                                scheduledPriority: threadSnapshot.scheduledPriority,
                                effectiveQoS: threadSnapshot.effectiveQoS,
                                requestedQoS: threadSnapshot.requestedQoS,
                                requestedQoSOverride: threadSnapshot.requestedQoSOverride,
                                ioTier: threadSnapshot.ioTier
                            )
                        )
                    }
                    currentThread = nil
                } else if type == containerEnd, currentTask?.containerID == flags {
                    if let context = currentTask, let payload = context.snapshot {
                        snapshots.append(
                            TaskSnapshot(
                                uniquePID: payload.uniquePID,
                                pid: payload.pid,
                                parentPID: payload.parentPID,
                                uid: payload.uid,
                                gid: payload.gid,
                                name: payload.name,
                                executableUUID: context.executableUUID,
                                snapshot: payload.snapshot,
                                ioStatistics: context.ioStatistics,
                                threads: context.threads
                            )
                        )
                    }
                    currentTask = nil
                } else if arrayTypeRange.contains(type), currentTask != nil {
                    let elementType = UInt32(truncatingIfNeeded: flags >> 32)
                    let elementCount = Int(UInt32(truncatingIfNeeded: flags))
                    if elementType == loadInfo64,
                       elementCount > 0,
                       currentTask?.executableUUID == nil {
                        let padding = Int(type - arrayTypeRange.lowerBound)
                        let dataSize = payloadSize - padding
                        let elementSize = dataSize / elementCount
                        if dataSize >= 0, elementSize >= 24 {
                            currentTask?.executableUUID = uuid(
                                at: payloadOffset + 8,
                                base: base,
                                limit: bytes.count
                            )
                        }
                    }
                } else if type == taskSnapshot, payloadSize >= 120 {
                    guard
                        let uniquePID: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset,
                            limit: bytes.count
                        ),
                        let terminatedThreadUserTime: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 16,
                            limit: bytes.count
                        ),
                        let terminatedThreadSystemTime: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 24,
                            limit: bytes.count
                        ),
                        let startTimeSeconds: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 32,
                            limit: bytes.count
                        ),
                        let physicalFootprintBytes: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 40,
                            limit: bytes.count
                        ),
                        let maximumResidentBytes: UInt64 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 48,
                            limit: bytes.count
                        ),
                        let suspendCount: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 56,
                            limit: bytes.count
                        ),
                        let faults: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 60,
                            limit: bytes.count
                        ),
                        let pageIns: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 64,
                            limit: bytes.count
                        ),
                        let copyOnWriteFaults: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 68,
                            limit: bytes.count
                        ),
                        let wasThrottled: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 72,
                            limit: bytes.count
                        ),
                        let didThrottle: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 76,
                            limit: bytes.count
                        ),
                        let latencyQoS: UInt32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 80,
                            limit: bytes.count
                        ),
                        let pid: Int32 = readLittleEndian(
                            from: base,
                            at: payloadOffset + 84,
                            limit: bytes.count
                        )
                    else {
                        throw ATRCProcessParserError.malformedStackshot
                    }

                    let name = nullTerminatedString(
                        at: payloadOffset + 88,
                        maximumLength: 32,
                        bytes: bytes
                    )
                    let uid: UInt32? = payloadSize >= 124
                        ? readLittleEndian(from: base, at: payloadOffset + 120, limit: bytes.count)
                        : nil
                    let gid: UInt32? = payloadSize >= 128
                        ? readLittleEndian(from: base, at: payloadOffset + 124, limit: bytes.count)
                        : nil
                    let parentPID: Int32? = payloadSize >= 132
                        ? readLittleEndian(from: base, at: payloadOffset + 128, limit: bytes.count)
                        : nil

                    currentTask?.snapshot = TaskSnapshotPayload(
                            uniquePID: uniquePID,
                            pid: pid,
                            parentPID: parentPID,
                            uid: uid,
                            gid: gid,
                            name: name,
                            snapshot: TraceTaskSnapshot(
                                terminatedThreadUserTime: terminatedThreadUserTime,
                                terminatedThreadSystemTime: terminatedThreadSystemTime,
                                startTimeSeconds: startTimeSeconds,
                                physicalFootprintBytes: physicalFootprintBytes,
                                maximumResidentBytes: maximumResidentBytes,
                                suspendCount: suspendCount,
                                faults: faults,
                                pageIns: pageIns,
                                copyOnWriteFaults: copyOnWriteFaults,
                                wasThrottled: wasThrottled != 0,
                                didThrottle: didThrottle != 0,
                                latencyQoS: latencyQoS
                            )
                        )
                } else if type == ioStatistics,
                          currentTask != nil,
                          currentThread == nil,
                          payloadSize >= 160 {
                    currentTask?.ioStatistics = parseIOStatistics(
                        from: base,
                        at: payloadOffset,
                        limit: bytes.count
                    )
                } else if type == threadSnapshot,
                          currentThread != nil,
                          payloadSize >= 104 {
                    currentThread?.snapshot = parseThreadSnapshot(
                        from: base,
                        at: payloadOffset,
                        limit: bytes.count
                    )
                } else if type == threadName, currentThread != nil {
                    currentThread?.name = nullTerminatedString(
                        at: payloadOffset,
                        maximumLength: payloadSize,
                        bytes: bytes
                    )
                }

                let next = payloadOffset + payloadSize
                guard next > cursor else {
                    throw ATRCProcessParserError.malformedStackshot
                }
                cursor = next
                if type == bufferEnd { break }
            }

            return snapshots
        }
    }

    private static func parseIOStatistics(
        from base: UnsafeRawPointer,
        at offset: Int,
        limit: Int
    ) -> TraceIOStatistics? {
        var values: [UInt64] = []
        values.reserveCapacity(20)
        for index in 0..<20 {
            guard let value: UInt64 = readLittleEndian(
                from: base,
                at: offset + index * 8,
                limit: limit
            ) else {
                return nil
            }
            values.append(value)
        }
        return TraceIOStatistics(
            diskReadsCount: values[0],
            diskReadsBytes: values[1],
            diskWritesCount: values[2],
            diskWritesBytes: values[3],
            priorityCounts: Array(values[4...7]),
            priorityBytes: Array(values[8...11]),
            pagingCount: values[12],
            pagingBytes: values[13],
            nonPagingCount: values[14],
            nonPagingBytes: values[15],
            dataCount: values[16],
            dataBytes: values[17],
            metadataCount: values[18],
            metadataBytes: values[19]
        )
    }

    private static func parseThreadSnapshot(
        from base: UnsafeRawPointer,
        at offset: Int,
        limit: Int
    ) -> ThreadSnapshotPayload? {
        guard
            let threadID: UInt64 = readLittleEndian(from: base, at: offset, limit: limit),
            let waitEvent: UInt64 = readLittleEndian(from: base, at: offset + 8, limit: limit),
            let totalSystemCalls: UInt64 = readLittleEndian(from: base, at: offset + 24, limit: limit),
            let userTime: UInt64 = readLittleEndian(from: base, at: offset + 48, limit: limit),
            let systemTime: UInt64 = readLittleEndian(from: base, at: offset + 56, limit: limit),
            let state: UInt32 = readLittleEndian(from: base, at: offset + 88, limit: limit),
            let basePriority: Int16 = readLittleEndian(from: base, at: offset + 96, limit: limit),
            let scheduledPriority: Int16 = readLittleEndian(from: base, at: offset + 98, limit: limit),
            let effectiveQoS: UInt8 = readLittleEndian(from: base, at: offset + 100, limit: limit),
            let requestedQoS: UInt8 = readLittleEndian(from: base, at: offset + 101, limit: limit),
            let requestedQoSOverride: UInt8 = readLittleEndian(from: base, at: offset + 102, limit: limit),
            let ioTier: UInt8 = readLittleEndian(from: base, at: offset + 103, limit: limit)
        else {
            return nil
        }
        return ThreadSnapshotPayload(
            threadID: threadID,
            waitEvent: waitEvent,
            totalSystemCalls: totalSystemCalls,
            userTime: userTime,
            systemTime: systemTime,
            state: state,
            basePriority: basePriority,
            scheduledPriority: scheduledPriority,
            effectiveQoS: effectiveQoS,
            requestedQoS: requestedQoS,
            requestedQoSOverride: requestedQoSOverride,
            ioTier: ioTier
        )
    }

    private static func executablePathMap(in data: Data) -> [UUID: String] {
        let plistOffsets = data.withUnsafeBytes { rawBuffer -> [Int] in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            return allOffsets(of: binaryPlistMagic, in: bytes)
        }

        var result: [UUID: String] = [:]
        for offset in plistOffsets where offset >= 8 {
            guard let lengthValue: UInt64 = data.withUnsafeBytes({ rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                return readLittleEndian(from: base, at: offset - 8, limit: rawBuffer.count)
            }) else {
                continue
            }

            guard lengthValue <= UInt64(Int.max) else { continue }
            let length = Int(lengthValue)
            guard length >= binaryPlistMagic.count, offset <= data.count - length else {
                continue
            }

            let plistData = data.subdata(in: offset..<(offset + length))
            guard let object = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) else {
                continue
            }
            collectExecutablePaths(from: object, into: &result)
        }
        return result
    }

    private static func collectExecutablePaths(
        from object: Any,
        into result: inout [UUID: String]
    ) {
        if let dictionary = object as? [String: Any] {
            if let path = dictionary["Path"] as? String,
               let images = dictionary["Images"] as? [String: Any] {
                for imageValue in images.values {
                    guard
                        let image = imageValue as? [String: Any],
                        let uuidString = image["UUID_String"] as? String,
                        let executableUUID = UUID(uuidString: uuidString)
                    else {
                        continue
                    }
                    result[executableUUID] = path
                }
            }
            for value in dictionary.values {
                collectExecutablePaths(from: value, into: &result)
            }
        } else if let array = object as? [Any] {
            for value in array {
                collectExecutablePaths(from: value, into: &result)
            }
        }
    }

    private static func readLittleEndian<T: FixedWidthInteger>(
        from base: UnsafeRawPointer,
        at offset: Int,
        limit: Int
    ) -> T? {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset <= limit - size else { return nil }
        return base.loadUnaligned(fromByteOffset: offset, as: T.self).littleEndian
    }

    private static func uuid(
        at offset: Int,
        base: UnsafeRawPointer,
        limit: Int
    ) -> UUID? {
        guard offset >= 0, offset <= limit - 16 else { return nil }
        let pointer = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return UUID(uuid: (
            pointer[0], pointer[1], pointer[2], pointer[3],
            pointer[4], pointer[5], pointer[6], pointer[7],
            pointer[8], pointer[9], pointer[10], pointer[11],
            pointer[12], pointer[13], pointer[14], pointer[15]
        ))
    }

    private static func nullTerminatedString(
        at offset: Int,
        maximumLength: Int,
        bytes: UnsafeBufferPointer<UInt8>
    ) -> String {
        guard offset >= 0, offset < bytes.count else { return "" }
        let availableLength = min(maximumLength, bytes.count - offset)
        let value = UnsafeBufferPointer(start: bytes.baseAddress! + offset, count: availableLength)
        let length = value.firstIndex(of: 0) ?? value.endIndex
        return String(decoding: value[..<length], as: UTF8.self)
    }

    private static func firstOffset(
        of needle: [UInt8],
        in bytes: UnsafeBufferPointer<UInt8>
    ) -> Int? {
        guard !needle.isEmpty, needle.count <= bytes.count else { return nil }
        let finalStart = bytes.count - needle.count
        for offset in 0...finalStart where bytes[offset] == needle[0] {
            var matched = true
            for index in 1..<needle.count where bytes[offset + index] != needle[index] {
                matched = false
                break
            }
            if matched { return offset }
        }
        return nil
    }

    private static func allOffsets(
        of needle: [UInt8],
        in bytes: UnsafeBufferPointer<UInt8>
    ) -> [Int] {
        guard !needle.isEmpty, needle.count <= bytes.count else { return [] }
        let finalStart = bytes.count - needle.count
        var offsets: [Int] = []
        for offset in 0...finalStart where bytes[offset] == needle[0] {
            var matched = true
            for index in 1..<needle.count where bytes[offset + index] != needle[index] {
                matched = false
                break
            }
            if matched { offsets.append(offset) }
        }
        return offsets
    }
}
