import Foundation

/// 纯 Swift 实现的 RAR 4.x “存储模式” (method 0x30) 归档写入器。
/// RAR 的压缩算法是专有格式，a-Shell / 非越狱环境没有可用的 RAR 压缩器；
/// 这里生成标准 RAR4 未压缩归档，可被 unrar / WinRAR / 7-Zip 正常解压。
enum RarStoreWriter {
    private struct Entry {
        let name: String
        let sourcePath: String?
        let isDirectory: Bool
        let size: UInt64
        let crc: UInt32
        let mtime: Date
        let mode: UInt32
    }

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var value = UInt32(i)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (0xEDB88320 ^ (value >> 1)) : (value >> 1)
            }
            table[i] = value
        }
        return table
    }()

    private static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = seed ^ 0xFFFFFFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func dosTimestamp(_ date: Date) -> UInt32 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, parts.year ?? 1980))
        let month = max(1, min(12, parts.month ?? 1))
        let day = max(1, min(31, parts.day ?? 1))
        let hour = max(0, min(23, parts.hour ?? 0))
        let minute = max(0, min(59, parts.minute ?? 0))
        let second = max(0, min(59, parts.second ?? 0))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        return UInt32(dosTime) | (UInt32(dosDate) << 16)
    }

    private static func attributes(at path: String) -> (size: UInt64, mtime: Date, mode: UInt32, isDirectory: Bool) {
        let fm = FileManager.default
        let attrs = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        let isDirectory = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? (isDirectory ? 0o755 : 0o644)
        let mtime = (attrs[.modificationDate] as? Date) ?? Date()
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let typeBits: UInt32 = isDirectory ? 0o040000 : 0o100000
        return (size, mtime, typeBits | (permissions & 0o7777), isDirectory)
    }

    private static func makeDirectoryEntry(path: String, name: String) -> Entry {
        let info = attributes(at: path)
        return Entry(name: name, sourcePath: nil, isDirectory: true, size: 0, crc: 0,
                     mtime: info.mtime, mode: info.mode)
    }

    private static func makeFileEntry(path: String, name: String) throws -> Entry {
        let info = attributes(at: path)
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var crc: UInt32 = 0
        var total: UInt64 = 0
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            crc = crc32(chunk, seed: crc)
            total += UInt64(chunk.count)
        }
        return Entry(name: name, sourcePath: path, isDirectory: false, size: total, crc: crc,
                     mtime: info.mtime, mode: info.mode)
    }

    private static func collectDirectory(_ directory: String, prefix: String,
                                         into entries: inout [Entry], log: (String) -> Void) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(at: URL(fileURLWithPath: directory),
                                                  includingPropertiesForKeys: nil, options: [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for child in children {
            let name = prefix.isEmpty ? child.lastPathComponent : prefix + "/" + child.lastPathComponent
            let info = attributes(at: child.path)
            if info.isDirectory {
                entries.append(makeDirectoryEntry(path: child.path, name: name))
                try collectDirectory(child.path, prefix: name, into: &entries, log: log)
            } else {
                entries.append(try makeFileEntry(path: child.path, name: name))
            }
        }
    }

    private static func mainHeader() -> Data {
        var body = Data([0x73])
        appendLE16(&body, 0x0000) // flags
        appendLE16(&body, 13)     // HEAD_SIZE
        appendLE16(&body, 0)      // RESERVED1
        appendLE32(&body, 0)      // RESERVED2
        var out = Data()
        appendLE16(&out, UInt16(truncatingIfNeeded: crc32(body)))
        out.append(body)
        return out
    }

    private static func endHeader() -> Data {
        var body = Data([0x7B])
        appendLE16(&body, 0x4000) // SKIP_IF_UNKNOWN
        appendLE16(&body, 7)      // HEAD_SIZE
        var out = Data()
        appendLE16(&out, UInt16(truncatingIfNeeded: crc32(body)))
        out.append(body)
        return out
    }

    private static func entryHeader(_ entry: Entry) throws -> Data {
        let nameData = Data(entry.name.utf8)
        guard !nameData.isEmpty, nameData.count <= Int(UInt16.max) else {
            throw NSError(domain: "rar", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "文件名长度无效：\(entry.name)"])
        }
        let large = entry.size > 0xFFFFFFFF
        var flags: UInt16 = 0x8000
        if entry.isDirectory { flags |= 0x00E0 }
        if large { flags |= 0x0100 }
        if entry.name.unicodeScalars.contains(where: { $0.value >= 0x80 }) { flags |= 0x0200 }

        let headerSize = 32 + nameData.count + (large ? 8 : 0)
        let sizeLow = UInt32(truncatingIfNeeded: entry.size)
        let sizeHigh = UInt32(truncatingIfNeeded: entry.size >> 32)

        var body = Data([0x74])
        appendLE16(&body, flags)
        appendLE16(&body, UInt16(headerSize))
        appendLE32(&body, sizeLow)
        appendLE32(&body, sizeLow)
        body.append(3) // HOST_OS: Unix
        appendLE32(&body, entry.isDirectory ? 0 : entry.crc)
        appendLE32(&body, dosTimestamp(entry.mtime))
        body.append(entry.isDirectory ? 20 : 29) // UNP_VER
        body.append(0x30)                        // METHOD: store
        appendLE16(&body, UInt16(nameData.count))
        appendLE32(&body, entry.mode)
        if large {
            appendLE32(&body, sizeHigh)
            appendLE32(&body, sizeHigh)
        }
        body.append(nameData)
        var out = Data()
        appendLE16(&out, UInt16(truncatingIfNeeded: crc32(body)))
        out.append(body)
        return out
    }

    /// inputs: (本地路径, 归档内名称)。name 为空表示目录内容直接放在归档根目录。
    static func createArchive(at archivePath: String,
                              inputs: [(path: String, name: String)],
                              log: (String) -> Void) throws {
        let fm = FileManager.default
        var entries: [Entry] = []
        for input in inputs {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: input.path, isDirectory: &isDirectory) else {
                throw NSError(domain: "rar", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "无法访问：\(input.path)"])
            }
            let cleanedName = input.name
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .replacingOccurrences(of: "\\", with: "/")
            if isDirectory.boolValue {
                if !cleanedName.isEmpty {
                    entries.append(makeDirectoryEntry(path: input.path, name: cleanedName))
                }
                try collectDirectory(input.path, prefix: cleanedName, into: &entries, log: log)
            } else {
                let name = cleanedName.isEmpty
                    ? URL(fileURLWithPath: input.path).lastPathComponent : cleanedName
                entries.append(try makeFileEntry(path: input.path, name: name))
            }
        }
        guard !entries.isEmpty else {
            throw NSError(domain: "rar", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "没有可添加的文件"])
        }

        let tempURL = URL(fileURLWithPath: archivePath + ".rar-tmp-\(ProcessInfo.processInfo.processIdentifier)")
        try? fm.removeItem(at: tempURL)
        guard fm.createFile(atPath: tempURL.path, contents: nil) else {
            throw NSError(domain: "rar", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建归档：\(archivePath)"])
        }
        let output = try FileHandle(forWritingTo: tempURL)
        do {
            try output.write(contentsOf: Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]))
            try output.write(contentsOf: mainHeader())
            for entry in entries {
                try output.write(contentsOf: try entryHeader(entry))
                if entry.isDirectory {
                    log("Adding    \(entry.name)/")
                    continue
                }
                log("Adding    \(entry.name)  (\(entry.size) bytes, stored)")
                guard let source = entry.sourcePath else { continue }
                let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: source))
                defer { try? input.close() }
                while true {
                    let chunk = try input.read(upToCount: 256 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    try output.write(contentsOf: chunk)
                }
            }
            try output.write(contentsOf: endHeader())
            try output.close()
        } catch {
            try? output.close()
            try? fm.removeItem(at: tempURL)
            throw error
        }

        let archiveURL = URL(fileURLWithPath: archivePath)
        try? fm.removeItem(at: archiveURL)
        try fm.moveItem(at: tempURL, to: archiveURL)
    }
}
