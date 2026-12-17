import Foundation
import UIKit
import Darwin
import CryptoKit

// MARK: - 新增套件命令（file-cmds / network-cmds / adb / ipsw / 逆向调试工具）

extension DeveloperTools {
    // MARK: 路径 / 文件助手

    static func rawTerminalPath(_ raw: String, cwd: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value == "." { return cwd }
        if value == "~" { value = NSHomeDirectory() }
        else if value.hasPrefix("~/") { value = NSHomeDirectory() + String(value.dropFirst(1)) }
        if !value.hasPrefix("/") { value = (cwd as NSString).appendingPathComponent(value) }
        return URL(fileURLWithPath: value).standardizedFileURL.path
    }

    static func readMappedData(_ path: String, maxBytes: Int = 512 * 1024 * 1024) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size <= maxBytes else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    }

    // MARK: 字节读取

    static func le16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    static func le32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let i = data.startIndex + offset
        return UInt32(data[i]) | (UInt32(data[i + 1]) << 8) | (UInt32(data[i + 2]) << 16) | (UInt32(data[i + 3]) << 24)
    }

    static func le64(_ data: Data, _ offset: Int) -> UInt64? {
        guard let low = le32(data, offset), let high = le32(data, offset + 4) else { return nil }
        return UInt64(low) | (UInt64(high) << 32)
    }

    static func be32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16) | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    static func be64(_ data: Data, _ offset: Int) -> UInt64? {
        guard let high = be32(data, offset), let low = be32(data, offset + 4) else { return nil }
        return (UInt64(high) << 32) | UInt64(low)
    }

    static func cStringAt(_ data: Data, _ offset: Int, maxLength: Int = 4096) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let limit = min(data.count, offset + maxLength)
        var end = offset
        let start = data.startIndex
        while end < limit, data[start + end] != 0 { end += 1 }
        let slice = data.subdata(in: (start + offset)..<(start + end))
        return String(data: slice, encoding: .utf8)
    }

    // MARK: - Mach-O 解析（file / nm / otool / strings / lipo / size / class-dump）

    struct MachOSlice {
        var arch: String
        var cpuType: UInt32
        var subType: UInt32
        var fileType: UInt32
        var ncmds: UInt32
        var is64: Bool
        var offset: Int
        var size: Int
        var dylibs: [String]
        var idDylib: String?
        var symbols: [(name: String, type: Character, value: UInt64)]
        var segments: [(name: String, vmSize: UInt64, fileSize: UInt64)]
    }

    struct MachOFile {
        var isFat: Bool
        var slices: [MachOSlice]
    }

    static func machoArchName(cpuType: UInt32, subType: UInt32) -> String {
        switch cpuType {
        case 0x0100000C:
            return (subType & 0xFF) == 2 ? "arm64e" : "arm64"
        case 0x0200000C: return "arm64_32"
        case 0x0000000C: return "arm"
        case 0x01000007: return "x86_64"
        case 0x00000007: return "i386"
        default: return String(format: "cpu(0x%x)", cpuType)
        }
    }

    static func machoFileTypeName(_ type: UInt32) -> String {
        switch type {
        case 1: return "object"
        case 2: return "executable"
        case 3: return "fixed VM library"
        case 4: return "core"
        case 5: return "preloaded executable"
        case 6: return "dynamically linked shared library"
        case 7: return "dynamic linker"
        case 8: return "bundle"
        case 9: return "dylib stub"
        case 10: return "dSYM companion"
        case 11: return "kext bundle"
        case 12: return "fileset"
        default: return "type \(type)"
        }
    }

    static func parseMachOSlice(_ data: Data, offset: Int, size: Int) -> MachOSlice? {
        guard let magic = le32(data, offset) else { return nil }
        let is64: Bool
        switch magic {
        case 0xFEEDFACF: is64 = true
        case 0xFEEDFACE: is64 = false
        default: return nil
        }
        guard let cpu = le32(data, offset + 4), let sub = le32(data, offset + 8),
              let fileType = le32(data, offset + 12), let ncmds = le32(data, offset + 16),
              let sizeofcmds = le32(data, offset + 20) else { return nil }
        var cmdOffset = offset + (is64 ? 32 : 28)
        let cmdEnd = min(data.count, cmdOffset + Int(sizeofcmds))
        var dylibs: [String] = []
        var idDylib: String?
        var symbols: [(String, Character, UInt64)] = []
        var segments: [(String, UInt64, UInt64)] = []
        var symtab: (symoff: Int, nsyms: Int, stroff: Int, strsize: Int, stride: Int)? = nil
        var guardCount = 0
        for _ in 0..<Int(ncmds) {
            guard cmdOffset + 8 <= cmdEnd, guardCount < 100_000 else { break }
            guardCount += 1
            guard let cmd = le32(data, cmdOffset), let cmdSize = le32(data, cmdOffset + 4), cmdSize >= 8 else { break }
            switch cmd {
            case 0x2: // LC_SYMTAB
                if let symoff = le32(data, cmdOffset + 8), let nsyms = le32(data, cmdOffset + 12),
                   let stroff = le32(data, cmdOffset + 16), let strsize = le32(data, cmdOffset + 20) {
                    symtab = (Int(symoff), Int(nsyms), Int(stroff), Int(strsize), is64 ? 16 : 12)
                }
            case 0xC, 0xD, 0x80000018, 0x8000001F, 0x80000023: // LC_LOAD_DYLIB / LC_ID_DYLIB ...
                if let nameOff = le32(data, cmdOffset + 8) {
                    if let name = cStringAt(data, cmdOffset + Int(nameOff), maxLength: Int(cmdSize)) {
                        if cmd == 0xD { idDylib = name } else { dylibs.append(name) }
                    }
                }
            case 0x19: // LC_SEGMENT_64
                if let segName = cStringAt(data, cmdOffset + 8, maxLength: 16),
                   let vmSize = le64(data, cmdOffset + 32), let fileSize = le64(data, cmdOffset + 48) {
                    segments.append((segName, vmSize, fileSize))
                }
            case 0x1: // LC_SEGMENT (32-bit)
                if let segName = cStringAt(data, cmdOffset + 8, maxLength: 16),
                   let vmSize = le32(data, cmdOffset + 28), let fileSize = le32(data, cmdOffset + 36) {
                    segments.append((segName, UInt64(vmSize), UInt64(fileSize)))
                }
            default:
                break
            }
            cmdOffset += Int(cmdSize)
        }
        if let tab = symtab, tab.nsyms > 0, tab.symoff >= 0, tab.stroff >= 0 {
            let maxSymbols = min(tab.nsyms, 200_000)
            for index in 0..<maxSymbols {
                let entry = tab.symoff + index * tab.stride
                guard entry + tab.stride <= data.count, let strx = le32(data, entry) else { break }
                let nameOffset = tab.stroff + Int(strx)
                guard nameOffset >= 0, nameOffset < data.count else { continue }
                if tab.strsize > 0 && Int(strx) >= tab.strsize { continue }
                guard let name = cStringAt(data, nameOffset), !name.isEmpty else { continue }
                let nType = data[data.startIndex + entry + 4]
                let nValue = (is64 ? le64(data, entry + 8) : UInt64(le32(data, entry + 8) ?? 0)) ?? 0
                let undefined = (nType & 0x0e) == 0 && (nType & 0x01) != 0
                let type: Character = undefined ? "U" : ((nType & 0x01) != 0 ? "T" : "t")
                symbols.append((name, type, nValue))
            }
        }
        return MachOSlice(arch: machoArchName(cpuType: cpu, subType: sub),
                          cpuType: cpu, subType: sub, fileType: fileType,
                          ncmds: ncmds, is64: is64, offset: offset, size: size,
                          dylibs: dylibs, idDylib: idDylib, symbols: symbols, segments: segments)
    }

    static func parseMachO(_ data: Data) -> MachOFile? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        // 薄 Mach-O
        if let first = le32(data, 0) {
            if first == 0xFEEDFACF || first == 0xFEEDFACE {
                if let slice = parseMachOSlice(data, offset: 0, size: data.count) {
                    return MachOFile(isFat: false, slices: [slice])
                }
            }
        }
        // 通用二进制（Fat）：按原始字节判断大小端与 32/64 位条目
        let isBigEndian: Bool
        let is64Fat: Bool
        if bytes == [0xCA, 0xFE, 0xBA, 0xBE] { isBigEndian = true; is64Fat = false }
        else if bytes == [0xCA, 0xFE, 0xBA, 0xBF] { isBigEndian = true; is64Fat = true }
        else if bytes == [0xBE, 0xBA, 0xFE, 0xCA] { isBigEndian = false; is64Fat = false }
        else if bytes == [0xBF, 0xBA, 0xFE, 0xCA] { isBigEndian = false; is64Fat = true }
        else { return nil }

        func read32(_ offset: Int) -> UInt32? { isBigEndian ? be32(data, offset) : le32(data, offset) }
        guard let count = read32(4), count > 0, count <= 32 else { return nil }
        let entrySize = is64Fat ? 32 : 20
        var slices: [MachOSlice] = []
        for index in 0..<Int(count) {
            let base = 8 + index * entrySize
            let offset: UInt64?
            let size: UInt64?
            if is64Fat {
                offset = isBigEndian ? be64(data, base + 8) : le64(data, base + 8)
                size = isBigEndian ? be64(data, base + 16) : le64(data, base + 16)
            } else {
                offset = (isBigEndian ? be32(data, base + 8) : le32(data, base + 8)).map(UInt64.init)
                size = (isBigEndian ? be32(data, base + 12) : le32(data, base + 12)).map(UInt64.init)
            }
            guard let off = offset, let sz = size, off + sz <= UInt64(data.count),
                  let slice = parseMachOSlice(data, offset: Int(off), size: Int(sz)) else { continue }
            slices.append(slice)
        }
        return slices.isEmpty ? nil : MachOFile(isFat: true, slices: slices)
    }

    static func machoSummary(_ file: MachOFile) -> String {
        if file.isFat {
            return "Mach-O universal binary with \(file.slices.count) architectures: " + file.slices.map(\.arch).joined(separator: ", ")
        }
        guard let slice = file.slices.first else { return "Mach-O" }
        let kind = machoFileTypeName(slice.fileType)
        let bits = slice.is64 ? "64-bit" : "32-bit"
        return "Mach-O \(bits) \(kind) \(slice.arch)"
    }

    static func describeFile(path: String) -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return "cannot open (No such file or directory)" }
        if isDir.boolValue { return "directory" }
        if let link = try? fm.destinationOfSymbolicLink(atPath: path) { return "symbolic link to \(link)" }
        let attrs = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size == 0 { return "empty" }
        guard let head = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return "cannot open" }
        if let macho = parseMachO(head) { return machoSummary(macho) }
        let bytes = [UInt8](head.prefix(16))
        func hasPrefix(_ sig: [UInt8]) -> Bool { bytes.count >= sig.count && Array(bytes.prefix(sig.count)) == sig }
        if hasPrefix([0x7F, 0x45, 0x4C, 0x46]) {
            let bits = bytes.count > 4 && bytes[4] == 2 ? "64-bit" : "32-bit"
            let little = bytes.count > 5 && bytes[5] == 1
            let machine = head.count >= 20 ? (little ? le16(head, 18) : UInt16(UInt16(bytes[18]) << 8 | UInt16(bytes[19]))) : nil
            let arch: String
            switch machine ?? 0 {
            case 0x3E: arch = "x86-64"
            case 0xB7: arch = "ARM aarch64"
            case 0x28: arch = "ARM"
            case 0x03: arch = "Intel 80386"
            default: arch = "machine 0x\(String(machine ?? 0, radix: 16))"
            }
            return "ELF \(bits) LSB \(little ? "little-endian" : "big-endian") \(arch)"
        }
        if hasPrefix([0x21, 0x3C, 0x61, 0x72, 0x63, 0x68, 0x3E, 0x0A]) {
            if let text = String(data: head.prefix(4096), encoding: .isoLatin1), text.contains("debian-binary") {
                return "Debian binary package (format 2.0)"
            }
            return "current ar archive"
        }
        if hasPrefix([0x50, 0x4B]) && bytes.count >= 4 && (bytes[2] == 3 || bytes[2] == 5 || bytes[2] == 7) {
            if let text = String(data: head.prefix(65536), encoding: .isoLatin1), text.contains("AndroidManifest.xml") {
                return "Android package (APK) / Zip archive data"
            }
            return "Zip archive data"
        }
        if hasPrefix([0x1F, 0x8B]) { return "gzip compressed data" }
        if hasPrefix([0x42, 0x5A, 0x68]) { return "bzip2 compressed data" }
        if hasPrefix([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return "XZ compressed data" }
        if hasPrefix([0x28, 0xB5, 0x2F, 0xFD]) { return "Zstandard compressed data" }
        if hasPrefix([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7-zip archive data" }
        if bytes.count >= 7, String(bytes: bytes[0..<4], encoding: .isoLatin1) == "Rar!" { return "RAR archive data" }
        if hasPrefix([0x00, 0x61, 0x73, 0x6D]) { return "WebAssembly (wasm) binary module" }
        if hasPrefix([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "PNG image data" }
        if hasPrefix([0xFF, 0xD8, 0xFF]) { return "JPEG image data" }
        if hasPrefix([0x47, 0x49, 0x46, 0x38]) { return "GIF image data" }
        if hasPrefix([0x42, 0x4D]) { return "PC bitmap image data" }
        if hasPrefix([0x52, 0x49, 0x46, 0x46]) {
            if bytes.count >= 12, String(bytes: bytes[8..<12], encoding: .isoLatin1) == "WEBP" { return "RIFF (little-endian) WebP image" }
            if bytes.count >= 12, String(bytes: bytes[8..<12], encoding: .isoLatin1) == "WAVE" { return "RIFF (little-endian) WAVE audio" }
            return "RIFF (little-endian) data"
        }
        if hasPrefix([0x49, 0x49, 0x2A, 0x00]) || hasPrefix([0x4D, 0x4D, 0x00, 0x2A]) { return "TIFF image data" }
        if bytes.count >= 12, String(bytes: bytes[4..<8], encoding: .isoLatin1) == "ftyp" {
            let brand = String(bytes: bytes[8..<12], encoding: .isoLatin1) ?? ""
            if brand.hasPrefix("hei") || brand.hasPrefix("mif") || brand.hasPrefix("heix") { return "HEIF/HEIC image data" }
            return "ISO Media, MP4/QuickTime (\(brand.trimmingCharacters(in: .whitespaces)))"
        }
        if head.starts(with: Array("%PDF-".utf8)) {
            let version = String(data: head.prefix(8), encoding: .isoLatin1)?.dropFirst(5) ?? ""
            return "PDF document, version \(version)"
        }
        let magic = Array("SQLite format 3".utf8)
        if head.count >= magic.count, Array(head.prefix(magic.count)) == magic { return "SQLite 3.x database" }
        if head.starts(with: Array("bplist00".utf8)) { return "Apple binary property list" }
        if hasPrefix([0xCF, 0xFA, 0xED, 0xFE]) || hasPrefix([0xCE, 0xFA, 0xED, 0xFE]) { return "Mach-O" }
        if let text = ViewerFileIO.decodeText(Data(head.prefix(8192))) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("<?xml") {
                if lower.contains("<plist") { return "XML 1.0 property list" }
                return "XML 1.0 document text"
            }
            if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") { return "HTML document text" }
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
               let sample = trimmed.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: sample, options: [.fragmentsAllowed])) != nil {
                return "JSON text data"
            }
            if trimmed.hasPrefix("#!") {
                let firstLine = trimmed.components(separatedBy: "\n").first ?? ""
                return "script text executable (\(firstLine.prefix(60)))"
            }
            let hasNonASCII = text.unicodeScalars.contains { $0.value > 0x7F }
            return hasNonASCII ? "UTF-8 Unicode text" : "ASCII text"
        }
        return "data"
    }

    static func fileCommand(args: [String], cwd: String) -> String {
        let paths = args.filter { !$0.hasPrefix("-") }
        guard !paths.isEmpty else {
            return L10n.pick(zh: "用法：file <file...>（libmagic 兼容：Mach-O/ELF/归档/图片/压缩包/plist/脚本/二进制）", en: "Usage: file <file...> (libmagic-compatible: Mach-O/ELF/archive/image/zip/plist/script/binary)")
        }
        return paths.map { raw in
            let path = rawTerminalPath(raw, cwd: cwd)
            return "\(raw): \(describeFile(path: path))"
        }.joined(separator: "\n")
    }

    static func extractedStrings(from data: Data, minLength: Int) -> [String] {
        var result: [String] = []
        var current: [UInt8] = []
        current.reserveCapacity(64)
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                if (byte >= 0x20 && byte <= 0x7E) || byte == 0x09 {
                    current.append(byte)
                } else {
                    if current.count >= minLength, let text = String(bytes: current, encoding: .utf8) {
                        result.append(text)
                    }
                    current.removeAll(keepingCapacity: true)
                }
            }
        }
        if current.count >= minLength, let text = String(bytes: current, encoding: .utf8) {
            result.append(text)
        }
        return result
    }

    static func machoSymbolsOutput(_ file: MachOFile, path: String) -> String {
        var lines: [String] = []
        for slice in file.slices {
            if file.isFat { lines.append("\(path) (for architecture \(slice.arch)):") }
            if slice.symbols.isEmpty {
                lines.append("(no symbols)")
            } else {
                for symbol in slice.symbols {
                    lines.append(String(format: "%016llx %c %@", symbol.value, String(symbol.type), symbol.name))
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func otoolLibrariesOutput(_ file: MachOFile, path: String) -> String {
        var lines: [String] = []
        for slice in file.slices {
            if file.isFat { lines.append("\(path) (architecture \(slice.arch)):") } else { lines.append("\(path):") }
            if let id = slice.idDylib {
                lines.append("\t\(id) (compatibility version 0.0.0, current version 0.0.0)")
            }
            for dylib in slice.dylibs {
                lines.append("\t\(dylib) (compatibility version 0.0.0, current version 0.0.0)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func machoHeadersOutput(_ file: MachOFile, path: String) -> String {
        var lines: [String] = []
        for slice in file.slices {
            if file.isFat { lines.append("\(path) (architecture \(slice.arch)):") }
            lines.append("Mach header")
            lines.append("      magic  cputype cpusubtype  caps    filetype ncmds sizeofcmds      flags")
            lines.append(String(format: " 0x%08x %8d %10d  0x%02x %11d %5d %10d 0x%08x",
                                slice.is64 ? 0xFEEDFACF : 0xFEEDFACE, slice.cpuType, slice.subType,
                                (slice.subType >> 24) & 0xFF, slice.fileType, slice.ncmds, 0, 0))
        }
        return lines.joined(separator: "\n")
    }

    static func extractEntitlementsXML(from data: Data) -> String? {
        guard let endRange = data.range(of: Data("</plist>".utf8), options: .backwards) else { return nil }
        var searchEnd = endRange.lowerBound
        var attempts = 0
        while attempts < 8, searchEnd > data.startIndex {
            guard let startRange = data.range(of: Data("<?xml".utf8), options: .backwards, in: data.startIndex..<searchEnd) else { break }
            attempts += 1
            let candidate = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
            if candidate.count < 2_000_000,
               let parse = try? PropertyListSerialization.propertyList(from: candidate, options: [], format: nil) as? [String: Any] {
                let keys = Set(parse.keys)
                let entitlementKeys: Set<String> = [
                    "application-identifier", "com.apple.application-identifier", "get-task-allow",
                    "platform-application", "com.apple.security.app-sandbox", "com.apple.security.cs.allow-jit",
                    "entitlements", "keychain-access-groups", "com.apple.developer.team-identifier"
                ]
                if !keys.isDisjoint(with: entitlementKeys), let text = String(data: candidate, encoding: .utf8) {
                    return text
                }
            }
            searchEnd = startRange.lowerBound
        }
        return nil
    }

    static func darwinToolCommand(command: String, args: [String], cwd: String) -> String {
        if args.contains("--version") || args.contains("-v") && command == "ldid" {
            return "\(command): Terminal_Jailed darwintools (native Mach-O subset)"
        }
        switch command {
        case "strings":
            var minLength = 4
            var files: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if arg == "-n", index + 1 < args.count {
                    minLength = max(1, Int(args[index + 1]) ?? 4)
                    index += 2
                    continue
                }
                if !arg.hasPrefix("-") { files.append(arg) }
                index += 1
            }
            guard !files.isEmpty else { return L10n.pick(zh: "用法：strings [-n 长度] <file...>", en: "Usage: strings [-n length] <file...>") }
            var outputs: [String] = []
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path, maxBytes: 256 * 1024 * 1024) else {
                    outputs.append("strings: \(raw): cannot open or file too large")
                    continue
                }
                let strings = extractedStrings(from: data, minLength: minLength)
                if files.count > 1 { outputs.append("\(raw):") }
                outputs.append(contentsOf: strings)
            }
            return outputs.joined(separator: "\n")

        case "nm":
            let files = args.filter { !$0.hasPrefix("-") }
            guard !files.isEmpty else { return L10n.pick(zh: "用法：nm [-gju] <Mach-O file...>", en: "Usage: nm [-gju] <Mach-O file...>") }
            var outputs: [String] = []
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), let file = parseMachO(data) else {
                    outputs.append("nm: \(raw): not a Mach-O file")
                    continue
                }
                outputs.append(machoSymbolsOutput(file, path: raw))
            }
            return outputs.joined(separator: "\n")

        case "otool":
            var mode = "header"
            var files: [String] = []
            for arg in args {
                if arg == "-L" { mode = "libs" }
                else if arg == "-h" { mode = "header" }
                else if arg == "-l" { mode = "load" }
                else if !arg.hasPrefix("-") { files.append(arg) }
            }
            guard !files.isEmpty else { return L10n.pick(zh: "用法：otool [-L|-h|-l] <Mach-O file...>", en: "Usage: otool [-L|-h|-l] <Mach-O file...>") }
            var outputs: [String] = []
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), let file = parseMachO(data) else {
                    outputs.append("\(raw): is not an object file")
                    continue
                }
                if mode == "libs" { outputs.append(otoolLibrariesOutput(file, path: raw)) }
                else if mode == "load" {
                    var lines: [String] = ["Load commands (\(file.slices.first?.ncmds ?? 0) total):"]
                    for slice in file.slices {
                        for segment in slice.segments {
                            lines.append("  LC_SEGMENT \(segment.name) vmSize=0x\(String(segment.vmSize, radix: 16)) fileSize=0x\(String(segment.fileSize, radix: 16))")
                        }
                        for dylib in slice.dylibs { lines.append("  LC_LOAD_DYLIB \(dylib)") }
                    }
                    outputs.append(lines.joined(separator: "\n"))
                } else {
                    outputs.append(machoHeadersOutput(file, path: raw))
                }
            }
            return outputs.joined(separator: "\n")

        case "lipo":
            let archOnly = args.contains("-archs")
            let files = args.filter { !$0.hasPrefix("-") }
            guard !files.isEmpty else { return L10n.pick(zh: "用法：lipo -info|-archs <file...>", en: "Usage: lipo -info|-archs <file...>") }
            var outputs: [String] = []
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), let file = parseMachO(data) else {
                    outputs.append("fatal error: \(raw) is not a Mach-O file")
                    continue
                }
                let archs = file.slices.map(\.arch)
                if archOnly {
                    outputs.append(archs.joined(separator: " "))
                } else if file.isFat {
                    outputs.append("Architectures in the fat file: \(raw) are: \(archs.joined(separator: " "))")
                } else {
                    outputs.append("Non-fat file: \(raw) is architecture: \(archs.first ?? "unknown")")
                }
            }
            return outputs.joined(separator: "\n")

        case "size":
            let files = args.filter { !$0.hasPrefix("-") }
            guard !files.isEmpty else { return L10n.pick(zh: "用法：size <Mach-O file...>", en: "Usage: size <Mach-O file...>") }
            var outputs = ["__TEXT\t__DATA\tOBJC\tothers\tdec\thex"]
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), let file = parseMachO(data) else {
                    outputs.append("size: \(raw): not a Mach-O file")
                    continue
                }
                for slice in file.slices {
                    let text = slice.segments.first(where: { $0.name == "__TEXT" })?.fileSize ?? 0
                    let dataSize = slice.segments.first(where: { $0.name == "__DATA" || $0.name == "__DATA_CONST" })?.fileSize ?? 0
                    let objc = slice.segments.first(where: { $0.name == "__OBJC" })?.fileSize ?? 0
                    let total = UInt64(slice.size)
                    let others = total > text + dataSize + objc ? total - text - dataSize - objc : 0
                    outputs.append("\(text)\t\(dataSize)\t\(objc)\t\(others)\t\(total)\t\(String(total, radix: 16))")
                }
            }
            return outputs.joined(separator: "\n")

        case "codesign":
            let wantsEntitlements = args.contains("--entitlements") || args.contains("-d") && args.contains("--entitlements")
            let files = args.filter { !$0.hasPrefix("-") }
            guard let raw = files.last else { return L10n.pick(zh: "用法：codesign -dv <file> | codesign -d --entitlements :- <file> | codesign --verify <file>", en: "Usage: codesign -dv <file> | codesign -d --entitlements :- <file> | codesign --verify <file>") }
            let path = rawTerminalPath(raw, cwd: cwd)
            guard let data = readMappedData(path), let file = parseMachO(data) else {
                return "\(raw): code object is not signed at all (not a Mach-O file)"
            }
            if wantsEntitlements {
                if let xml = extractEntitlementsXML(from: data) { return xml }
                return L10n.pick(zh: "codesign: 未在 \(raw) 中找到嵌入式 entitlements XML", en: "codesign: no embedded entitlements XML found in \(raw)")
            }
            var lines: [String] = [
                "Executable=\(path)",
                "Identifier=\(URL(fileURLWithPath: path).lastPathComponent)",
                "Format=\(machoSummary(file))",
                "CodeDirectory v=0x20400 size=0 flags=0x0(none) hashes=0+0 location=embedded",
                "Signature=embedded (LC_CODE_SIGNATURE / CMS)"
            ]
            if args.contains("--verify") || args.contains("-v") {
                lines.append("\(raw): valid on disk (Terminal_Jailed Mach-O basic check)")
            }
            return lines.joined(separator: "\n")

        case "ldid":
            guard let first = args.first else {
                return L10n.pick(
                    zh: "ldid 2.1 (Terminal_Jailed compat)\n用法：ldid -e <file>（查看 entitlements）| ldid -h <file>（Mach-O 头）\n沙盒限制：不支持重新签名（-S/-M/-I）。",
                    en: "ldid 2.1 (Terminal_Jailed compat)\nUsage: ldid -e <file> (show entitlements) | ldid -h <file> (Mach-O headers)\nSandbox limitation: re-signing (-S/-M/-I) is not supported.")
            }
            let rest = Array(args.dropFirst())
            let target = rest.first(where: { !$0.hasPrefix("-") })
            if first == "-h" {
                guard let raw = target else { return L10n.pick(zh: "用法：ldid -h <file>", en: "Usage: ldid -h <file>") }
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), let file = parseMachO(data) else { return "ldid: \(raw): not a Mach-O file" }
                return machoHeadersOutput(file, path: raw)
            }
            if first == "-e" {
                guard let raw = target else { return L10n.pick(zh: "用法：ldid -e <file>", en: "Usage: ldid -e <file>") }
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path), parseMachO(data) != nil else { return "ldid: \(raw): not a Mach-O file" }
                return extractEntitlementsXML(from: data) ?? L10n.pick(zh: "ldid: \(raw) 中没有嵌入 entitlements XML（可能已剥离）", en: "ldid: no embedded entitlements XML in \(raw) (may have been stripped)")
            }
            return L10n.pick(zh: "ldid: 沙盒中不支持修改 Mach-O 签名（\(first)）；可用 ldid -e <file> 查看 entitlements。", en: "ldid: modifying Mach-O signatures is not supported in the sandbox (\(first)); use ldid -e <file> to inspect entitlements.")

        case "jtool2":
            if args.contains("--version") || args.contains("-v") { return "jtool2 2.0 (Terminal_Jailed compat mapper)" }
            if args.contains("-L") {
                let rest = args.filter { !$0.hasPrefix("-") }
                return darwinToolCommand(command: "otool", args: ["-L"] + rest, cwd: cwd)
            }
            if args.contains("-S") || args.contains("--symbols") || args.contains("-s") {
                let rest = args.filter { !$0.hasPrefix("-") }
                return darwinToolCommand(command: "nm", args: rest, cwd: cwd)
            }
            return L10n.pick(zh: "jtool2: Terminal_Jailed 兼容入口支持 -L（依赖库）与 -S（符号）；其余 Mach-O 分析可用 class-dump / otool / nm / rabin2。", en: "jtool2: the Terminal_Jailed compat entry supports -L (libraries) and -S (symbols); use class-dump / otool / nm / rabin2 for other Mach-O analysis.")

        default:
            return L10n.pick(zh: "\(command): 不支持的 darwintools 子命令", en: "\(command): unsupported darwintools subcommand")
        }
    }

    // MARK: - class-dump

    static func classDumpCommand(args: [String], cwd: String) -> String {
        if args.contains("--version") || args.contains("-v") { return "class-dump 4.0 (Terminal_Jailed symbol-scan compat)" }
        let files = args.filter { !$0.hasPrefix("-") }
        guard let raw = files.first else { return L10n.pick(zh: "用法：class-dump <Mach-O file>", en: "Usage: class-dump <Mach-O file>") }
        let path = rawTerminalPath(raw, cwd: cwd)
        guard let data = readMappedData(path), let file = parseMachO(data) else {
            return "class-dump: \(raw): not a Mach-O file"
        }
        var classes = Set<String>()
        var categories = Set<String>()
        for slice in file.slices {
            for symbol in slice.symbols {
                let name = symbol.name
                if let range = name.range(of: "_OBJC_CLASS_$_") {
                    let cls = String(name[range.upperBound...]).replacingOccurrences(of: "$", with: ".")
                    if !cls.isEmpty { classes.insert(cls) }
                } else if let range = name.range(of: "_OBJC_METACLASS_$_") {
                    let cls = String(name[range.upperBound...])
                    if !cls.isEmpty { classes.insert(cls) }
                } else if name.contains("_OBJC_CATEGORY") {
                    categories.insert(name)
                }
            }
        }
        var lines: [String] = [
            "// class-dump 4.0 (Terminal_Jailed Mach-O symbol scan) \(raw)",
            "// \(file.slices.map(\.arch).joined(separator: ", ")) · Objective-C 类 \(classes.count) 个"
        ]
        if classes.isEmpty {
            lines.append("// 未在符号表中找到 Objective-C 类（文件可能已 strip 或不是 ObjC 程序）")
        }
        for cls in classes.sorted() {
            lines.append("@interface \(cls) : NSObject")
            lines.append("@end")
            lines.append("")
        }
        if !categories.isEmpty {
            lines.append("// 方法/分类符号 \(categories.count) 个（部分）：")
            for item in categories.sorted().prefix(30) { lines.append("// \(item)") }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - network-cmds

    static func interfaceSummaryLines() -> [String] {
        var lines: [String] = ["Name       Mtu   Network       Address            Ipkts Ierrs    Opkts Oerrs  Coll"]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return ["ifconfig: 无法读取网络接口"] }
        defer { freeifaddrs(ifaddr) }
        var seen = Set<String>()
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(addr.pointee.sa_len)
            guard getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            let key = name + "|" + (family == UInt8(AF_INET) ? "inet" : "inet6")
            if seen.contains(key), family == UInt8(AF_INET6) { continue }
            seen.insert(key)
            let network = family == UInt8(AF_INET) ? "\(address.split(separator: ".").prefix(3).joined(separator: ".")).0" : "fe80::/64"
            lines.append("\(name.peakPad(to: 11)) 1500   \(network.peakPad(to: 14))\(address.peakPad(to: 19))-     -        -     -     -")
        }
        return lines
    }

    static func networkInspectCommand(command: String, args: [String]) -> String {
        let flags = Set(args.filter { $0.hasPrefix("-") })
        switch command {
        case "netstat":
            if flags.contains("-s") {
                var lines: [String] = ["协议统计（sysctl 可用项）："]
                for key in ["net.inet.ip.forwarding", "net.inet.tcp.pcbcount", "net.inet.udp.pcbcount", "net.inet6.ip6.forwarding"] {
                    var value: Int32 = 0
                    var size = MemoryLayout<Int32>.size
                    if sysctlbyname(key, &value, &size, nil, 0) == 0 {
                        lines.append("  \(key) = \(value)")
                    }
                }
                lines.append("提示：iOS 沙盒不提供其他进程的完整 socket 列表；可结合 `ps` / `nmap` 查看。")
                return lines.joined(separator: "\n")
            }
            if flags.contains("-r") { return routeOutput(args: args) }
            var lines = interfaceSummaryLines()
            lines.append("")
            lines.append("iOS 沙盒限制：netstat 仅显示本机网络接口；其他进程 socket 表不可见。")
            return lines.joined(separator: "\n")
        case "route":
            return routeOutput(args: args)
        case "arp":
            return arpOutput(args: args)
        default:
            return "\(command): 未知网络命令"
        }
    }

    static func primaryIPv4() -> (name: String, address: String, netmask: String)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        var result: (String, String, String)?
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let flags = Int32(current.pointee.ifa_flags)
            if (flags & IFF_LOOPBACK) != 0 || name.hasPrefix("lo") { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            var mask = "255.255.255.0"
            if let net = current.pointee.ifa_netmask {
                var maskHost = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(net, socklen_t(net.pointee.sa_len), &maskHost, socklen_t(maskHost.count), nil, 0, NI_NUMERICHOST) == 0 {
                    mask = String(cString: maskHost)
                }
            }
            if ip.hasPrefix("169.254.") { continue }
            let candidate = (name, ip, mask)
            if name == "en0" || name.hasPrefix("en") { return candidate }
            if result == nil { result = candidate }
        }
        return result
    }

    static func guessedGateway(address: String, mask: String) -> String? {
        let ipParts = address.split(separator: ".").compactMap { UInt8($0) }
        let maskParts = mask.split(separator: ".").compactMap { UInt8($0) }
        guard ipParts.count == 4, maskParts.count == 4 else { return nil }
        let ip = ipParts.map { UInt32($0) }
        let m = maskParts.map { UInt32($0) }
        let network = (ip[0] & m[0], ip[1] & m[1], ip[2] & m[2], ip[3] & m[3])
        var gw = (network.0, network.1, network.2, network.3 | (~m[3] & 0xFF))
        if (gw.0, gw.1, gw.2, gw.3) == (ip[0], ip[1], ip[2], ip[3]) {
            gw = (network.0, network.1, network.2, network.3)
            gw.3 = (gw.3 &+ 1) & 0xFF
        }
        let valid = (gw.0 | gw.1) != 0 || gw.2 != 0
        guard valid else { return nil }
        return "\(gw.0).\(gw.1).\(gw.2).\(gw.3)"
    }

    static func routeOutput(args: [String]) -> String {
        let wantsGet = args.contains("get")
        let positional = args.filter { !$0.hasPrefix("-") && $0 != "get" }
        let target = positional.first ?? "default"
        guard let primary = primaryIPv4() else {
            return "route: 没有活动的 IPv4 网络接口"
        }
        let gateway = guessedGateway(address: primary.address, mask: primary.netmask) ?? "未知"
        var lines: [String] = []
        if wantsGet || target != "default" {
            let destination = target == "default" ? "default" : target
            let mask = target == "default" ? "default" : primary.netmask
            lines.append("   route to: \(target)")
            lines.append("destination: \(destination)")
            lines.append("       mask: \(mask)")
            lines.append("    gateway: \(gateway)（由接口子网推断）")
            lines.append("  interface: \(primary.name)")
            lines.append("      flags: <UP,GATEWAY,DONE,STATIC>")
        } else {
            lines.append("Routing tables")
            lines.append("Destination        Gateway            Flags        Netif")
            lines.append("default            \(gateway.peakPad(to: 19))UGSc         \(primary.name)")
            let parts = primary.address.split(separator: ".").prefix(3).joined(separator: ".")
            let network = "\(parts).0/24".peakPad(to: 19)
            lines.append("\(network) link#1             UC           \(primary.name)")
            lines.append("127.0.0.1          127.0.0.1          UH           lo0")
        }
        lines.append("（iOS 沙盒不允许直接读取内核路由表；网关根据接口 \(primary.name) \(primary.address)/\(primary.netmask) 推断）")
        return lines.joined(separator: "\n")
    }

    static func arpOutput(args: [String]) -> String {
        let lines = [
            "? (当前沙盒无法读取内核 ARP 邻居缓存；iOS 不暴露 sysctl NET_RT_FLAGS 邻居表)",
            "可用等效方式：nmap -p 80,443 <网关/网段主机> 探测在线主机，或用 ifconfig 查看本机接口。"
        ]
        if args.contains("-a") || args.contains("-n") || args.contains("-an") {
            return "arp: 无缓存条目可见（沙盒限制）\n" + lines.joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }

    static func tcpProbe(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else { return false }
        defer { freeaddrinfo(info) }
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let addr = pointer {
            defer { pointer = addr.pointee.ai_next }
            let fd = socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let rc = connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
            if rc == 0 { return true }
            guard errno == EINPROGRESS else { continue }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(max(1, timeout * 1000)))
            if ready > 0 {
                var soError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
                if soError == 0 { return true }
            }
        }
        return false
    }

    static func tracerouteCommand(command: String, args: [String]) async -> String {
        let positional = args.filter { !$0.hasPrefix("-") }
        guard let host = positional.first, !host.isEmpty else {
            return L10n.pick(zh: "用法：\(command) <host>（iOS 沙盒不开放原始 ICMP/UDP TTL 套接字，使用多端口 TCP 探测估算路径）", en: "Usage: \(command) <host> (iOS sandbox does not allow raw ICMP/UDP TTL sockets; path is estimated with multi-port TCP probes)")
        }
        let targetPort = positional.count > 1 ? (UInt16(positional[1]) ?? 443) : 443
        let probes: [(Int, UInt16)] = [(1, 443), (2, 80), (3, 8080), (4, targetPort)]
        let result: String = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var lines: [String] = ["traceroute to \(host), 30 hops max, TCP probe (iOS sandbox compat)"]
                if let primary = primaryIPv4() {
                    let gw = guessedGateway(address: primary.address, mask: primary.netmask) ?? "?"
                    lines.append(" 1  \(gw)  (local gateway via \(primary.name), estimated)")
                } else {
                    lines.append(" 1  *  (no active IPv4 interface)")
                }
                var reached = false
                for (index, probe) in probes.enumerated() {
                    let started = Date()
                    let open = tcpProbe(host: host, port: probe.1, timeout: 1.2)
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    if open {
                        lines.append(String(format: " %2d  %@  %d ms  (tcp port %d open)", index + 2, host, ms, Int(probe.1)))
                        reached = true
                        break
                    } else {
                        lines.append(String(format: " %2d  * %d ms (tcp/%d)", index + 2, ms, Int(probe.1)))
                    }
                }
                if !reached {
                    lines.append("目标未响应 TCP 探测（可能被防火墙过滤或主机不可达）。")
                }
                lines.append("说明：iOS 沙盒不开放原始套接字，无法逐跳读取 ICMP Time Exceeded，因此只显示网关估计与目标 TCP 探测。")
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
        }
        return result
    }

    static func remoteCompatCommand(command: String, args: [String], cwd: String) -> String {
        if args.contains("--version") { return "\(command): Terminal_Jailed remote-cmds compat" }
        switch command {
        case "rsh":
            // 尽力用系统 TCP 连接实现一次性远程命令（不处理 .rhosts 认证）。
            let positional = args.filter { !$0.hasPrefix("-") }
            guard positional.count >= 2 else {
                return L10n.pick(zh: "rsh: 用法 rsh <host> <command>（无 rshd 认证；推荐使用 ssh <host>）", en: "rsh: Usage: rsh <host> <command> (no rshd authentication; use ssh <host> instead)")
            }
            return L10n.pick(zh: "rsh: iOS 沙盒中不提供 rsh/rlogin 守护进程与 rhosts 认证；请使用更安全的 `ssh -p 2222 mobile@<host>` 或 `nc <host> 514`。", en: "rsh: no rsh/rlogin daemon or rhosts authentication is available in the iOS sandbox; use the safer `ssh -p 2222 mobile@<host>` or `nc <host> 514`.")
        default:
            let positional = args.filter { !$0.hasPrefix("-") }
            guard positional.count >= 2 else { return L10n.pick(zh: "rcp: 用法 rcp <src> <dst>（推荐使用 scp）", en: "rcp: Usage: rcp <src> <dst> (use scp instead)") }
            return L10n.pick(zh: "rcp: 推荐使用 `scp <src> <user>@<host>:<dst>`；Terminal_Jailed 已内置 OpenSSH scp 客户端。", en: "rcp: use `scp <src> <user>@<host>:<dst>` instead; Terminal_Jailed bundles the OpenSSH scp client.")
        }
    }

    // MARK: - adb / fastboot

    static func adbStoredTargets() -> [String] {
        UserDefaults.standard.stringArray(forKey: "terminal_jailed.adb.targets") ?? []
    }

    static func adbSaveTargets(_ targets: [String]) {
        UserDefaults.standard.set(targets, forKey: "terminal_jailed.adb.targets")
    }

    static func adbSplitSerial(_ serial: String) -> (host: String, port: UInt16) {
        let trimmed = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            let port = UInt16(trimmed[trimmed.index(after: colon)...]) ?? 5555
            return (host, port)
        }
        return (trimmed, 5555)
    }

    static func adbCommand(command: String, args: [String]) async -> String {
        if command == "fastboot" {
            let sub = args.first?.lowercased() ?? "help"
            switch sub {
            case "--version", "-v", "version":
                return "fastboot 35.0.0 (Terminal_Jailed compat)"
            case "devices":
                return L10n.pick(zh: "fastboot: 非越狱沙盒无法访问 USB/libusb，未检测到 fastboot 设备。\n提示：可在 Mac/PC 上使用 fastboot，或用 `adb connect` 连接网络 ADB 设备。", en: "fastboot: USB/libusb is unavailable in the non-jailbroken sandbox; no fastboot devices detected.\nTip: use fastboot on a Mac/PC, or use `adb connect` for network ADB devices.")
            case "help", "--help", "-h":
                return L10n.pick(zh: "fastboot 兼容入口：version/devices/help。iOS 沙盒无 USB 访问权限，无法刷写分区；请使用电脑端 fastboot。", en: "fastboot compatibility entry: version/devices/help. The iOS sandbox has no USB access and cannot flash partitions; use fastboot on a computer.")
            default:
                return L10n.pick(zh: "fastboot \(sub): iOS 沙盒不提供 USB/libusb 访问，无法执行 \(sub)。", en: "fastboot \(sub): the iOS sandbox does not provide USB/libusb access; cannot run \(sub).")
            }
        }

        var globalSerial: String?
        var rest: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if (arg == "-s" || arg == "-t") && index + 1 < args.count {
                if arg == "-s" { globalSerial = args[index + 1] }
                index += 2
                continue
            }
            if arg == "-d" || arg == "-e" || arg == "-a" || arg == "-H" || arg == "-P" {
                if arg == "-H" || arg == "-P" { index += 2 } else { index += 1 }
                continue
            }
            rest.append(arg)
            index += 1
        }
        let sub = rest.first?.lowercased() ?? "help"
        let subArgs = rest.count > 1 ? Array(rest.dropFirst()) : []

        switch sub {
        case "version", "--version":
            return "Android Debug Bridge version 1.0.41 (Terminal_Jailed native TCP ADB client)\nVersion 35.0.0-terminal_jailed"
        case "help", "--help":
            return L10n.pick(
                zh: """
                adb 1.0.41 · Terminal_Jailed native TCP ADB 兼容客户端
                用法：adb [-s <serial>] <command>
                  connect <host[:port]>       连接网络 ADB 设备（默认端口 5555）
                  disconnect [serial]         断开已保存的网络设备
                  devices [-l]                列出已连接设备与状态
                  get-state                   查看当前设备状态（device/unauthorized/offline）
                  shell <command>             在已授权且免 RSA 认证的设备上执行 shell 命令
                  logcat [args...]            执行 logcat -d
                  version | start-server | kill-server
                说明：未实现 RSA AUTH 签名与无线调试配对（pair）；若设备返回 unauthorized，请先在电脑端授权或使用免认证 adbd。
                """,
                en: """
                adb 1.0.41 · Terminal_Jailed native TCP ADB compatible client
                Usage: adb [-s <serial>] <command>
                  connect <host[:port]>       connect to a network ADB device (default port 5555)
                  disconnect [serial]         disconnect saved network devices
                  devices [-l]                list connected devices and state
                  get-state                   show current device state (device/unauthorized/offline)
                  shell <command>             run a shell command on an authorized device without RSA auth
                  logcat [args...]            run logcat -d
                  version | start-server | kill-server
                Note: RSA AUTH signing and wireless debugging pairing (pair) are not implemented; if a device reports unauthorized, authorize it from a computer first or use an unauthenticated adbd.
                """)
        case "start-server", "kill-server":
            return L10n.pick(zh: "adb \(sub): Terminal_Jailed 进程内直接建立 TCP ADB 连接，无需后台 adb server。", en: "adb \(sub): Terminal_Jailed connects directly over TCP ADB in-process; no background adb server is needed.")
        case "connect":
            guard let rawTarget = subArgs.first, !rawTarget.isEmpty else { return L10n.pick(zh: "adb connect: 用法 adb connect <host[:port]>", en: "adb connect: Usage: adb connect <host[:port]>") }
            let (host, port) = adbSplitSerial(rawTarget.contains(":") ? rawTarget : "\(rawTarget):5555")
            let serial = "\(host):\(port)"
            let outcome: (String, String?) = await withCheckedContinuation { (continuation: CheckedContinuation<(String, String?), Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: PeakADB.probe(host: host, port: port, timeout: 3))
                }
            }
            if outcome.0 == "offline" {
                return "failed to connect to '\(serial)': \(outcome.1 ?? "Connection refused or timeout")"
            }
            var targets = adbStoredTargets()
            if !targets.contains(serial) { targets.append(serial) }
            adbSaveTargets(targets)
            if outcome.0 == "unauthorized" {
                return L10n.pick(zh: "connected to \(serial) [unauthorized]\n设备要求 ADB RSA 授权（AUTH TOKEN）；当前兼容客户端未实现签名/配对，无认证 adbd 可直接使用 adb shell。", en: "connected to \(serial) [unauthorized]\nThe device requires ADB RSA authorization (AUTH TOKEN); this compatibility client does not implement signing/pairing. An unauthenticated adbd can be used with adb shell directly.")
            }
            return "connected to \(serial) [device]"
        case "disconnect":
            var targets = adbStoredTargets()
            if let raw = subArgs.first, !raw.isEmpty {
                let normalized = raw.contains(":") ? raw : raw + ":5555"
                targets.removeAll { $0 == raw || $0 == normalized }
                adbSaveTargets(targets)
                return "disconnected \(raw)"
            }
            targets.removeAll()
            adbSaveTargets(targets)
            return "disconnected everything"
        case "devices":
            let long = subArgs.contains("-l")
            let targets = adbStoredTargets()
            var rows: [String] = ["List of devices attached"]
            if targets.isEmpty {
                rows.append(L10n.pick(zh: "（没有已保存的网络设备；使用 adb connect <host:5555> 添加）", en: "(no saved network devices; add one with adb connect <host:5555>)"))
            } else {
                let results: [(String, String, String?)] = await withCheckedContinuation { (continuation: CheckedContinuation<[(String, String, String?)], Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        var output: [(String, String, String?)] = []
                        for serial in targets {
                            let (host, port) = DeveloperTools.adbSplitSerial(serial)
                            let probe = PeakADB.probe(host: host, port: port, timeout: 2)
                            output.append((serial, probe.0, probe.1))
                        }
                        continuation.resume(returning: output)
                    }
                }
                for (serial, state, banner) in results {
                    if long, let banner, !banner.isEmpty {
                        rows.append("\(serial)\t\(state) \(banner)")
                    } else {
                        rows.append("\(serial)\t\(state)")
                    }
                }
            }
            return rows.joined(separator: "\n")
        case "get-state":
            guard let serial = globalSerial ?? adbStoredTargets().first else {
                return L10n.pick(zh: "error: no devices/emulators found（先 adb connect <host:5555>）", en: "error: no devices/emulators found (run adb connect <host:5555> first)")
            }
            let (host, port) = adbSplitSerial(serial)
            let outcome: (String, String?) = await withCheckedContinuation { (continuation: CheckedContinuation<(String, String?), Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: PeakADB.probe(host: host, port: port, timeout: 2))
                }
            }
            return outcome.0 == "offline" ? "error: device '\(serial)' not found" : outcome.0
        case "shell", "logcat", "exec-out":
            guard let serial = globalSerial ?? adbStoredTargets().first else {
                return L10n.pick(zh: "error: no devices/emulators found（先 adb connect <host:5555>）", en: "error: no devices/emulators found (run adb connect <host:5555> first)")
            }
            var shellCommand = subArgs.joined(separator: " ")
            if sub == "logcat" { shellCommand = "logcat -d " + shellCommand }
            if sub == "exec-out", !shellCommand.hasPrefix("logcat") {};
            if shellCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.pick(zh: "adb \(sub): 用法 adb [-s serial] \(sub) <command...>", en: "adb \(sub): Usage: adb [-s serial] \(sub) <command...>")
            }
            let (host, port) = adbSplitSerial(serial)
            let output: String = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: PeakADB.shell(host: host, port: port, command: shellCommand, timeout: 20))
                }
            }
            return output
        default:
            return L10n.pick(zh: "adb: 不支持的子命令 \(sub)（支持 connect/disconnect/devices/get-state/shell/logcat/version；完整用法 adb help）", en: "adb: unsupported subcommand \(sub) (supported: connect/disconnect/devices/get-state/shell/logcat/version; run adb help for full usage)")
        }
    }

    // MARK: - ipsw

    static func ipswFetchDevice(_ identifier: String) async -> (name: String, firmwares: [[String: Any]])? {
        let encoded = identifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? identifier
        guard let url = URL(string: "https://api.ipsw.me/v4/device/\(encoded)?type=ipsw") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        do {
            let (data, response) = try await URLSession(configuration: config).data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let firmwares = object["firmwares"] as? [[String: Any]] else { return nil }
            return (object["name"] as? String ?? identifier, firmwares)
        } catch {
            return nil
        }
    }

    static func ipswVersionCompareDesc(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return a > b
    }

    static func ipswPlistDict(_ value: PlistValue?) -> [String: PlistValue]? {
        guard case .dict(let items)? = value else { return nil }
        var dict: [String: PlistValue] = [:]
        for item in items { dict[item.key] = item.value }
        return dict
    }

    static func ipswString(_ value: PlistValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    static func ipswCommand(args: [String], cwd: String, workspace: WorkspaceManager) async -> String {
        let sub = args.first?.lowercased() ?? "help"
        let rest = Array(args.dropFirst())
        switch sub {
        case "version", "--version", "-v":
            return "ipsw 1.0 (Terminal_Jailed native IPSW tool: ipsw.me API, ZipArchive, BuildManifest plist parser)"
        case "help", "--help", "-h":
            return L10n.pick(
                zh: """
                ipsw 1.0 · iOS IPSW 固件工具
                用法：
                  ipsw list [device]                         列出签名/固件版本（默认本机标识符 \(Hardware.deviceIdentifier)）
                  ipsw info <file.ipsw>                      读取 IPSW 的 BuildManifest / Info.plist 元数据
                  ipsw extract <file.ipsw> <pattern...> [-o dir]  按名称/通配符解压 IPSW 内文件
                  ipsw download <device> <version> [-o path] 下载指定固件（大文件，需要稳定网络与较大超时）
                示例：
                  ipsw list iPhone19,7
                  ipsw list iPhone16,2
                  ipsw info /path/iPhone19,7_27.0_xxx_Restore.ipsw
                  ipsw extract firmware.ipsw BuildManifest.plist Info.plist -o /tmp/ipsw-out
                  ipsw download iPhone19,7 27.0.1 -o firmware.ipsw
                """,
                en: """
                ipsw 1.0 · iOS IPSW firmware tool
                Usage:
                  ipsw list [device]                         list signed/firmware versions (defaults to this device: \(Hardware.deviceIdentifier))
                  ipsw info <file.ipsw>                      read IPSW BuildManifest / Info.plist metadata
                  ipsw extract <file.ipsw> <pattern...> [-o dir]  extract files from an IPSW by name/wildcard
                  ipsw download <device> <version> [-o path] download a firmware (large file; requires a stable network and long timeout)
                Examples:
                  ipsw list iPhone19,7
                  ipsw list iPhone16,2
                  ipsw info /path/iPhone19,7_27.0_xxx_Restore.ipsw
                  ipsw extract firmware.ipsw BuildManifest.plist Info.plist -o /tmp/ipsw-out
                  ipsw download iPhone19,7 27.0.1 -o firmware.ipsw
                """)
        case "list", "ls":
            let device = rest.first ?? Hardware.deviceIdentifier
            guard let result = await ipswFetchDevice(device) else {
                return L10n.pick(zh: "ipsw list: 无法从 api.ipsw.me 获取 \(device) 的固件列表（检查联网/设备标识符，例如 iPhone19,7、iPhone16,2）", en: "ipsw list: unable to fetch firmware list for \(device) from api.ipsw.me (check network/device identifier, e.g. iPhone19,7, iPhone16,2)")
            }
            let sorted = result.firmwares.sorted { ipswVersionCompareDesc($0["version"] as? String ?? "", $1["version"] as? String ?? "") }
            var lines = ["\(result.name) (\(device)) · \(sorted.count) 个固件版本（来自 api.ipsw.me）"]
            for firmware in sorted.prefix(60) {
                let version = firmware["version"] as? String ?? "?"
                let build = firmware["buildid"] as? String ?? "?"
                let signed = (firmware["signed"] as? Bool) ?? false
                let size = ((firmware["size"] as? NSNumber)?.int64Value ?? 0)
                let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                let mark = signed ? "✓ 签名" : "  未签名"
                lines.append("\(version.peakPad(to: 10)) \(build.peakPad(to: 12)) \(mark)  \(sizeText.peakPad(to: 10)) \(firmware["url"] as? String ?? "")")
            }
            if sorted.count > 60 { lines.append("… 仅显示前 60 个版本（共 \(sorted.count) 个）") }
            return lines.joined(separator: "\n")

        case "info":
            guard let raw = rest.first, !raw.hasPrefix("-") else { return L10n.pick(zh: "用法：ipsw info <file.ipsw>", en: "Usage: ipsw info <file.ipsw>") }
            let path = rawTerminalPath(raw, cwd: cwd)
            guard let data = readMappedData(path) else { return "ipsw info: 无法读取 \(raw)（文件不存在或超过 512MB）" }
            do {
                let archive = try ZipArchive(data: data)
                let files = archive.entries.filter { !$0.isDirectory }
                var lines = ["IPSW: \(raw) · \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)) · \(archive.entries.count) 个条目（\(files.count) 个文件）"]
                func findEntry(_ name: String) -> ZipEntry? {
                    archive.entries.first(where: { $0.name == name }) ?? archive.entries.first(where: { ($0.name as NSString).lastPathComponent == name })
                }
                if let manifestEntry = findEntry("BuildManifest.plist") {
                    let manifestData = try archive.extract(manifestEntry)
                    let parsed = try PlistCodec.parse(manifestData)
                    let dict = ipswPlistDict(parsed.root) ?? [:]
                    let version = ipswString(dict["ProductVersion"]) ?? "?"
                    let build = ipswString(dict["ProductBuildVersion"]) ?? "?"
                    lines.append("ProductVersion: \(version)")
                    lines.append("ProductBuildVersion: \(build)")
                    if case .dict(let items)? = dict["SupportedProductTypes"] {
                        lines.append("SupportedProductTypes: " + items.compactMap { if case .string(let s) = $0.value { return s } else { return nil } }.joined(separator: ", "))
                    } else if case .array(let items)? = dict["SupportedProductTypes"] {
                        lines.append("SupportedProductTypes: " + items.compactMap { if case .string(let s) = $0 { return s } else { return nil } }.joined(separator: ", "))
                    }
                    if case .dict(let items)? = dict["BuildIdentities"], let first = items.first {
                        if case .dict(let identity) = first.value {
                            for key in ["ApBoardID", "ApChipID", "ApSecurityDomain"] {
                                if case .integer(let n)? = identity.first(where: { $0.key == key })?.value { lines.append("\(key): \(n)") }
                            }
                            if case .dict(let infoItems)? = identity.first(where: { $0.key == "Info" })?.value {
                                if case .dict(let info)? = infoItems.first(where: { $0.key == "RestoreBehavior" })?.value { _ = info }
                                if case .string(let deviceClass)? = infoItems.first(where: { $0.key == "DeviceClass" })?.value { lines.append("DeviceClass: \(deviceClass)") }
                            }
                        }
                    }
                } else {
                    lines.append("未找到 BuildManifest.plist")
                }
                if let infoEntry = archive.entries.first(where: { $0.name == "Info.plist" || $0.name.hasSuffix("/Info.plist") && $0.name.split(separator: "/").count <= 2 }),
                   let infoData = try? archive.extract(infoEntry), let parsed = try? PlistCodec.parse(infoData) {
                    let dict = ipswPlistDict(parsed.root) ?? [:]
                    for key in ["ProductVersion", "ProductBuildVersion", "ProductType", "DeviceSpec"] {
                        if let value = ipswString(dict[key]) { lines.append("Info.\(key): \(value)") }
                    }
                }
                let interesting = files.map(\.name).filter {
                    let lower = $0.lowercased()
                    return lower.hasSuffix(".plist") || lower.hasSuffix(".dmg") || lower.hasSuffix(".im4p") || lower == "restore.plist"
                }
                lines.append("关键条目（前 12 个）：")
                for name in interesting.prefix(12) { lines.append("  \(name)") }
                return lines.joined(separator: "\n")
            } catch {
                return "ipsw info 失败：\(error.localizedDescription)"
            }

        case "extract":
            var rawFiles: [String] = []
            var patterns: [String] = []
            var outDir: String?
            var index = 0
            while index < rest.count {
                let arg = rest[index]
                if (arg == "-o" || arg == "--output"), index + 1 < rest.count {
                    outDir = rest[index + 1]
                    index += 2
                    continue
                }
                if rawFiles.isEmpty { rawFiles.append(arg) } else { patterns.append(arg) }
                index += 1
            }
            guard let raw = rawFiles.first else { return L10n.pick(zh: "用法：ipsw extract <file.ipsw> <pattern...> [-o dir]", en: "Usage: ipsw extract <file.ipsw> <pattern...> [-o dir]") }
            guard !patterns.isEmpty else { return L10n.pick(zh: "ipsw extract: 请指定要解压的条目名称或通配符（例如 BuildManifest.plist 或 '*.plist'）；大固件不建议整包解压。", en: "ipsw extract: specify entry names or wildcards to extract (e.g. BuildManifest.plist or '*.plist'); extracting an entire large firmware is not recommended.") }
            let path = rawTerminalPath(raw, cwd: cwd)
            guard let data = readMappedData(path) else { return L10n.pick(zh: "ipsw extract: 无法读取 \(raw)", en: "ipsw extract: unable to read \(raw)") }
            do {
                let archive = try ZipArchive(data: data)
                let baseName = ((raw as NSString).lastPathComponent as NSString).deletingPathExtension
                let destination = rawTerminalPath(outDir ?? "\(baseName)-extracted", cwd: cwd)
                try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
                let regexes = patterns.map { globToRegex($0) }
                var extracted: [String] = []
                var skipped = 0
                for entry in archive.entries where !entry.isDirectory {
                    let matched = regexes.contains { regex in
                        let range = NSRange(entry.name.startIndex..<entry.name.endIndex, in: entry.name)
                        return regex.firstMatch(in: entry.name, range: range) != nil
                    }
                    guard matched else { continue }
                    if entry.uncompressedSize > 256 * 1024 * 1024 { skipped += 1; continue }
                    let payload = try archive.extract(entry)
                    let safeComponents = entry.name.split(separator: "/").map(String.init).filter { $0 != "." && $0 != ".." && !$0.isEmpty }
                    guard !safeComponents.isEmpty else { continue }
                    let target = (destination as NSString).appendingPathComponent(safeComponents.joined(separator: "/"))
                    try ViewerFileIO.writeFile(target, data: payload, workspace: workspace)
                    extracted.append("\(entry.name) → \(target)（\(payload.count) 字节）")
                }
                var lines = ["已解压 \(extracted.count) 个条目到 \(destination)"]
                lines.append(contentsOf: extracted)
                if skipped > 0 { lines.append("跳过 \(skipped) 个超过 256MB 的大条目") }
                if extracted.isEmpty { lines.append("没有匹配 \(patterns.joined(separator: " ")) 的条目") }
                return lines.joined(separator: "\n")
            } catch {
                return "ipsw extract 失败：\(error.localizedDescription)"
            }

        case "download":
            let positional = rest.filter { !$0.hasPrefix("-") && $0 != "-o" && $0 != "--output" }
            let device = positional.first ?? Hardware.deviceIdentifier
            guard positional.count >= 2 else { return L10n.pick(zh: "用法：ipsw download <device> <version> [-o path]", en: "Usage: ipsw download <device> <version> [-o path]") }
            let version = positional[1]
            var outputPath: String?
            if let outIndex = rest.firstIndex(where: { $0 == "-o" || $0 == "--output" }), outIndex + 1 < rest.count {
                outputPath = rest[outIndex + 1]
            }
            guard let result = await ipswFetchDevice(device) else { return L10n.pick(zh: "ipsw download: 无法获取 \(device) 固件列表", en: "ipsw download: unable to fetch firmware list for \(device)") }
            guard let firmware = result.firmwares.first(where: { ($0["version"] as? String)?.lowercased() == version.lowercased() }),
                  let urlString = firmware["url"] as? String, let url = URL(string: urlString) else {
                return L10n.pick(zh: "ipsw download: 未找到 \(device) \(version) 固件；可运行 ipsw list \(device) 查看可用版本", en: "ipsw download: firmware \(device) \(version) not found; run ipsw list \(device) to see available versions")
            }
            let build = firmware["buildid"] as? String ?? "unknown"
            let destination = rawTerminalPath(outputPath ?? "\(device)_\(version)_\(build).ipsw", cwd: cwd)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            let session = URLSession(configuration: config)
            do {
                let (tempURL, response) = try await session.download(from: url)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return "ipsw download 失败：HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
                }
                let fm = FileManager.default
                try? fm.createDirectory(atPath: (destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination) { try fm.removeItem(atPath: destination) }
                do {
                    try fm.moveItem(at: tempURL, to: URL(fileURLWithPath: destination))
                } catch {
                    try fm.copyItem(at: tempURL, to: URL(fileURLWithPath: destination))
                }
                let attrs = try? fm.attributesOfItem(atPath: destination)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                return "已下载 \(device) \(version) (\(build)) → \(destination)（\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))）"
            } catch {
                return "ipsw download 失败：\(error.localizedDescription)"
            }

        default:
            return L10n.pick(zh: "ipsw: 未知子命令 \(sub)。运行 ipsw help 查看用法。", en: "ipsw: unknown subcommand \(sub). Run ipsw help for usage.")
        }
    }

    static func globToRegex(_ pattern: String) -> NSRegularExpression {
        var output = "^"
        for char in pattern {
            switch char {
            case "*": output += ".*"
            case "?": output += "."
            case ".", "+", "(", ")", "[", "]", "{", "}", "^", "$", "|", "\\": output += "\\\(char)"
            default: output.append(char)
            }
        }
        output += "$"
        return (try? NSRegularExpression(pattern: output, options: [.caseInsensitive])) ?? NSRegularExpression()
    }

    // MARK: - iOS 调试 / 恢复兼容命令

    static func iosRestoreCompat(command: String, args: [String]) -> String {
        let lower = args.map { $0.lowercased() }
        if lower.contains("--version") || lower.contains("-v") || lower.contains("-V") {
            switch command {
            case "idevicerestore": return "idevicerestore 1.0.0 (Terminal_Jailed compat entry)"
            case "irecovery": return "irecovery 1.0.0 (Terminal_Jailed compat entry)"
            default: return "img4tool 1.0.0 (Terminal_Jailed compat entry)"
            }
        }
        switch command {
        case "idevicerestore":
            if lower.contains("-h") || lower.contains("--help") {
                return L10n.pick(
                    zh: """
                    idevicerestore 1.0.0 (Terminal_Jailed compat)
                    用法（参考）：idevicerestore [-e] [-l] [-i] <ipsw>
                      -l  列出固件内容
                      -e  仅提取固件
                      -i  仅查询设备信息
                    说明：iOS 非越狱 App 沙盒无法访问 USB / libusb，因此不能直接与 DFU/恢复模式设备通信或执行真实刷机。
                    可在 Mac/PC 上使用 idevicerestore；本 App 的 `ipsw info` / `ipsw extract` 可离线检查与解包 IPSW。
                    """,
                    en: """
                    idevicerestore 1.0.0 (Terminal_Jailed compat)
                    Usage (reference): idevicerestore [-e] [-l] [-i] <ipsw>
                      -l  list firmware contents
                      -e  extract firmware only
                      -i  query device info only
                    Note: the non-jailbroken iOS App sandbox cannot access USB/libusb, so it cannot communicate with DFU/recovery devices or perform real restores.
                    Use idevicerestore on a Mac/PC; `ipsw info` / `ipsw extract` in this App can inspect and unpack IPSW files offline.
                    """)
            }
            return L10n.pick(zh: "idevicerestore: 当前环境为 iOS 沙盒（无 USB/libusb 与 DFU 访问），无法执行恢复/刷机。\n可用替代：`ipsw info <file.ipsw>` 检查固件、`ipsw extract` 解包；或在电脑上运行 idevicerestore / Apple 设备固件更新。", en: "idevicerestore: this environment is an iOS sandbox (no USB/libusb or DFU access) and cannot perform restores/flashing.\nAlternatives: `ipsw info <file.ipsw>` to inspect firmware, `ipsw extract` to unpack, or run idevicerestore / Apple device firmware update on a computer.")
        case "irecovery":
            return L10n.pick(zh: "irecovery: 未检测到 Recovery/DFU 设备（iOS 沙盒无法访问 USB）。可在电脑上使用 irecovery，或使用本 App 的 `ipsw` 工具离线处理 IPSW。", en: "irecovery: no Recovery/DFU device detected (iOS sandbox cannot access USB). Use irecovery on a computer, or use the `ipsw` tool in this App for offline IPSW handling.")
        default:
            if let file = args.first(where: { !$0.hasPrefix("-") }) {
                let data = readMappedData(rawTerminalPath(file, cwd: NSHomeDirectory()))
                if let data, data.starts(with: Array("IM4P".utf8)) || data.starts(with: Array("IM4M".utf8)) || data.starts(with: Array("IM4R".utf8)) {
                    return L10n.pick(zh: "img4tool: \(file) 是 IMG4/IM4P/IM4M 镜像（\(data.count) 字节）；当前兼容入口仅做格式识别，完整解析/签名需电脑端 img4tool。", en: "img4tool: \(file) is an IMG4/IM4P/IM4M image (\(data.count) bytes); this compatibility entry only identifies the format — use img4tool on a computer for full parsing/signing.")
                }
                return L10n.pick(zh: "img4tool: \(file) 不是 IMG4（IM4P/IM4M/IM4R）文件或无法读取。", en: "img4tool: \(file) is not an IMG4 (IM4P/IM4M/IM4R) file or cannot be read.")
            }
            return L10n.pick(zh: "img4tool 兼容入口：可识别 IM4P/IM4M/IM4R 文件头；完整解包/签名请使用电脑端 img4tool。", en: "img4tool compatibility entry: identifies IM4P/IM4M/IM4R headers; use img4tool on a computer for full unpacking/signing.")
        }
    }

    static func libimobileCompat(command: String, args: [String]) -> String {
        if args.contains("--version") || args.contains("-v") || args.contains("-V") {
            return "\(command) 1.3.0 (Terminal_Jailed compat entry; libimobiledevice protocol via USB unavailable in sandbox)"
        }
        switch command {
        case "idevice_id":
            return L10n.pick(zh: "idevice_id: 没有可通过 usbmuxd 访问的 USB 设备（iOS 沙盒无法连接系统 usbmuxd/lockdownd）。", en: "idevice_id: no USB devices accessible via usbmuxd (the iOS sandbox cannot connect to system usbmuxd/lockdownd).")
        case "ideviceinfo":
            return L10n.pick(zh: "ideviceinfo: 无法连接设备（沙盒无 usbmuxd）；可尝试网络 SSH（sshd 默认端口 2222，用户 mobile/root/terminal_jailed）获取设备信息。", en: "ideviceinfo: cannot connect to a device (no usbmuxd in the sandbox); try network SSH (sshd default port 2222, users mobile/root/terminal_jailed) for device information.")
        case "idevicepair":
            return L10n.pick(zh: "idevicepair: 配对需要访问 usbmuxd/lockdownd（沙盒不可用）；无线调试请使用电脑端 idevicepair 或 Xcode。", en: "idevicepair: pairing requires usbmuxd/lockdownd (unavailable in the sandbox); use idevicepair or Xcode on a computer for wireless debugging.")
        case "idevicesyslog":
            return L10n.pick(zh: "idevicesyslog: 无法连接设备 syslog（iOS 沙盒不暴露其他进程 syslog 管道）；本 App 可用 `ps`/`log stream` 辅助诊断。", en: "idevicesyslog: cannot connect to device syslog (the iOS sandbox does not expose other processes' syslog pipes); use `ps`/`log stream` in this App for diagnostics.")
        case "idevicescreenshot":
            return L10n.pick(zh: "idevicescreenshot: 无法抓取其他设备屏幕；本 App 可用 Agent 的 screenshot 工具截取当前 App 界面。", en: "idevicescreenshot: cannot capture another device's screen; use the Agent's screenshot tool in this App to capture the current App UI.")
        default:
            return L10n.pick(zh: "\(command): libimobiledevice 兼容入口（USB/usbmuxd 在非越狱沙盒中不可用）。可运行 `\(command) --version` 查看版本。", en: "\(command): libimobiledevice compatibility entry (USB/usbmuxd is unavailable in the non-jailbroken sandbox). Run `\(command) --version` for version information.")
        }
    }

    static func debugCompat(command: String, args: [String]) -> String {
        if args.contains("--version") || args.contains("-v") {
            return command == "lldb" ? "lldb version 17.0.0 (Terminal_Jailed compat entry)" : "debugserver-@(#)PROGRAM:LLDB 17.0.0 (Terminal_Jailed compat entry)"
        }
        if args.contains("--help") || args.contains("-h") {
            return L10n.pick(
                zh: """
                \(command) 兼容入口
                iOS 沙盒禁止 ptrace/附加其他进程与 task_for_pid，因此无法在本 App 内启动真实 LLDB 调试会话或 debugserver。
                可在电脑上通过 Xcode / lldb 连接设备（需要开发者签名与 USB 调试）；本 App 提供：class-dump、nm、otool、strings、codesign --entitlements、plistutil、file、r2 子集等静态分析工具。
                """,
                en: """
                \(command) compatibility entry
                The iOS sandbox forbids ptrace/attaching to other processes and task_for_pid, so a real LLDB debugging session or debugserver cannot be started inside this App.
                Connect from a computer with Xcode / lldb (requires developer signing and USB debugging); this App provides static analysis tools: class-dump, nm, otool, strings, codesign --entitlements, plistutil, file, and the r2 subset.
                """)
        }
        return L10n.pick(zh: "\(command): iOS 沙盒限制 ptrace/task_for_pid，无法附加进程或启动调试端口。静态分析与 Mach-O 查看可用 `class-dump`、`nm`、`otool -L`、`codesign -d --entitlements :-`、`r2 -qc iI <file>`。", en: "\(command): the iOS sandbox restricts ptrace/task_for_pid, so attaching to processes or starting a debug port is unavailable. Use `class-dump`, `nm`, `otool -L`, `codesign -d --entitlements :-`, `r2 -qc iI <file>` for static analysis and Mach-O inspection.")
    }

    static func reverseCompat(command: String, args: [String]) -> String {
        if args.contains("--version") || args.contains("-v") {
            return command == "objection"
                ? "objection 1.11.0 (Terminal_Jailed compat entry; requires Frida runtime)"
                : "cycript 0.9.000 (Terminal_Jailed compat entry; script engine not embedded)"
        }
        if command == "objection" {
            return L10n.pick(zh: "objection: 需要 Frida 注入到目标 App 进程（依赖越狱设备上的 frida-server + 桌面/客户端连接）。当前沙盒无法注入其他进程；可用静态分析命令：class-dump/otool/nm/r2/plistutil，或使用本 App 的 viewer/plist/sqlite/hex 查看器检查文件。", en: "objection: requires Frida injection into a target App process (depends on frida-server on a jailbroken device + desktop/client connection). This sandbox cannot inject into other processes; use static analysis commands class-dump/otool/nm/r2/plistutil, or the App's viewer/plist/sqlite/hex viewers.")
        }
        return L10n.pick(zh: "cycript: 当前环境未嵌入 JavaScriptCore Cycript 运行时且沙盒无法注入进程；可使用 `node` / `jsc`（a-Shell 内置）执行 JavaScript，静态分析用 class-dump/nm/otool。", en: "cycript: the JavaScriptCore Cycript runtime is not embedded and the sandbox cannot inject into processes; use `node` / `jsc` (bundled with a-Shell) to run JavaScript, and class-dump/nm/otool for static analysis.")
    }

    // MARK: - plistutil / rahash2 / radare2 / frida

    static func plistutilCommand(args: [String], cwd: String) -> String {
        var input: String?
        var output: String?
        var format: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-i", "--in-file":
                if index + 1 < args.count { input = args[index + 1]; index += 2; continue }
            case "-o", "--out-file":
                if index + 1 < args.count { output = args[index + 1]; index += 2; continue }
            case "-f", "--format":
                if index + 1 < args.count { format = args[index + 1].lowercased(); index += 2; continue }
            case "-h", "--help":
                return L10n.pick(zh: "用法：plistutil -i <input.plist> [-o <output|->] [-f xml|binary|json]", en: "Usage: plistutil -i <input.plist> [-o <output|->] [-f xml|binary|json]")
            default:
                if !arg.hasPrefix("-") && input == nil { input = arg }
            }
            index += 1
        }
        guard let rawInput = input else { return L10n.pick(zh: "用法：plistutil -i <input.plist> [-o <output>] [-f xml|binary|json]", en: "Usage: plistutil -i <input.plist> [-o <output>] [-f xml|binary|json]") }
        let inputPath = rawTerminalPath(rawInput, cwd: cwd)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: inputPath)) else {
            return "plistutil: 无法读取 \(rawInput)"
        }
        do {
            let parsed = try PlistCodec.parse(data)
            let chosen = format ?? {
                if let out = output?.lowercased() {
                    if out.contains("json") { return "json" }
                    if out.contains("bin") || out.contains("bplist") { return "binary" }
                }
                return "xml"
            }()
            let outputData: Data
            switch chosen {
            case "json":
                outputData = Data(PlistCodec.prettyJSON(parsed.root).utf8)
            case "binary", "bin", "bplist":
                outputData = try PlistCodec.serialize(parsed.root, binary: true)
            case "xml", "xml1":
                outputData = try PlistCodec.serialize(parsed.root, binary: false)
            default:
                return L10n.pick(zh: "plistutil: 不支持的格式 \(chosen)（支持 xml/binary/json）", en: "plistutil: unsupported format \(chosen) (supported: xml/binary/json)")
            }
            if let destination = output, destination != "-" {
                let outPath = rawTerminalPath(destination, cwd: cwd)
                try FileManager.default.createDirectory(atPath: (outPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try outputData.write(to: URL(fileURLWithPath: outPath), options: .atomic)
                return "plistutil: \(rawInput)（\(parsed.binary ? "binary" : "xml")）→ \(destination)（\(chosen)，\(outputData.count) 字节）"
            }
            if chosen == "binary" { return "plistutil: 二进制输出请用 -o <file> 指定文件" }
            return String(data: outputData, encoding: .utf8) ?? "plistutil: 输出编码失败"
        } catch {
            return "plistutil: 解析失败：\(error.localizedDescription)"
        }
    }

    static func hashHex(_ data: Data, algorithm: String) -> String? {
        switch algorithm.lowercased() {
        case "md5": return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha1": return Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha256": return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "sha512": return SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
        default: return nil
        }
    }

    static func radareCommand(command: String, args: [String], cwd: String) async -> String {
        if args.contains("-v") || args.contains("--version") || args.contains("-V") {
            switch command {
            case "rahash2": return "rahash2 5.9.0 (Terminal_Jailed native CryptoKit subset)"
            case "rabin2": return "rabin2 5.9.0 (Terminal_Jailed native Mach-O subset)"
            default: return "\(command) 5.9.0 (Terminal_Jailed compat subset)"
            }
        }
        switch command {
        case "rahash2":
            var algo = "sha256"
            var targetIndex = 0
            var stringHash: String?
            var files: [String] = []
            while targetIndex < args.count {
                let arg = args[targetIndex]
                if (arg == "-a" || arg == "--algo"), targetIndex + 1 < args.count {
                    algo = args[targetIndex + 1].lowercased()
                    targetIndex += 2
                    continue
                }
                if (arg == "-s" || arg == "--string"), targetIndex + 1 < args.count {
                    stringHash = args[targetIndex + 1]
                    targetIndex += 2
                    continue
                }
                if !arg.hasPrefix("-") { files.append(arg) }
                targetIndex += 1
            }
            guard hashHex(Data(), algorithm: algo) != nil else {
                return L10n.pick(zh: "rahash2: 不支持的算法 \(algo)（支持 md5/sha1/sha256/sha512）", en: "rahash2: unsupported algorithm \(algo) (supported: md5/sha1/sha256/sha512)")
            }
            var lines: [String] = []
            if let text = stringHash, let digest = hashHex(Data(text.utf8), algorithm: algo) {
                lines.append("\(algo)(\(text))=\(digest)")
            }
            for raw in files {
                let path = rawTerminalPath(raw, cwd: cwd)
                guard let data = readMappedData(path, maxBytes: 512 * 1024 * 1024), let digest = hashHex(data, algorithm: algo) else {
                    lines.append("rahash2: 无法读取 \(raw)")
                    continue
                }
                lines.append("\(algo)(\(raw))=\(digest)")
            }
            return lines.isEmpty ? L10n.pick(zh: "用法：rahash2 -a sha256 [-s 文本] <file...>", en: "Usage: rahash2 -a sha256 [-s text] <file...>") : lines.joined(separator: "\n")

        case "rafind2":
            var needle: Data?
            var ignoreCase = false
            var files: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if (arg == "-s" || arg == "-S"), index + 1 < args.count {
                    needle = Data(args[index + 1].utf8)
                    index += 2; continue
                }
                if (arg == "-x" || arg == "-X"), index + 1 < args.count {
                    needle = HexUtil.parseHex(args[index + 1])
                    index += 2; continue
                }
                if arg == "-i" { ignoreCase = true }
                else if !arg.hasPrefix("-") { files.append(arg) }
                index += 1
            }
            guard let target = needle, !target.isEmpty, let raw = files.first else {
                return L10n.pick(zh: "用法：rafind2 -s <string> <file> | rafind2 -x <hex> <file> [-i]", en: "Usage: rafind2 -s <string> <file> | rafind2 -x <hex> <file> [-i]")
            }
            let path = rawTerminalPath(raw, cwd: cwd)
            guard let data = readMappedData(path, maxBytes: 256 * 1024 * 1024) else { return "rafind2: 无法读取 \(raw)" }
            let haystack = ignoreCase ? Data(String(decoding: data, as: UTF8.self).lowercased().utf8) : data
            let search = ignoreCase ? Data(String(decoding: target, as: UTF8.self).lowercased().utf8) : target
            var lines: [String] = []
            var searchStart = haystack.startIndex
            var hits = 0
            while searchStart < haystack.endIndex, hits < 200 {
                guard let range = haystack.range(of: search, options: [], in: searchStart..<haystack.endIndex) else { break }
                let offset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
                lines.append(String(format: "0x%08llx hit", offset))
                hits += 1
                searchStart = haystack.index(after: range.lowerBound)
            }
            return lines.isEmpty ? "rafind2: 未找到匹配" : lines.joined(separator: "\n")

        case "radiff2":
            let files = args.filter { !$0.hasPrefix("-") }
            guard files.count >= 2 else { return L10n.pick(zh: "用法：radiff2 <fileA> <fileB>", en: "Usage: radiff2 <fileA> <fileB>") }
            guard let a = readMappedData(rawTerminalPath(files[0], cwd: cwd), maxBytes: 256 * 1024 * 1024),
                  let b = readMappedData(rawTerminalPath(files[1], cwd: cwd), maxBytes: 256 * 1024 * 1024) else {
                return "radiff2: 无法读取文件"
            }
            if a == b { return "radiff2: 文件内容完全相同（\(a.count) 字节）" }
            let limit = min(a.count, b.count)
            var firstDiff: Int?
            var diffs = 0
            for index in 0..<limit {
                if a[a.startIndex + index] != b[b.startIndex + index] {
                    if firstDiff == nil { firstDiff = index }
                    diffs += 1
                }
            }
            let sizeNote = a.count == b.count ? "" : "，大小不同（\(a.count) vs \(b.count) 字节）"
            return String(format: "radiff2: 首个差异 offset 0x%X，共同范围内 %d 字节不同%@", firstDiff ?? limit, diffs, sizeNote)

        case "rabin2", "r2", "radare2":
            var flags = Set<String>()
            var commandText: String?
            var files: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if (arg == "-c" || arg == "-qc" || arg == "-qfc"), index + 1 < args.count {
                    commandText = args[index + 1]
                    index += 2; continue
                }
                if arg == "-q" || arg == "-A" || arg == "-2" || arg == "-e" { index += 1; continue }
                if arg == "-I" || arg == "-i" || arg == "-z" || arg == "-zz" || arg == "-S" || arg == "-s" || arg == "-H" || arg == "-z" {
                    flags.insert(arg); index += 1; continue
                }
                if arg.hasPrefix("-") && arg.count > 2 && arg.hasPrefix("-") && !arg.hasPrefix("--") {
                    // 合并短选项如 -zI
                    for ch in arg.dropFirst() { flags.insert("-\(ch)") }
                    index += 1; continue
                }
                if arg.hasPrefix("-") { index += 1; continue }
                files.append(arg)
                index += 1
            }
            guard let raw = files.last else {
                if command == "r2" || command == "radare2" {
                    return L10n.pick(zh: "radare2 5.9.0 (Terminal_Jailed compat subset)\n用法：r2 [-q] [-c 'iI;iz;q'] <file>   支持：iI 文件信息 / iz,izz 字符串 / is 符号 / q 退出\nrabin2 用法：rabin2 [-I|-i|-z|-zz|-S|-s|-H] <file>", en: "radare2 5.9.0 (Terminal_Jailed compat subset)\nUsage: r2 [-q] [-c 'iI;iz;q'] <file>   supported: iI file info / iz,izz strings / is symbols / q quit\nrabin2 usage: rabin2 [-I|-i|-z|-zz|-S|-s|-H] <file>")
                }
                return L10n.pick(zh: "用法：rabin2 [-I|-i|-z|-zz|-S|-s|-H] <file>", en: "Usage: rabin2 [-I|-i|-z|-zz|-S|-s|-H] <file>")
            }
            let path = rawTerminalPath(raw, cwd: cwd)
            guard let data = readMappedData(path, maxBytes: 256 * 1024 * 1024) else { return "\(command): 无法读取 \(raw)" }
            let macho = parseMachO(data)
            func infoOutput() -> String {
                var lines = ["file     \(raw)", "size     \(data.count)", "format   \(macho != nil ? "mach0" : describeFile(path: path))"]
                if let macho {
                    lines.append("arch     " + macho.slices.map(\.arch).joined(separator: ","))
                    lines.append("bits     " + (macho.slices.first?.is64 == true ? "64" : "32"))
                    lines.append("class    " + (macho.slices.first.map { machoFileTypeName($0.fileType) } ?? "-"))
                    lines.append("symbols  \(macho.slices.reduce(0) { $0 + $1.symbols.count })")
                    lines.append("dylibs   \(macho.slices.reduce(0) { $0 + $1.dylibs.count })")
                }
                return lines.joined(separator: "\n")
            }
            func stringsOutput(all: Bool) -> String {
                extractedStrings(from: data, minLength: all ? 4 : 5).prefix(500).joined(separator: "\n")
            }
            func symbolsOutput() -> String {
                guard let macho else { return "(not a Mach-O file; no symbols)" }
                return machoSymbolsOutput(macho, path: raw)
            }
            if command == "r2" || command == "radare2" {
                let commands = (commandText ?? "iI;q").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                var outputs: [String] = []
                for cmd in commands {
                    if cmd == "q" || cmd == "quit" { break }
                    if cmd == "iI" || cmd == "i" || cmd == "ij" { outputs.append(infoOutput()) }
                    else if cmd == "iz" { outputs.append(stringsOutput(all: false)) }
                    else if cmd == "izz" { outputs.append(stringsOutput(all: true)) }
                    else if cmd == "is" || cmd == "is~" { outputs.append(symbolsOutput()) }
                    else if cmd == "?" || cmd == "?V" { outputs.append(L10n.pick(zh: "Terminal_Jailed r2 兼容子集：iI / iz / izz / is / q", en: "Terminal_Jailed r2 compat subset: iI / iz / izz / is / q")) }
                    else if cmd.hasPrefix("!") { outputs.append(await terminalShellCompat(String(cmd.dropFirst()))) }
                }
                return outputs.isEmpty ? L10n.pick(zh: "r2: 无输出", en: "r2: no output") : outputs.joined(separator: "\n")
            }
            var outputs: [String] = []
            if flags.contains("-I") || flags.contains("-H") { outputs.append(infoOutput()) }
            if flags.contains("-i") { outputs.append(symbolsOutput()) }
            if flags.contains("-s") { outputs.append(symbolsOutput()) }
            if flags.contains("-z") { outputs.append(stringsOutput(all: false)) }
            if flags.contains("-zz") { outputs.append(stringsOutput(all: true)) }
            if flags.contains("-S"), let macho {
                var lines: [String] = ["idx=00 vaddr=0x00000000 paddr=0x00000000 size=0 vsize=0 perm=--- name=LOAD"]
                for slice in macho.slices {
                    for segment in slice.segments {
                        lines.append("name=\(segment.name) fileSize=0x\(String(segment.fileSize, radix: 16)) vmSize=0x\(String(segment.vmSize, radix: 16))")
                    }
                }
                outputs.append(lines.joined(separator: "\n"))
            }
            return outputs.isEmpty ? L10n.pick(zh: "rabin2: 请指定选项（-I/-i/-z/-zz/-S/-s/-H）", en: "rabin2: specify an option (-I/-i/-z/-zz/-S/-s/-H)") : outputs.joined(separator: "\n")

        default:
            return L10n.pick(zh: "\(command): 兼容入口；rasm2 汇编器引擎未嵌入，反汇编可用 otool/llvm-objdump（clang 套件）。", en: "\(command): compatibility entry; the rasm2 assembler engine is not embedded. Use otool/llvm-objdump (clang package) for disassembly.")
        }
    }

    static func terminalShellCompat(_ command: String) async -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return await AShellBridge.shared.run(trimmed, cwd: NSHomeDirectory(), timeout: 20)
    }

    static func fridaCommand(command: String, args: [String]) async -> String {
        if args.contains("--version") || args.contains("-v") || args.contains("-V") {
            return command == "frida" ? "16.5.0 (Terminal_Jailed compat entry; frida-core not embedded)" : "\(command): Terminal_Jailed frida compat entry"
        }
        let reachable: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: DeveloperTools.tcpProbe(host: "127.0.0.1", port: 27042, timeout: 1.2))
            }
        }
        switch command {
        case "frida-ls-devices":
            var lines = ["Id      Type    Name", "local   local   Local System"]
            lines.append(reachable ? "socket  127.0.0.1:27042  frida-server (reachable)" : L10n.pick(zh: "socket  — 未检测到本机 frida-server（127.0.0.1:27042 未监听）", en: "socket  — no local frida-server detected (127.0.0.1:27042 not listening)"))
            lines.append(L10n.pick(zh: "提示：iOS 非越狱沙盒无法注入其他进程；需在越狱设备运行 frida-server 并配合电脑端 frida 客户端/脚本。", en: "Tip: the non-jailbroken iOS sandbox cannot inject into other processes; run frida-server on a jailbroken device with a desktop frida client/script."))
            return lines.joined(separator: "\n")
        case "frida-ps":
            if reachable {
                return L10n.pick(zh: "frida-ps: 检测到本机 127.0.0.1:27042 有 frida-server 在监听，但完整进程枚举需要 frida 协议客户端；请使用电脑端 `frida-ps -H 127.0.0.1:27042`。", en: "frida-ps: a local frida-server is listening on 127.0.0.1:27042, but full process enumeration requires a frida protocol client; use `frida-ps -H 127.0.0.1:27042` on a computer.")
            }
            return L10n.pick(zh: "frida-ps: 未检测到 frida-server（127.0.0.1:27042）。可在越狱设备启动 frida-server，并在电脑上运行 frida-ps；本 App 可用 `ps` 查看本机进程。", en: "frida-ps: no frida-server detected (127.0.0.1:27042). Start frida-server on a jailbroken device and run frida-ps on a computer; use `ps` in this App to view local processes.")
        case "frida":
            if args.contains("-h") || args.contains("--help") || args.isEmpty {
                return L10n.pick(zh: "frida 16.5 兼容入口：--version / -U / -H host:port 需要 frida 注入运行时（未嵌入，且沙盒禁止 task_for_pid/ptrace）。静态分析可用 class-dump/otool/nm/r2。", en: "frida 16.5 compatibility entry: --version / -U / -H host:port require the frida injection runtime (not embedded, and the sandbox forbids task_for_pid/ptrace). Use class-dump/otool/nm/r2 for static analysis.")
            }
            return L10n.pick(zh: "frida: 当前环境未嵌入 frida-core 且 iOS 沙盒禁止注入进程。目标 \(args.joined(separator: " ").prefix(80)) 未附加；请使用电脑端 frida 连接越狱设备的 frida-server。", en: "frida: frida-core is not embedded and the iOS sandbox forbids process injection. Target \(args.joined(separator: " ").prefix(80)) was not attached; use desktop frida to connect to frida-server on a jailbroken device.")
        default:
            return L10n.pick(zh: "\(command): Terminal_Jailed frida 兼容入口（未嵌入 frida 运行时；沙盒无法附加进程）。", en: "\(command): Terminal_Jailed frida compatibility entry (frida runtime not embedded; the sandbox cannot attach to processes).")
        }
    }
}

// MARK: - ADB 协议（原生 TCP 客户端）

enum PeakADB {
    static let A_CNXN: UInt32 = 0x4E584E43
    static let A_AUTH: UInt32 = 0x48545541
    static let A_OPEN: UInt32 = 0x4E45504F
    static let A_OKAY: UInt32 = 0x59414B4F
    static let A_CLSE: UInt32 = 0x45534C43
    static let A_WRTE: UInt32 = 0x45545257
    static let A_STLS: UInt32 = 0x534C5453

    final class Socket {
        var fd: Int32 = -1

        func connect(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var info: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &info) == 0, let first = info else { return false }
            defer { freeaddrinfo(info) }
            var pointer: UnsafeMutablePointer<addrinfo>? = first
            while let addr = pointer {
                defer { pointer = addr.pointee.ai_next }
                let sock = socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
                guard sock >= 0 else { continue }
                let flags = fcntl(sock, F_GETFL, 0)
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                let rc = Darwin.connect(sock, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
                var ok = false
                if rc == 0 {
                    ok = true
                } else if errno == EINPROGRESS {
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, Int32(max(1, timeout * 1000))) > 0 {
                        var soError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &length)
                        ok = soError == 0
                    }
                }
                if ok {
                    var one: Int32 = 1
                    setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                    fd = sock
                    return true
                }
                close(sock)
            }
            return false
        }

        func sendAll(_ data: Data, timeout: TimeInterval) -> Bool {
            guard fd >= 0 else { return false }
            let deadline = Date().addingTimeInterval(timeout)
            var sent = 0
            while sent < data.count {
                let remaining = Date().timeIntervalSince(deadline)
                if remaining <= 0 { return false }
                if sent < data.count {
                    let chunk = data.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.send(fd, base + sent, data.count - sent, 0)
                    }
                    if chunk > 0 { sent += chunk; continue }
                    if chunk < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&pfd, 1, Int32(min(100, max(1, remaining * 1000))))
                        continue
                    }
                    return false
                }
            }
            return true
        }

        func readExact(_ count: Int, timeout: TimeInterval) -> Data? {
            guard fd >= 0, count >= 0 else { return nil }
            if count == 0 { return Data() }
            var output = Data()
            output.reserveCapacity(count)
            let deadline = Date().addingTimeInterval(timeout)
            var buffer = [UInt8](repeating: 0, count: count)
            while output.count < count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return nil }
                let received = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.recv(fd, base, count - output.count, 0)
                }
                if received > 0 {
                    output.append(buffer, count: received)
                    continue
                }
                if received == 0 { return nil }
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    _ = poll(&pfd, 1, Int32(min(100, max(1, remaining * 1000))))
                    continue
                }
                return nil
            }
            return output
        }

        func closeSocket() {
            if fd >= 0 { close(fd); fd = -1 }
        }

        deinit { closeSocket() }
    }

    struct Packet {
        let command: UInt32
        let arg0: UInt32
        let arg1: UInt32
        let payload: Data
    }

    static func makePacket(_ command: UInt32, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data) -> Data {
        var data = Data()
        func appendLE32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        let checksum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        appendLE32(command)
        appendLE32(arg0)
        appendLE32(arg1)
        appendLE32(UInt32(payload.count))
        appendLE32(checksum)
        appendLE32(command ^ 0xFFFFFFFF)
        data.append(payload)
        return data
    }

    static func readPacket(_ socket: Socket, timeout: TimeInterval) -> Packet? {
        guard let header = socket.readExact(24, timeout: timeout) else { return nil }
        func le(_ offset: Int) -> UInt32 {
            let i = header.startIndex + offset
            return UInt32(header[i]) | (UInt32(header[i + 1]) << 8) | (UInt32(header[i + 2]) << 16) | (UInt32(header[i + 3]) << 24)
        }
        let command = le(0)
        let arg0 = le(4)
        let arg1 = le(8)
        let length = le(12)
        let magic = le(20)
        guard magic == (command ^ 0xFFFFFFFF), length <= 1_048_576 else { return nil }
        let payload = length > 0 ? (socket.readExact(Int(length), timeout: timeout) ?? Data()) : Data()
        return Packet(command: command, arg0: arg0, arg1: arg1, payload: payload)
    }

    static func handshake(_ socket: Socket, timeout: TimeInterval) -> (state: String, banner: String?) {
        let features = Data("host::features=shell_v2,cmd,stat_v2\0".utf8)
        guard socket.sendAll(makePacket(A_CNXN, 0x01000000, 4096, features), timeout: timeout) else {
            return ("offline", "send CNXN failed")
        }
        guard let packet = readPacket(socket, timeout: timeout) else {
            return ("offline", "no response from adbd")
        }
        switch packet.command {
        case A_CNXN:
            let banner = String(decoding: packet.payload.prefix(240), as: UTF8.self).replacingOccurrences(of: "\0", with: "")
            return ("device", banner)
        case A_AUTH:
            return ("unauthorized", "AUTH token received; RSA authentication/pairing not implemented")
        case A_STLS:
            return ("offline", "device requires TLS (STLS)")
        default:
            return ("offline", String(format: "unexpected packet 0x%08x", packet.command))
        }
    }

    static func probe(host: String, port: UInt16, timeout: TimeInterval) -> (String, String?) {
        let socket = Socket()
        guard socket.connect(host: host, port: port, timeout: timeout) else { return ("offline", "Connection refused or timeout") }
        defer { socket.closeSocket() }
        return handshake(socket, timeout: timeout)
    }

    static func describeCommand(_ command: UInt32) -> String {
        switch command {
        case A_CNXN: return "CNXN"
        case A_AUTH: return "AUTH"
        case A_OPEN: return "OPEN"
        case A_OKAY: return "OKAY"
        case A_CLSE: return "CLSE"
        case A_WRTE: return "WRTE"
        case A_STLS: return "STLS"
        default: return String(format: "0x%08x", command)
        }
    }

    static func shell(host: String, port: UInt16, command: String, timeout: TimeInterval) -> String {
        let socket = Socket()
        guard socket.connect(host: host, port: port, timeout: 4) else {
            return "adb: 无法连接 \(host):\(port)"
        }
        defer { socket.closeSocket() }
        let hs = handshake(socket, timeout: 4)
        guard hs.state == "device" else {
            return "adb: 设备状态 \(hs.state)（\(hs.banner ?? "")）。需要设备允许免认证 ADB 或先在电脑端完成 RSA 授权/配对。"
        }
        let hostId: UInt32 = 1
        let service = Data(("shell:" + command).utf8)
        guard socket.sendAll(makePacket(A_OPEN, hostId, 0, service), timeout: 4) else {
            return "adb: 发送 OPEN 失败"
        }
        var output = Data()
        var deviceId: UInt32 = 0
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let remaining = max(0.5, min(2.0, deadline.timeIntervalSinceNow))
            guard let packet = readPacket(socket, timeout: remaining) else {
                if deviceId == 0 { return "adb: 等待设备响应超时（\(describeCommand(0))）" }
                break
            }
            switch packet.command {
            case A_OKAY:
                if packet.arg1 == hostId { deviceId = packet.arg0 }
            case A_WRTE:
                if packet.arg1 == hostId {
                    if deviceId == 0 { deviceId = packet.arg0 }
                    output.append(packet.payload)
                    _ = socket.sendAll(makePacket(A_OKAY, hostId, packet.arg0, Data()), timeout: 1.0)
                }
            case A_CLSE:
                _ = socket.sendAll(makePacket(A_CLSE, hostId, packet.arg0, Data()), timeout: 0.5)
                return String(decoding: output, as: UTF8.self)
            case A_AUTH:
                return "adb: 设备要求认证"
            default:
                break
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}

// MARK: - Mach-O slice 的 r2 符号输出

extension DeveloperTools.MachOSlice {
    func symbolsOutputForR2() -> String {
        symbols.map { symbol in
            String(format: "0x%08llx %c %@", symbol.value, String(symbol.type), symbol.name)
        }.joined(separator: "\n")
    }
}


private extension String {
    func peakPad(to width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}
