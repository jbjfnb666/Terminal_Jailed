import Foundation
import SwiftUI
import UIKit
import SQLite3
import zlib
import CoreFoundation

// MARK: - 内置查看器类型

/// 文件管理器内置查看器（对应 Filza 的 9 个内置查看器）。
/// rawValue 同时用于模型工具 `viewer` 的参数解析。
enum BuiltInViewer: String, CaseIterable, Identifiable, Hashable {
    case text
    case quickLook
    case media
    case hex
    case plist
    case image
    case sqlite
    case web
    case zip

    var id: String { rawValue }

    var title: String {
        switch self {
        case .text: return "文本编辑器"
        case .quickLook: return "快速查看"
        case .media: return "媒体播放器"
        case .hex: return "十六进制编辑器"
        case .plist: return "属性表编辑器"
        case .image: return "图片浏览器"
        case .sqlite: return "SQLite3 编辑器"
        case .web: return "Web Viewer"
        case .zip: return "ZIP 浏览器"
        }
    }

    var icon: String {
        switch self {
        case .text: return "text.alignleft"
        case .quickLook: return "eye.fill"
        case .media: return "play.fill"
        case .hex: return "chevron.left.forwardslash.chevron.right"
        case .plist: return "list.bullet.rectangle.fill"
        case .image: return "photo.fill"
        case .sqlite: return "cylinder.split.1x2.fill"
        case .web: return "safari.fill"
        case .zip: return "doc.zipper"
        }
    }

    var tint: Color {
        switch self {
        case .text: return Color(red: 0.56, green: 0.60, blue: 0.66)
        case .quickLook: return Color(red: 0.20, green: 0.56, blue: 1.0)
        case .media: return Color(red: 1.0, green: 0.25, blue: 0.36)
        case .hex: return Color(red: 0.45, green: 0.38, blue: 0.98)
        case .plist: return Color(red: 0.72, green: 0.36, blue: 0.98)
        case .image: return Color(red: 0.20, green: 0.80, blue: 0.36)
        case .sqlite: return Color(red: 1.0, green: 0.61, blue: 0.13)
        case .web: return Color(red: 0.16, green: 0.52, blue: 1.0)
        case .zip: return Color(red: 0.73, green: 0.59, blue: 0.38)
        }
    }

    /// 解析模型/别名传入的查看器名称；空值或 auto 返回 nil（自动识别）。
    static func from(_ raw: String?) -> BuiltInViewer? {
        guard let raw else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.isEmpty || ["auto", "default", "自动", "自动识别"].contains(key) { return nil }
        if let exact = BuiltInViewer(rawValue: key) { return exact }
        switch key {
        case "txt", "texteditor", "text_editor", "editor", "文本", "文本编辑器": return .text
        case "quicklook", "quick_look", "quick look", "ql", "preview", "预览", "快速查看": return .quickLook
        case "player", "mediaplayer", "media_player", "audio", "video", "play", "媒体", "媒体播放器": return .media
        case "hexeditor", "hex_editor", "hexdump", "hexview", "hex_view", "十六进制", "十六进制编辑器": return .hex
        case "plist_editor", "plisteditor", "propertylist", "property_list", "属性表", "属性表编辑器": return .plist
        case "imageviewer", "image_viewer", "photo", "picture", "gallery", "图片", "图片浏览器": return .image
        case "sqlite3", "sqlite_editor", "sqliteeditor", "database", "db", "sql", "sqlite3 编辑器", "sqlite 编辑器": return .sqlite
        case "webview", "web_view", "web_viewer", "webviewer", "browser", "html", "网页", "web viewer": return .web
        case "zipbrowser", "zip_browser", "archive", "压缩包", "zip 浏览器": return .zip
        default: return nil
        }
    }

    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff", "ico"
    ]
    static let mediaExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "caf", "ogg", "oga", "opus",
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "3gp", "3g2", "ts", "m2ts"
    ]
    static let sqliteExtensions: Set<String> = ["sqlite", "sqlite3", "db", "db3", "s3db", "sl3"]
    static let zipExtensions: Set<String> = ["zip", "jar", "apk", "ipa", "epub", "xpi", "crx", "war", "aar"]
    static let plistExtensions: Set<String> = ["plist", "entitlements", "bplist"]
    static let webExtensions: Set<String> = ["html", "htm", "xhtml", "webarchive", "mhtml", "mht", "svg"]
    static let quickLookExtensions: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "rtfd", "odt", "ods",
        "odp", "key", "numbers", "pages", "epub", "usdz", "reality"
    ]
    static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "json", "jsonl", "xml", "yaml", "yml", "toml",
        "ini", "cfg", "conf", "log", "csv", "tsv", "sh", "bash", "zsh", "py", "js", "mjs",
        "cjs", "ts", "tsx", "jsx", "css", "scss", "less", "c", "h", "m", "mm", "cpp", "hpp",
        "cc", "cxx", "swift", "go", "rs", "java", "kt", "kts", "rb", "php", "pl", "pm", "lua",
        "sql", "diff", "patch", "srt", "vtt", "tex", "bib", "properties", "gradle", "cmake",
        "gitignore", "editorconfig", "lock", "list", "map", "strings", "xcconfig", "pbxproj",
        "asc", "pem", "crt", "key", "pub", "service", "desktop", "reg", "bat", "cmd", "ps1"
    ]

    /// 根据文件名与文件头字节推荐默认查看器。
    static func recommended(name: String, header: Data?) -> BuiltInViewer {
        let ext = (name as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if mediaExtensions.contains(ext) { return .media }
        if sqliteExtensions.contains(ext) { return .sqlite }
        if zipExtensions.contains(ext) { return .zip }
        if plistExtensions.contains(ext) { return .plist }
        if webExtensions.contains(ext) { return .web }
        if quickLookExtensions.contains(ext) { return .quickLook }
        if textExtensions.contains(ext) { return .text }

        if let header, !header.isEmpty {
            let bytes = [UInt8](header.prefix(16))
            if bytes.count >= 4 {
                if bytes[0] == 0x50, bytes[1] == 0x4B, bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07 { return .zip }
                if bytes[0] == 0x25, bytes[1] == 0x50, bytes[2] == 0x44, bytes[3] == 0x46 { return .quickLook }
                if bytes[0] == 0x62, bytes[1] == 0x70, bytes[2] == 0x6C, bytes[3] == 0x69 { return .plist }
                if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return .image }
                if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return .image }
                if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 { return .image }
                if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46 { return .media }
                if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 { return .media }
                if bytes[0] == 0x66, bytes[1] == 0x74, bytes[2] == 0x79, bytes[3] == 0x70 { return .media }
            }
            if header.starts(with: Array("SQLite format 3".utf8)) { return .sqlite }
            if let text = ViewerFileIO.decodeText(Data(header.prefix(512))), !text.isEmpty {
                let lower = text.lowercased()
                if lower.contains("<!doctype html") || lower.contains("<html") { return .web }
                if lower.hasPrefix("<?xml") { return .text }
                return .text
            }
            return .quickLook
        }

        let base = (name as NSString).lastPathComponent.lowercased()
        if ["makefile", "dockerfile", "license", "readme", "changelog", "authors", "notice", "hosts", "passwd"].contains(base) {
            return .text
        }
        return ext.isEmpty ? .quickLook : .quickLook
    }

    /// 模型工具允许的查看器键列表（用于错误提示）。
    static var namesList: String { allCases.map(\.rawValue).joined(separator: " / ") }
}

// MARK: - 查看请求 & 错误

struct ViewerRequest: Identifiable {
    let id = UUID()
    let entry: WorkspaceEntry
    /// 为 nil 时打开查看器选择列表（文件管理器同款列表）。
    var viewer: BuiltInViewer? = nil
    var sql: String? = nil
}

enum ViewerError: LocalizedError {
    case io(String)

    var errorDescription: String? {
        switch self {
        case .io(let message): return message
        }
    }
}

// MARK: - 文件读取 / 解码 / 临时文件

enum ViewerFileIO {
    static let gb18030: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    )
    static let big5: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
    )

    /// 判断字符串是否像文本：控制字符比例极低。
    static func isProbablyText(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        if text.contains("\0") { return false }
        var controls = 0
        let total = max(1, text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x20 && value != 9 && value != 10 && value != 13 && value != 12 { controls += 1 }
        }
        return controls <= max(2, total / 200)
    }

    /// 尝试把数据解码为文本：UTF-8 / UTF-16 / GB18030 / Big5；二进制返回 nil。
    static func decodeText(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let text = String(data: data, encoding: .utf16), isProbablyText(text) { return text }
        }
        if let text = String(data: data, encoding: .utf8), isProbablyText(text) { return text }
        for encoding in [gb18030, big5] {
            if let text = String(data: data, encoding: encoding), isProbablyText(text) { return text }
        }
        return nil
    }

    static func sanitizeName(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        let cleaned = base
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "file" }
        return cleaned
    }

    /// 把数据写入临时目录，供 QuickLook / AVPlayer / SQLite 等需要真实文件 URL 的组件使用。
    static func materialize(data: Data, name: String) throws -> (dir: URL, url: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("peak-viewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(sanitizeName(name))
        try data.write(to: url, options: .atomic)
        return (dir, url)
    }

    /// 本地 App 沙盒文件直接返回原 URL（避免大文件复制）；其他引擎读取数据并写入临时文件。
    @MainActor
    static func localOrMaterialized(workspace: WorkspaceManager,
                                    entry: WorkspaceEntry,
                                    maxBytes: Int) throws -> (url: URL, tempDir: URL?) {
        if let direct = workspace.directURL(for: entry.path),
           FileManager.default.fileExists(atPath: direct.path) {
            return (direct, nil)
        }
        let data = try workspace.read(entry.path, maxBytes: maxBytes)
        let materialized = try materialize(data: data, name: entry.name)
        return (materialized.url, materialized.dir)
    }

    /// 递归确保目录存在（兼容 Hotd0g 等非本地引擎）。
    @MainActor
    static func ensureDirectory(_ dir: String, workspace: WorkspaceManager) {
        guard !dir.isEmpty, dir != "/" else { return }
        if (try? workspace.list(dir)) != nil { return }
        let parent = (dir as NSString).deletingLastPathComponent
        if parent != dir {
            ensureDirectory(parent, workspace: workspace)
        }
        try? workspace.mkdir(dir)
    }

    @MainActor
    static func writeFile(_ path: String, data: Data, workspace: WorkspaceManager) throws {
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, parent != "/" {
            ensureDirectory(parent, workspace: workspace)
        }
        try workspace.write(path, data: data)
    }

    static func kindDescription(name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if BuiltInViewer.imageExtensions.contains(ext) { return "\(ext.uppercased()) 图片" }
        if ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "caf", "ogg", "oga", "opus"].contains(ext) { return "音频" }
        if BuiltInViewer.mediaExtensions.contains(ext) { return "视频" }
        if BuiltInViewer.sqliteExtensions.contains(ext) { return "SQLite 数据库" }
        if BuiltInViewer.zipExtensions.contains(ext) { return "ZIP 压缩包" }
        if BuiltInViewer.plistExtensions.contains(ext) { return "属性表" }
        if ["html", "htm", "xhtml", "mhtml", "mht"].contains(ext) { return "HTML 网页" }
        if ext == "svg" { return "SVG 图像" }
        if ext == "webarchive" { return "Web 归档" }
        if ext == "pdf" { return "PDF 文档" }
        if ["doc", "docx", "rtf", "pages", "odt"].contains(ext) { return "文档" }
        if ["xls", "xlsx", "numbers", "ods"].contains(ext) { return "表格" }
        if ["ppt", "pptx", "key", "odp"].contains(ext) { return "演示文稿" }
        if BuiltInViewer.textExtensions.contains(ext) { return "文本" }
        return ext.isEmpty ? "文件" : "\(ext.uppercased()) 文件"
    }

    static func headerIcon(name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if BuiltInViewer.imageExtensions.contains(ext) { return "photo.fill" }
        if BuiltInViewer.mediaExtensions.contains(ext) { return "play.rectangle.fill" }
        if BuiltInViewer.zipExtensions.contains(ext) { return "doc.zipper" }
        if ext == "pdf" { return "doc.richtext.fill" }
        if BuiltInViewer.webExtensions.contains(ext) { return "globe" }
        if BuiltInViewer.plistExtensions.contains(ext) { return "list.bullet.rectangle.fill" }
        if BuiltInViewer.sqliteExtensions.contains(ext) { return "cylinder.split.1x2.fill" }
        return "doc.text.fill"
    }
}

// MARK: - 十六进制工具

enum HexUtil {
    static func hexString(_ data: Data, uppercase: Bool = true) -> String {
        let format = uppercase ? "%02X" : "%02x"
        return data.map { String(format: format, $0) }.joined()
    }

    /// 一行 16 字节：每 4 字节一组，便于移动端阅读。
    static func groupedHex(_ data: Data, uppercase: Bool = true) -> String {
        let format = uppercase ? "%02X" : "%02x"
        var groups: [String] = []
        var index = 0
        while index < data.count {
            let end = min(index + 4, data.count)
            let group = data[index..<end].map { String(format: format, $0) }.joined()
            groups.append(group)
            index = end
        }
        return groups.joined(separator: " ")
    }

    /// 解析用户输入的十六进制：忽略空白、逗号、0x 前缀；非法返回 nil。
    static func parseHex(_ raw: String) -> Data? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
        cleaned = cleaned.replacingOccurrences(of: "0X", with: "")
        let filtered = cleaned.filter { !$0.isWhitespace && $0 != "," && $0 != "_" && $0 != ":" && $0 != "-" }
        guard !filtered.isEmpty, filtered.count % 2 == 0 else { return nil }
        var data = Data()
        data.reserveCapacity(filtered.count / 2)
        var index = filtered.startIndex
        while index < filtered.endIndex {
            let next = filtered.index(index, offsetBy: 2)
            let pair = String(filtered[index..<next])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func asciiText(_ data: Data) -> String {
        var out = ""
        out.reserveCapacity(data.count)
        for byte in data {
            if byte >= 32 && byte <= 126 {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(".")
            }
        }
        return out
    }

    static func dump(_ data: Data, baseOffset: Int = 0, maxBytes: Int = 4096) -> String {
        let slice = data.prefix(maxBytes)
        var lines: [String] = []
        var offset = 0
        let total = slice.count
        let bytes = [UInt8](slice)
        while offset < total {
            let end = min(offset + 16, total)
            let row = Data(bytes[offset..<end])
            let hex = groupedHex(row).padding(toLength: 35, withPad: " ", startingAt: 0)
            let address = String(format: "%08X", baseOffset + offset)
            lines.append("\(address)  \(hex)  \(asciiText(row))")
            offset = end
        }
        if data.count > maxBytes {
            lines.append("…（仅显示前 \(maxBytes) 字节，共 \(data.count) 字节）")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Plist 模型 / 编解码

indirect enum PlistValue {
    case dict([(key: String, value: PlistValue)])
    case array([PlistValue])
    case string(String)
    case integer(Int64)
    case real(Double)
    case bool(Bool)
    case date(Date)
    case data(Data)

    var isContainer: Bool {
        switch self {
        case .dict, .array: return true
        default: return false
        }
    }

    var isDictionary: Bool {
        if case .dict = self { return true }
        return false
    }

    var isArray: Bool {
        if case .array = self { return true }
        return false
    }

    var typeName: String {
        switch self {
        case .dict: return "字典"
        case .array: return "数组"
        case .string: return "字符串"
        case .integer: return "整数"
        case .real: return "浮点数"
        case .bool: return "布尔"
        case .date: return "日期"
        case .data: return "数据"
        }
    }

    var childCount: Int {
        switch self {
        case .dict(let items): return items.count
        case .array(let items): return items.count
        default: return 0
        }
    }

    var summary: String {
        switch self {
        case .dict(let items): return "Dictionary · \(items.count) 项"
        case .array(let items): return "Array · \(items.count) 项"
        case .string(let value):
            let single = value.replacingOccurrences(of: "\n", with: "\\n")
            return single.count > 120 ? String(single.prefix(120)) + "…" : single
        case .integer(let value): return String(value)
        case .real(let value): return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .date(let value):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return formatter.string(from: value)
        case .data(let data): return "Data · \(data.count) 字节"
        }
    }

    func value(at path: [PlistStep]) -> PlistValue? {
        guard let first = path.first else { return self }
        let rest = Array(path.dropFirst())
        switch (first, self) {
        case (.key(let key), .dict(let items)):
            guard let match = items.first(where: { $0.key == key }) else { return nil }
            return match.value.value(at: rest)
        case (.index(let index), .array(let items)):
            guard items.indices.contains(index) else { return nil }
            return items[index].value(at: rest)
        default:
            return nil
        }
    }

    mutating func setValue(_ newValue: PlistValue, at path: [PlistStep]) {
        guard let first = path.first else {
            self = newValue
            return
        }
        let rest = Array(path.dropFirst())
        switch (first, self) {
        case (.key(let key), .dict(var items)):
            guard let index = items.firstIndex(where: { $0.key == key }) else { return }
            items[index].value.setValue(newValue, at: rest)
            self = .dict(items)
        case (.index(let index), .array(var items)):
            guard items.indices.contains(index) else { return }
            items[index].setValue(newValue, at: rest)
            self = .array(items)
        default:
            break
        }
    }

    @discardableResult
    mutating func removeValue(at path: [PlistStep]) -> Bool {
        guard let first = path.first else { return false }
        let rest = Array(path.dropFirst())
        switch (first, self) {
        case (.key(let key), .dict(var items)):
            if rest.isEmpty {
                guard let index = items.firstIndex(where: { $0.key == key }) else { return false }
                items.remove(at: index)
                self = .dict(items)
                return true
            }
            guard let index = items.firstIndex(where: { $0.key == key }) else { return false }
            let removed = items[index].value.removeValue(at: rest)
            self = .dict(items)
            return removed
        case (.index(let index), .array(var items)):
            if rest.isEmpty {
                guard items.indices.contains(index) else { return false }
                items.remove(at: index)
                self = .array(items)
                return true
            }
            guard items.indices.contains(index) else { return false }
            let removed = items[index].removeValue(at: rest)
            self = .array(items)
            return removed
        default:
            return false
        }
    }

    @discardableResult
    mutating func addChild(_ value: PlistValue, key: String?, at path: [PlistStep]) -> Bool {
        guard let first = path.first else {
            switch self {
            case .dict(var items):
                let name = key ?? Self.uniqueKey("new_key", existing: items.map(\.key))
                guard !items.contains(where: { $0.key == name }) else { return false }
                items.append((key: name, value: value))
                self = .dict(items)
                return true
            case .array(var items):
                items.append(value)
                self = .array(items)
                return true
            default:
                return false
            }
        }
        let rest = Array(path.dropFirst())
        switch (first, self) {
        case (.key(let name), .dict(var items)):
            guard let index = items.firstIndex(where: { $0.key == name }) else { return false }
            var child = items[index].value
            let added = child.addChild(value, key: key, at: rest)
            items[index].value = child
            self = .dict(items)
            return added
        case (.index(let index), .array(var items)):
            guard items.indices.contains(index) else { return false }
            var child = items[index]
            let added = child.addChild(value, key: key, at: rest)
            items[index] = child
            self = .array(items)
            return added
        default:
            return false
        }
    }

    @discardableResult
    mutating func renameKey(at path: [PlistStep], to newKey: String) -> Bool {
        guard case .key(let oldKey)? = path.last else { return false }
        let parentPath = Array(path.dropLast())
        guard case .dict(var items)? = value(at: parentPath) else { return false }
        guard let index = items.firstIndex(where: { $0.key == oldKey }) else { return false }
        let trimmed = newKey
        guard !trimmed.isEmpty else { return false }
        if trimmed != oldKey && items.contains(where: { $0.key == trimmed }) { return false }
        items[index].key = trimmed
        setValue(.dict(items), at: parentPath)
        return true
    }

    static func uniqueKey(_ base: String, existing: [String]) -> String {
        if !existing.contains(base) { return base }
        var index = 2
        while existing.contains("\(base)_\(index)") { index += 1 }
        return "\(base)_\(index)"
    }
}

enum PlistStep: Hashable {
    case key(String)
    case index(Int)
}

struct PlistRow: Identifiable {
    let path: [PlistStep]
    let depth: Int
    let label: String
    let value: PlistValue
    let isDictionaryEntry: Bool

    var id: String { PlistCodec.pathID(path) }
}

enum PlistCodec {
    static func pathID(_ path: [PlistStep]) -> String {
        if path.isEmpty { return "root" }
        return path.map { step in
            switch step {
            case .key(let key): return "k:\(key)"
            case .index(let index): return "i:\(index)"
            }
        }.joined(separator: "\u{1F}")
    }

    static func parse(_ data: Data) throws -> (root: PlistValue, binary: Bool) {
        var format = PropertyListSerialization.PropertyListFormat.xml
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        } catch {
            throw ViewerError.io("无法解析属性表：\(error.localizedDescription)")
        }
        return (convert(object), format == .binary)
    }

    static func convert(_ object: Any) -> PlistValue {
        if let dict = object as? [String: Any] {
            let keys = dict.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return .dict(keys.map { ($0, convert(dict[$0] ?? NSNull())) })
        }
        if let array = object as? [Any] {
            return .array(array.map(convert))
        }
        if let date = object as? Date { return .date(date) }
        if let data = object as? Data { return .data(data) }
        if let string = object as? String { return .string(string) }
        if let number = object as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            let type = String(cString: number.objCType)
            if type == "f" || type == "d" { return .real(number.doubleValue) }
            return .integer(number.int64Value)
        }
        return .string(String(describing: object))
    }

    static func toPlistObject(_ value: PlistValue) -> Any {
        switch value {
        case .dict(let items):
            var dict: [String: Any] = [:]
            for item in items { dict[item.key] = toPlistObject(item.value) }
            return dict
        case .array(let items):
            return items.map(toPlistObject)
        case .string(let text): return text
        case .integer(let number): return NSNumber(value: number)
        case .real(let number): return NSNumber(value: number)
        case .bool(let flag): return NSNumber(value: flag)
        case .date(let date): return date
        case .data(let data): return data
        }
    }

    static func serialize(_ root: PlistValue, binary: Bool) throws -> Data {
        let object = toPlistObject(root)
        do {
            return try PropertyListSerialization.data(fromPropertyList: object,
                                                      format: binary ? .binary : .xml,
                                                      options: 0)
        } catch {
            throw ViewerError.io("无法保存属性表：\(error.localizedDescription)")
        }
    }

    static func toJSONObject(_ value: PlistValue) -> Any {
        switch value {
        case .dict(let items):
            var dict: [String: Any] = [:]
            for item in items { dict[item.key] = toJSONObject(item.value) }
            return dict
        case .array(let items):
            return items.map(toJSONObject)
        case .string(let text): return text
        case .integer(let number): return NSNumber(value: number)
        case .real(let number): return NSNumber(value: number)
        case .bool(let flag): return flag
        case .date(let date):
            let formatter = ISO8601DateFormatter()
            return formatter.string(from: date)
        case .data(let data):
            let prefix = data.prefix(32).map { String(format: "%02x", $0) }.joined()
            return "<Data \(data.count) bytes: \(prefix)\(data.count > 32 ? "…" : "")>"
        }
    }

    static func prettyJSON(_ value: PlistValue) -> String {
        let object = toJSONObject(value)
        if JSONSerialization.isValidJSONObject(object) || object is String || object is NSNumber,
           let data = try? JSONSerialization.data(withJSONObject: object,
                                                   options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: object)
    }

    /// 把 plist 树展开成可见行（供编辑器列表使用）。
    static func flatten(_ root: PlistValue, expanded: Set<String>) -> [PlistRow] {
        var rows: [PlistRow] = []
        if !root.isContainer {
            rows.append(PlistRow(path: [], depth: 0, label: "(根)", value: root, isDictionaryEntry: false))
            return rows
        }
        func visitDict(_ items: [(key: String, value: PlistValue)], path: [PlistStep], depth: Int) {
            for item in items {
                let childPath = path + [.key(item.key)]
                let row = PlistRow(path: childPath, depth: depth, label: item.key, value: item.value, isDictionaryEntry: true)
                rows.append(row)
                if item.value.isContainer && expanded.contains(pathID(childPath)) {
                    visit(item.value, path: childPath, depth: depth + 1)
                }
            }
        }
        func visitArray(_ items: [PlistValue], path: [PlistStep], depth: Int) {
            for (index, item) in items.enumerated() {
                let childPath = path + [.index(index)]
                let row = PlistRow(path: childPath, depth: depth, label: "[\(index)]", value: item, isDictionaryEntry: false)
                rows.append(row)
                if item.isContainer && expanded.contains(pathID(childPath)) {
                    visit(item, path: childPath, depth: depth + 1)
                }
            }
        }
        func visit(_ value: PlistValue, path: [PlistStep], depth: Int) {
            switch value {
            case .dict(let items): visitDict(items, path: path, depth: depth)
            case .array(let items): visitArray(items, path: path, depth: depth)
            default: break
            }
        }
        visit(root, path: [], depth: 0)
        return rows
    }

    /// 展开所有容器路径（默认展开前几层或全部）。
    static func allContainerPaths(_ root: PlistValue) -> [String] {
        var result: [String] = []
        func visit(_ value: PlistValue, path: [PlistStep]) {
            switch value {
            case .dict(let items):
                for item in items where item.value.isContainer {
                    let childPath = path + [.key(item.key)]
                    result.append(pathID(childPath))
                    visit(item.value, path: childPath)
                }
            case .array(let items):
                for (index, item) in items.enumerated() where item.isContainer {
                    let childPath = path + [.index(index)]
                    result.append(pathID(childPath))
                    visit(item, path: childPath)
                }
            default: break
            }
        }
        visit(root, path: [])
        return result
    }
}

// MARK: - SQLite 封装

struct SQLiteResultSet: Identifiable {
    let id = UUID()
    var columns: [String] = []
    var rows: [[String?]] = []
    var affected: Int? = nil
    var truncated: Bool = false
    var elapsedMS: Double = 0

    var isSelect: Bool { !columns.isEmpty }

    var summaryText: String {
        if isSelect {
            return "\(rows.count) 行" + (truncated ? "（已截断）" : "") + String(format: " · %.1f ms", elapsedMS)
        }
        return "OK · 影响 \(affected ?? 0) 行"
    }

    func renderText(maxRows: Int = 100, maxChars: Int = 6000) -> String {
        if !isSelect { return "OK · 影响 \(affected ?? 0) 行" }
        var lines: [String] = [columns.joined(separator: " | ")]
        for row in rows.prefix(maxRows) {
            let cells = row.map { cell -> String in
                guard let cell else { return "NULL" }
                return cell.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            }
            lines.append(cells.joined(separator: " | "))
        }
        if rows.count > maxRows {
            lines.append("…（仅显示前 \(maxRows) 行，共 \(rows.count) 行\(truncated ? "，结果已截断" : "")）")
        }
        var text = lines.joined(separator: "\n")
        if text.count > maxChars {
            text = String(text.prefix(maxChars)) + "\n…（输出已截断）"
        }
        return text
    }
}

final class SQLiteDatabase {
    private var handle: OpaquePointer?
    let url: URL
    let readOnly: Bool

    init(url: URL, readOnly: Bool) throws {
        self.url = url
        self.readOnly = readOnly
        let flags: Int32 = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, handle != nil else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 失败（\(rc)）"
            if let handle { sqlite3_close(handle) }
            handle = nil
            throw ViewerError.io("无法打开数据库：\(message)")
        }
        sqlite3_busy_timeout(handle, 3000)
    }

    deinit {
        close()
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    var lastErrorMessage: String {
        guard let handle else { return "数据库已关闭" }
        return String(cString: sqlite3_errmsg(handle))
    }

    func run(_ sql: String, maxRows: Int = 500) throws -> [SQLiteResultSet] {
        guard let handle else { throw ViewerError.io("数据库已关闭") }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var results: [SQLiteResultSet] = []
        let nsSQL = trimmed as NSString
        guard let base = nsSQL.utf8String else { throw ViewerError.io("SQL 包含无法编码的字符") }
        let end = base.advanced(by: strlen(base))
        var cursor: UnsafePointer<CChar>? = base
        var safety = 0
        while let current = cursor, current < end, safety < 500 {
            safety += 1
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let started = Date()
            let rc = sqlite3_prepare_v2(handle, current, -1, &stmt, &tail)
            if rc != SQLITE_OK {
                if let stmt { sqlite3_finalize(stmt) }
                throw ViewerError.io("SQL 错误：\(String(cString: sqlite3_errmsg(handle)))")
            }
            if let stmt {
                let columnCount = Int(sqlite3_column_count(stmt))
                if columnCount > 0 {
                    var columns: [String] = []
                    columns.reserveCapacity(columnCount)
                    for column in 0..<columnCount {
                        let name = sqlite3_column_name(stmt, Int32(column)).map { String(cString: $0) } ?? "col\(column + 1)"
                        columns.append(name)
                    }
                    var rows: [[String?]] = []
                    var truncated = false
                    while true {
                        let step = sqlite3_step(stmt)
                        if step == SQLITE_ROW {
                            if rows.count >= maxRows {
                                truncated = true
                                break
                            }
                            var row: [String?] = []
                            row.reserveCapacity(columnCount)
                            for column in 0..<columnCount {
                                row.append(Self.value(stmt, Int32(column)))
                            }
                            rows.append(row)
                        } else if step == SQLITE_DONE {
                            break
                        } else {
                            let message = String(cString: sqlite3_errmsg(handle))
                            sqlite3_finalize(stmt)
                            throw ViewerError.io("SQL 执行错误：\(message)")
                        }
                    }
                    sqlite3_finalize(stmt)
                    results.append(SQLiteResultSet(columns: columns,
                                                   rows: rows,
                                                   affected: nil,
                                                   truncated: truncated,
                                                   elapsedMS: Date().timeIntervalSince(started) * 1000))
                } else {
                    let step = sqlite3_step(stmt)
                    if step != SQLITE_DONE && step != SQLITE_ROW {
                        let message = String(cString: sqlite3_errmsg(handle))
                        sqlite3_finalize(stmt)
                        throw ViewerError.io("SQL 执行错误：\(message)")
                    }
                    let changes = Int(sqlite3_changes(handle))
                    sqlite3_finalize(stmt)
                    results.append(SQLiteResultSet(affected: changes,
                                                   elapsedMS: Date().timeIntervalSince(started) * 1000))
                }
            }
            guard let next = tail, next > current else { break }
            cursor = next
        }
        return results
    }

    func tables() throws -> [String] {
        let sets = try run("SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name", maxRows: 2000)
        return (sets.first?.rows ?? []).compactMap { $0.first ?? nil }
    }

    func tableCount(_ table: String) -> Int? {
        let sets = try? run("SELECT COUNT(*) FROM \(Self.quote(table))", maxRows: 1)
        return (sets?.first?.rows.first?.first ?? nil).flatMap { Int($0) }
    }

    static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func value(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return String(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT:
            return String(format: "%.15g", sqlite3_column_double(stmt, index))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(stmt, index))
            if count == 0 { return "x''" }
            if let pointer = sqlite3_column_blob(stmt, index) {
                let data = Data(bytes: pointer, count: count)
                let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined()
                return "x'\(hex)\(count > 24 ? "…" : "")' [BLOB \(count)B]"
            }
            return "[BLOB \(count)B]"
        default:
            if let text = sqlite3_column_text(stmt, index) {
                return String(cString: text)
            }
            return nil
        }
    }
}

// MARK: - ZIP 解析

enum ZipArchiveError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

struct ZipEntry: Identifiable, Hashable {
    let name: String
    let method: Int
    let flags: UInt16
    let crc32: UInt32
    let compressedSize: Int
    let uncompressedSize: Int
    let localHeaderOffset: Int
    let modified: Date?
    let unixMode: UInt16

    var id: String { "\(name)#\(localHeaderOffset)" }
    var isDirectory: Bool { name.hasSuffix("/") }
    var isSymlink: Bool { (unixMode & 0xF000) == 0xA000 }
    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(uncompressedSize), countStyle: .file)
    }
}

final class ZipArchive {
    let data: Data
    let entries: [ZipEntry]

    init(data: Data) throws {
        self.data = data
        let count = data.count
        guard count >= 22 else { throw ZipArchiveError.invalid("文件太小，不是有效的 ZIP 压缩包") }
        let maxBack = min(count, 65557)
        var eocd = -1
        var position = count - 22
        let minPosition = count - maxBack
        while position >= minPosition {
            if Self.u32(data, position) == 0x06054b50 {
                eocd = position
                break
            }
            position -= 1
        }
        guard eocd >= 0 else { throw ZipArchiveError.invalid("找不到 ZIP 目录结尾（EOCD）") }
        let totalEntries = Int(Self.u16(data, eocd + 10) ?? 0)
        let cdSize = Int(Self.u32(data, eocd + 12) ?? 0)
        let cdOffset = Int(Self.u32(data, eocd + 16) ?? 0)
        if totalEntries == 0xFFFF || cdOffset == 0xFFFFFFFF || cdSize == 0xFFFFFFFF {
            throw ZipArchiveError.invalid("暂不支持 ZIP64 压缩包")
        }
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= count else {
            throw ZipArchiveError.invalid("ZIP 中央目录损坏")
        }
        var offset = cdOffset
        var parsed: [ZipEntry] = []
        parsed.reserveCapacity(totalEntries)
        for _ in 0..<totalEntries {
            guard Self.u32(data, offset) == 0x02014b50 else {
                throw ZipArchiveError.invalid("ZIP 中央目录条目损坏")
            }
            guard let flags = Self.u16(data, offset + 8),
                  let method = Self.u16(data, offset + 10),
                  let dosTime = Self.u16(data, offset + 12),
                  let dosDate = Self.u16(data, offset + 14),
                  let crc = Self.u32(data, offset + 16),
                  let compressed = Self.u32(data, offset + 20),
                  let uncompressed = Self.u32(data, offset + 24),
                  let nameLength = Self.u16(data, offset + 28),
                  let extraLength = Self.u16(data, offset + 30),
                  let commentLength = Self.u16(data, offset + 32),
                  let unixMode = Self.u16(data, offset + 40),
                  let localOffset = Self.u32(data, offset + 42) else {
                throw ZipArchiveError.invalid("ZIP 中央目录条目损坏")
            }
            let nameStart = offset + 46
            guard nameStart + Int(nameLength) <= count else {
                throw ZipArchiveError.invalid("ZIP 条目名称越界")
            }
            let nameData = data.subdata(in: (data.startIndex + nameStart)..<(data.startIndex + nameStart + Int(nameLength)))
            let name = Self.decodeName(nameData, utf8Flag: (flags & 0x800) != 0)
            parsed.append(ZipEntry(name: name,
                                   method: Int(method),
                                   flags: flags,
                                   crc32: crc,
                                   compressedSize: Int(compressed),
                                   uncompressedSize: Int(uncompressed),
                                   localHeaderOffset: Int(localOffset),
                                   modified: Self.dosDate(dosDate, dosTime),
                                   unixMode: unixMode))
            offset = nameStart + Int(nameLength) + Int(extraLength) + Int(commentLength)
        }
        self.entries = parsed
    }

    func extract(_ entry: ZipEntry) throws -> Data {
        guard (entry.flags & 0x1) == 0 else {
            throw ZipArchiveError.invalid("加密的 ZIP 条目暂不支持：\(entry.name)")
        }
        if entry.isDirectory { return Data() }
        let limit = 512 * 1024 * 1024
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= limit else {
            throw ZipArchiveError.invalid("ZIP 条目解压后过大：\(entry.name)")
        }
        let header = entry.localHeaderOffset
        guard Self.u32(data, header) == 0x04034b50 else {
            throw ZipArchiveError.invalid("ZIP 本地文件头损坏：\(entry.name)")
        }
        guard let nameLength = Self.u16(data, header + 26),
              let extraLength = Self.u16(data, header + 28) else {
            throw ZipArchiveError.invalid("ZIP 本地文件头损坏：\(entry.name)")
        }
        let start = header + 30 + Int(nameLength) + Int(extraLength)
        let end = start + entry.compressedSize
        guard start >= 0, end <= data.count, start <= end else {
            throw ZipArchiveError.invalid("ZIP 条目数据越界：\(entry.name)")
        }
        let compressed = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
        let output: Data
        switch entry.method {
        case 0:
            output = compressed
        case 8:
            output = try Self.inflateRaw(compressed, expectedSize: entry.uncompressedSize, limit: limit)
        default:
            throw ZipArchiveError.invalid("不支持的 ZIP 压缩方式 \(entry.method)：\(entry.name)")
        }
        if !output.isEmpty {
            let actual = output.withUnsafeBytes { raw -> UInt32 in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(truncatingIfNeeded: zlib.crc32(0, base, uInt(output.count)))
            }
            if actual != entry.crc32 {
                throw ZipArchiveError.invalid("CRC 校验失败：\(entry.name)")
            }
        }
        return output
    }

    func entry(named name: String) -> ZipEntry? {
        entries.first(where: { $0.name == name }) ?? entries.first(where: { $0.name.hasSuffix("/" + name) })
    }

    private static func decodeName(_ data: Data, utf8Flag: Bool) -> String {
        if utf8Flag, let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: ViewerFileIO.gb18030) { return text }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func u16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let index = data.startIndex + offset
        return UInt16(data[index]) | (UInt16(data[index + 1]) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let index = data.startIndex + offset
        return UInt32(data[index])
            | (UInt32(data[index + 1]) << 8)
            | (UInt32(data[index + 2]) << 16)
            | (UInt32(data[index + 3]) << 24)
    }

    private static func dosDate(_ date: UInt16, _ time: UInt16) -> Date? {
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980
        let second = Int(time & 0x1F) * 2
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)
        guard day >= 1, month >= 1, month <= 12, hour < 24, minute < 60, second < 60 else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return Calendar(identifier: .gregorian).date(from: components)
    }

    private static func inflateRaw(_ input: Data, expectedSize: Int, limit: Int) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -15, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ZipArchiveError.invalid("zlib 初始化失败（\(initStatus)）")
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        output.reserveCapacity(min(max(expectedSize, 0), limit))
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let status: Int32 = input.withUnsafeBytes { inRaw -> Int32 in
            guard let base = inRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            var code: Int32 = Z_OK
            repeat {
                let produced = buffer.withUnsafeMutableBytes { outRaw -> Int in
                    guard let outBase = outRaw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    code = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    if output.count + produced > limit { return Z_MEM_ERROR }
                    output.append(contentsOf: buffer[0..<produced])
                }
                if code == Z_STREAM_END { return Z_STREAM_END }
                if code != Z_OK { return code }
                if stream.avail_in == 0 && produced == 0 { return Z_BUF_ERROR }
            } while true
        }
        guard status == Z_STREAM_END else {
            throw ZipArchiveError.invalid("ZIP 解压失败（zlib \(status)）")
        }
        return output
    }
}

// MARK: - 模型工具检查器（viewer 工具）

@MainActor
enum ViewerInspector {
    /// 模型 `viewer` 工具调用的内容摘要（不依赖界面）。
    static func inspect(entry: WorkspaceEntry, viewer: BuiltInViewer, workspace: WorkspaceManager, args: [String: Any]) -> String {
        switch viewer {
        case .text:
            return inspectText(entry, workspace: workspace, args: args)
        case .quickLook:
            return inspectQuickLook(entry, workspace: workspace)
        case .media:
            return inspectMedia(entry, workspace: workspace)
        case .hex:
            return inspectHex(entry, workspace: workspace, args: args)
        case .plist:
            return inspectPlist(entry, workspace: workspace)
        case .image:
            return inspectImage(entry, workspace: workspace)
        case .sqlite:
            return inspectSQLite(entry, workspace: workspace, args: args)
        case .web:
            return inspectWeb(entry, workspace: workspace)
        case .zip:
            return inspectZip(entry, workspace: workspace, args: args)
        }
    }

    static func recommendedViewer(for entry: WorkspaceEntry, workspace: WorkspaceManager) -> BuiltInViewer {
        if entry.path.hasPrefix("http://") || entry.path.hasPrefix("https://") { return .web }
        let header = try? workspace.read(entry.path, maxBytes: 512)
        return BuiltInViewer.recommended(name: entry.name, header: header)
    }

    private static func stringArg(_ args: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = args[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func intArg(_ args: [String: Any], _ keys: [String]) -> Int? {
        for key in keys {
            if let number = args[key] as? NSNumber { return number.intValue }
            if let value = args[key] as? Int { return value }
            if let text = args[key] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
                    if let value = Int(trimmed.dropFirst(2), radix: 16) { return value }
                }
                if let value = Int(trimmed) { return value }
            }
        }
        return nil
    }

    private static func inspectText(_ entry: WorkspaceEntry, workspace: WorkspaceManager, args: [String: Any]) -> String {
        let limit = min(max(intArg(args, ["limit", "max_chars"]) ?? 6000, 200), 20_000)
        do {
            let data = try workspace.read(entry.path, maxBytes: 300_000)
            guard let text = ViewerFileIO.decodeText(data) else {
                return "文本编辑器：\(entry.name) 不是可识别的文本编码（\(entry.sizeText)）。可用 hex 查看原始字节。"
            }
            let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
            var preview = String(text.prefix(limit))
            if text.count > limit { preview += "\n…（仅显示前 \(limit) 字，共 \(text.count) 字）" }
            return "文本编辑器：\(entry.name) · \(lines) 行 · \(text.count) 字\n\(preview)"
        } catch {
            return "文本编辑器读取失败：\(error.localizedDescription)"
        }
    }

    private static func inspectQuickLook(_ entry: WorkspaceEntry, workspace: WorkspaceManager) -> String {
        let header = (try? workspace.read(entry.path, maxBytes: 16)) ?? Data()
        let detected = BuiltInViewer.recommended(name: entry.name, header: header)
        return "快速查看：\(entry.name) · \(ViewerFileIO.kindDescription(name: entry.name)) · \(entry.sizeText)。系统 QuickLook 支持图片、PDF、Office 文档、文本等预览；文件头识别结果：\(detected.rawValue)。"
    }

    private static func inspectMedia(_ entry: WorkspaceEntry, workspace: WorkspaceManager) -> String {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let kind = BuiltInViewer.mediaExtensions.contains(ext) ? "媒体文件" : "未知媒体类型"
        let playerHint = BuiltInViewer.mediaExtensions.contains(ext) ? "可用媒体播放器打开预览。" : "系统 AVPlayer 可能不支持该格式，可尝试快速查看或终端 ffmpeg。"
        return "媒体播放器：\(entry.name) · \(kind) · \(entry.sizeText)。\(playerHint)"
    }

    private static func inspectHex(_ entry: WorkspaceEntry, workspace: WorkspaceManager, args: [String: Any]) -> String {
        let offset = max(0, intArg(args, ["offset"]) ?? 0)
        let length = min(max(intArg(args, ["length", "limit"]) ?? 128, 1), 1024)
        guard offset <= 8_000_000 else { return "十六进制编辑器：offset 过大（最多 8,000,000）。" }
        do {
            let data = try workspace.read(entry.path, maxBytes: offset + length)
            guard offset < data.count || data.isEmpty else {
                return "十六进制编辑器：\(entry.name) 只有 \(data.count) 字节。"
            }
            let slice = data.subdata(in: min(offset, data.count)..<min(offset + length, data.count))
            var output = "十六进制编辑器：\(entry.name) · \(data.count) 字节"
            if data.count >= offset + length { output += "（预览 0x\(String(format: "%X", offset)) 起 \(length) 字节）" }
            output += "\n" + HexUtil.dump(slice, baseOffset: offset, maxBytes: length)
            if let search = stringArg(args, ["search", "query"]) {
                if let needle = HexUtil.parseHex(search), !needle.isEmpty {
                    if let range = data.range(of: needle) {
                        output += "\nHex 搜索 \"\(search)\" 首次出现于 offset 0x\(String(format: "%X", range.lowerBound))（\(range.lowerBound)）"
                    } else {
                        output += "\nHex 搜索 \"\(search)\"：未找到（仅在已读取的 \(data.count) 字节内搜索）"
                    }
                } else if let range = data.range(of: Data(search.utf8)) {
                    output += "\nASCII 搜索 \"\(search)\" 首次出现于 offset 0x\(String(format: "%X", range.lowerBound))（\(range.lowerBound)）"
                } else {
                    output += "\n文本搜索 \"\(search)\"：未找到（仅在已读取的 \(data.count) 字节内搜索）"
                }
            }
            return output
        } catch {
            return "十六进制编辑器读取失败：\(error.localizedDescription)"
        }
    }

    private static func inspectPlist(_ entry: WorkspaceEntry, workspace: WorkspaceManager) -> String {
        do {
            let data = try workspace.read(entry.path, maxBytes: 16_000_000)
            let parsed = try PlistCodec.parse(data)
            var text = PlistCodec.prettyJSON(parsed.root)
            if text.count > 6000 { text = String(text.prefix(6000)) + "\n…（属性表内容已截断）" }
            return "属性表编辑器：\(entry.name) · \(parsed.binary ? "Binary plist" : "XML plist")\n\(text)"
        } catch {
            return "属性表编辑器解析失败：\(error.localizedDescription)"
        }
    }

    private static func inspectImage(_ entry: WorkspaceEntry, workspace: WorkspaceManager) -> String {
        do {
            let data = try workspace.read(entry.path, maxBytes: 64_000_000)
            guard let image = UIImage(data: data) else {
                return "图片浏览器：无法解码 \(entry.name)（\(entry.sizeText)）。可用 hex 查看文件头。"
            }
            let pixels = image.cgImage.map { "\($0.width) × \($0.height) 像素" } ?? "\(Int(image.size.width)) × \(Int(image.size.height)) pt"
            return "图片浏览器：\(entry.name) · \(pixels) · \(entry.sizeText) · 图片已成功解码，可在界面缩放查看。"
        } catch {
            return "图片浏览器读取失败：\(error.localizedDescription)"
        }
    }

    private static func inspectSQLite(_ entry: WorkspaceEntry, workspace: WorkspaceManager, args: [String: Any]) -> String {
        var tempDir: URL?
        defer {
            if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        }
        do {
            let data = try workspace.read(entry.path, maxBytes: 64_000_000)
            guard data.starts(with: Array("SQLite format 3".utf8)) || data.isEmpty else {
                return "SQLite3 编辑器：\(entry.name) 不是有效的 SQLite 数据库文件（文件头不匹配）。"
            }
            let materialized = try ViewerFileIO.materialize(data: data, name: entry.name)
            tempDir = materialized.dir
            let db = try SQLiteDatabase(url: materialized.url, readOnly: true)
            defer { db.close() }
            let tables = try db.tables()
            var lines: [String] = ["SQLite3 编辑器：\(entry.name) · \(tables.count) 个表/视图"]
            if tables.isEmpty {
                lines.append("（空数据库，没有表或视图）")
            } else {
                for table in tables.prefix(80) {
                    let count = db.tableCount(table).map { "\($0) 行" } ?? "?"
                    lines.append("- \(table)（\(count)）")
                }
            }
            if let sql = stringArg(args, ["sql", "query"]) {
                lines.append("\nSQL：\(sql)")
                do {
                    let sets = try db.run(sql, maxRows: 100)
                    if sets.isEmpty { lines.append("（无结果）") }
                    for set in sets {
                        lines.append(set.renderText(maxRows: 60, maxChars: 4000))
                    }
                } catch {
                    lines.append("SQL 失败（viewer 检查器为只读）：\(error.localizedDescription)")
                }
            }
            var text = lines.joined(separator: "\n")
            if text.count > 6000 { text = String(text.prefix(6000)) + "\n…（内容已截断）" }
            return text
        } catch {
            return "SQLite3 编辑器打开失败：\(error.localizedDescription)"
        }
    }

    private static func inspectWeb(_ entry: WorkspaceEntry, workspace: WorkspaceManager) -> String {
        if entry.path.hasPrefix("http://") || entry.path.hasPrefix("https://") {
            return "Web Viewer：网址 \(entry.path)。需要读取网页正文时请用 fetch 或 webview(action=read)；Open 会在界面中打开。"
        }
        do {
            let data = try workspace.read(entry.path, maxBytes: 2_000_000)
            guard let html = ViewerFileIO.decodeText(data) else {
                return "Web Viewer：\(entry.name) 不是可解码的网页文件。"
            }
            var title = ""
            if let regex = try? NSRegularExpression(pattern: "<title[^>]*>(.*?)</title>", options: [.caseInsensitive, .dotMatchesLineSeparators]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
               let range = Range(match.range(at: 1), in: html) {
                title = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let ext = (entry.name as NSString).pathExtension.lowercased()
            var preview = html.replacingOccurrences(of: "\n", with: " ")
            if preview.count > 1500 { preview = String(preview.prefix(1500)) + "…" }
            let titlePart = title.isEmpty ? "" : " · 标题：\(title)"
            let extPart = ext.isEmpty ? "html" : ext
            return "Web Viewer：\(entry.name) · \(extPart)\(titlePart) · \(html.count) 字\n\(preview)"
        } catch {
            return "Web Viewer 读取失败：\(error.localizedDescription)"
        }
    }

    private static func inspectZip(_ entry: WorkspaceEntry, workspace: WorkspaceManager, args: [String: Any]) -> String {
        do {
            let data = try workspace.read(entry.path, maxBytes: 64_000_000)
            let archive = try ZipArchive(data: data)
            let files = archive.entries.filter { !$0.isDirectory }
            var lines: [String] = ["ZIP 浏览器：\(entry.name) · \(archive.entries.count) 个条目（\(files.count) 个文件）"]
            for item in archive.entries.prefix(200) {
                if item.isDirectory {
                    lines.append("d \(item.name)")
                } else {
                    let method = item.method == 8 ? "deflate" : (item.method == 0 ? "store" : "method\(item.method)")
                    lines.append("f \(item.name) · \(item.sizeText) · \(method)")
                }
            }
            if archive.entries.count > 200 { lines.append("…（仅列出前 200 个条目）") }
            if let name = stringArg(args, ["entry", "file", "name"]) {
                guard let target = archive.entry(named: name) else {
                    lines.append("\n未找到条目：\(name)")
                    return lines.joined(separator: "\n")
                }
                let extracted = try archive.extract(target)
                lines.append("\n条目 \(target.name) 内容（\(extracted.count) 字节）：")
                if let text = ViewerFileIO.decodeText(extracted) {
                    var preview = String(text.prefix(3000))
                    if text.count > 3000 { preview += "\n…（已截断）" }
                    lines.append(preview)
                } else if let image = UIImage(data: extracted) {
                    lines.append("图片 \(Int(image.size.width)) × \(Int(image.size.height)) pt（\(extracted.count) 字节）")
                } else {
                    lines.append(HexUtil.dump(extracted, maxBytes: 256))
                }
            }
            var text = lines.joined(separator: "\n")
            if text.count > 6000 { text = String(text.prefix(6000)) + "\n…（内容已截断）" }
            return text
        } catch {
            return "ZIP 浏览器解析失败：\(error.localizedDescription)"
        }
    }
}
