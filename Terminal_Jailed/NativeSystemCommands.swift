import Foundation
import UIKit
import Darwin

/// System-native implementations of uname / sw_vers / hostname / id etc.
/// (used by both the in-app terminal and SSH direct commands).
enum NativeSystemCommands {
    static let commandNames: Set<String> = ["uname", "sw_vers", "hostname", "whoami", "id"]

    static func handle(name: String, args: [String]) -> String? {
        switch name {
        case "uname": return unameOutput(args)
        case "sw_vers": return swVersOutput(args)
        case "hostname": return hostnameOutput(args)
        case "whoami": return whoamiOutput(args)
        case "id": return idOutput(args)
        default: return nil
        }
    }

    static func run(line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { "|&;<>`$".contains($0) }) else { return nil }
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = tokens.first else { return nil }
        return handle(name: first, args: Array(tokens.dropFirst()))
    }

    private static func tupleString<T>(_ value: T) -> String {
        var copy = value
        return withUnsafeBytes(of: &copy) { raw in
            let chars = raw.bindMemory(to: CChar.self)
            guard let base = chars.baseAddress else { return "" }
            return String(cString: base)
        }
    }

    private struct UnameInfo {
        let sysname: String
        let nodename: String
        let release: String
        let version: String
        let machine: String
    }

    private static func unameInfo() -> UnameInfo {
        var info = utsname()
        _ = Darwin.uname(&info)
        return UnameInfo(sysname: tupleString(info.sysname),
                         nodename: tupleString(info.nodename),
                         release: tupleString(info.release),
                         version: tupleString(info.version),
                         machine: tupleString(info.machine))
    }

    static func unameOutput(_ args: [String]) -> String {
        let info = unameInfo()
        var selected = Set<Character>()
        var anyFlag = false
        for arg in args {
            if arg == "--help" || arg == "-h" {
                return "usage: uname [-amnprsv]"
            }
            if arg.hasPrefix("-") && arg.count > 1 {
                anyFlag = true
                for ch in arg.dropFirst() { selected.insert(ch) }
            }
        }
        func field(_ ch: Character) -> String? {
            switch ch {
            case "a": return nil
            case "s": return info.sysname
            case "n": return info.nodename
            case "r": return info.release
            case "v": return info.version
            case "m": return info.machine
            case "p": return "arm64"
            case "o": return "iPhoneOS"
            default: return nil
            }
        }
        if selected.contains("a") || !anyFlag {
            if !anyFlag {
                return info.sysname
            }
            return [info.sysname, info.nodename, info.release, info.version, info.machine].joined(separator: " ")
        }
        let order: [Character] = ["s", "n", "r", "v", "m", "p", "o"]
        let parts = order.filter { selected.contains($0) }.compactMap { field($0) }
        return parts.isEmpty ? info.sysname : parts.joined(separator: " ")
    }

    static func swVersOutput(_ args: [String]) -> String {
        let path = "/System/Library/CoreServices/SystemVersion.plist"
        var dict: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: path),
           let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let parsed = plist as? [String: Any] {
            dict = parsed
        }
        let productName = (dict["ProductName"] as? String) ?? "iPhone OS"
        let productVersion = (dict["ProductVersion"] as? String) ?? ProcessInfo.processInfo.operatingSystemVersionString
        let build = (dict["ProductBuildVersion"] as? String) ?? "unknown"
        let flags = Set(args.map { $0.lowercased() })
        if flags.contains("-productname") { return productName }
        if flags.contains("-productversion") { return productVersion }
        if flags.contains("-buildversion") { return build }
        if flags.contains("-productversionextra") { return "" }
        if flags.contains("-h") || flags.contains("--help") {
            return "Usage: sw_vers [-productName|-productVersion|-buildVersion]"
        }
        return """
        ProductName:    \(productName)
        ProductVersion: \(productVersion)
        BuildVersion:   \(build)
        """
    }

    static func hostnameOutput(_ args: [String]) -> String {
        ProcessInfo.processInfo.hostName
    }

    static func whoamiOutput(_ args: [String]) -> String {
        if let pw = getpwuid(getuid()) {
            return String(cString: pw.pointee.pw_name)
        }
        return "mobile"
    }

    static func idOutput(_ args: [String]) -> String {
        let uid = getuid()
        let gid = getgid()
        let user: String
        if let pw = getpwuid(uid) { user = String(cString: pw.pointee.pw_name) } else { user = "mobile" }
        let group: String
        if let gr = getgrgid(gid) { group = String(cString: gr.pointee.gr_name) } else { group = "mobile" }
        return "uid=\(uid)(\(user)) gid=\(gid)(\(group)) groups=\(gid)(\(group))"
    }
}
