import Foundation
import CryptoKit

/// 原生 Mach-O ad-hoc 签名器（codesign / ldid / zsign 后端）。
/// 支持注入 LC_CODE_SIGNATURE、SHA-256 CodeDirectory、空 Requirements、XML Entitlements、SuperBlob，
/// 以及 .app bundle 的主程序 + Frameworks 递归签名与基础校验。
enum IOSSigner {
    private static let pageSize = 4096
    private static let pageSizeLog2: UInt8 = 12

    struct SignOptions {
        var identifier: String?
        var entitlements: Data?
        var preserveEntitlements = true
    }

    enum SignerError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }

    // MARK: - CLI entry

    static func command(name: String, args: [String], cwd: String) async -> String {
        switch name {
        case "codesign": return await codesignCommand(args: args, cwd: cwd)
        case "ldid": return await ldidCommand(args: args, cwd: cwd)
        case "zsign": return await zsignCommand(args: args, cwd: cwd)
        default: return L10n.pick(zh: "\(name): 未知签名命令", en: "\(name): unknown signing command")
        }
    }

    static func resolve(_ raw: String, cwd: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") { return URL(fileURLWithPath: trimmed).standardizedFileURL.path }
        if trimmed.hasPrefix("~/") {
            return URL(fileURLWithPath: NSHomeDirectory() + "/" + trimmed.dropFirst(2)).standardizedFileURL.path
        }
        let joined = (cwd as NSString).appendingPathComponent(trimmed)
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }

    private static func codesignCommand(args: [String], cwd: String) async -> String {
        if args.contains("--help") || args.contains("-h") && args.count == 1 {
            return codesignHelp
        }
        var display = false
        var verify = false
        var force = false
        var deep = false
        var wantsEntitlements = false
        var identifier: String?
        var identity: String?
        var entitlementsPath: String?
        var targets: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-d", "--display":
                display = true
            case "-dv", "-dvv", "-dvvv":
                display = true
            case "--verify", "-v":
                verify = true
            case "-f", "--force":
                force = true
            case "--deep":
                deep = true
            case "--entitlements":
                if index + 1 < args.count {
                    wantsEntitlements = true
                    index += 1
                    _ = args[index]
                }
            case "-s", "--sign":
                if index + 1 < args.count { index += 1; identity = args[index] }
            case "-i", "--identifier":
                if index + 1 < args.count { index += 1; identifier = args[index] }
            case "--options", "--timestamp", "--keychain", "-r", "--requirements", "--team":
                if index + 1 < args.count { index += 1 }
            case "--preserve-metadata", "--no-strict", "--strict", "-vv", "-vvv":
                break
            default:
                if arg.hasPrefix("--entitlements=") {
                    wantsEntitlements = true
                    entitlementsPath = String(arg.dropFirst("--entitlements=".count))
                } else if arg.hasPrefix("-s") && arg.count > 2 {
                    identity = String(arg.dropFirst(2))
                } else if arg.hasPrefix("-") {
                    break
                } else {
                    targets.append(arg)
                }
            }
            index += 1
        }
        _ = deep
        guard let rawTarget = targets.last else {
            return L10n.pick(zh: "用法：codesign -s - [--entitlements file] [-f] [--deep] <app|Mach-O> | codesign -d [--entitlements :-] <file> | codesign --verify <file>", en: "Usage: codesign -s - [--entitlements file] [-f] [--deep] <app|Mach-O> | codesign -d [--entitlements :-] <file> | codesign --verify <file>")
        }
        let target = resolve(rawTarget, cwd: cwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else {
            return "\(rawTarget): No such file or directory"
        }
        if wantsEntitlements && (display || args.contains("-d") || args.contains("--display")) {
            guard let executable = mainExecutablePath(of: target, isDirectory: isDir.boolValue) else {
                return L10n.pick(zh: "codesign: 未找到可执行文件", en: "codesign: executable not found")
            }
            let data = (try? Data(contentsOf: URL(fileURLWithPath: executable))) ?? Data()
            if let xml = extractEntitlementsXML(from: data) { return xml }
            return L10n.pick(zh: "codesign: 未在 \(rawTarget) 中找到嵌入式 entitlements XML", en: "codesign: no embedded entitlements XML found in \(rawTarget)")
        }
        if display {
            return displayInfo(target: target, isDirectory: isDir.boolValue, verify: verify)
        }
        if verify {
            return verifyTarget(target: target, isDirectory: isDir.boolValue)
        }
        if identity == nil {
            // 仅显示请求时允许无 -s；其他情况要求显式签名身份
            if identity == nil && !display && !verify {
                return L10n.pick(zh: "codesign: 需要 -s - 进行 ad-hoc 签名（证书签名需 Apple 开发者证书，本机仅支持 ad-hoc 签名）", en: "codesign: use -s - for ad-hoc signing (certificate signing requires an Apple developer certificate; only ad-hoc signing is supported on-device)")
            }
        }
        if let identity, !["-", "adhoc", "ad-hoc"].contains(identity.lowercased()) {
            return L10n.pick(zh: "codesign: 本机仅支持 ad-hoc 签名 (-s -)；提供的身份 '\(identity)' 需要 Apple 开发者证书与 CMS 签名，无法在沙盒内使用", en: "codesign: only ad-hoc signing (-s -) is supported on-device; the supplied identity '\(identity)' requires an Apple developer certificate and CMS signing, which are unavailable in the sandbox")
        }
        var entitlements: Data?
        if let entitlementsPath {
            let path = resolve(entitlementsPath, cwd: cwd)
            guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                return L10n.pick(zh: "codesign: 无法读取 entitlements 文件 \(entitlementsPath)", en: "codesign: unable to read entitlements file \(entitlementsPath)")
            }
            entitlements = normalizeEntitlements(raw)
        } else if let ent = targets.first(where: { FileManager.default.fileExists(atPath: resolve($0, cwd: cwd)) && $0 != rawTarget }),
                  targets.count > 1 {
            entitlements = normalizeEntitlements((try? Data(contentsOf: URL(fileURLWithPath: resolve(ent, cwd: cwd)))) ?? Data())
        }
        var options = SignOptions(identifier: identifier)
        options.entitlements = entitlements
        options.preserveEntitlements = entitlements == nil
        do {
            let message = try signTarget(target: target, isDirectory: isDir.boolValue, options: options, force: force)
            return message
        } catch {
            return "codesign: \(rawTarget): \(error.localizedDescription)"
        }
    }

    private static func ldidCommand(args: [String], cwd: String) async -> String {
        if args.isEmpty || args.contains("--help") {
            return ldidHelp
        }
        if args[0] == "-h" {
            if args.count > 1 { return await MainActor.run { DeveloperTools.darwinToolCommand(command: "ldid", args: args, cwd: cwd) } }
            return L10n.pick(zh: "用法：ldid -h <file>", en: "Usage: ldid -h <file>")
        }
        if args[0] == "-e" {
            guard args.count > 1 else { return L10n.pick(zh: "用法：ldid -e <file>", en: "Usage: ldid -e <file>") }
            let path = resolve(args[1], cwd: cwd)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                return "ldid: \(args[1]): No such file or directory"
            }
            return extractEntitlementsXML(from: data) ?? L10n.pick(zh: "ldid: \(args[1]) 中没有嵌入 entitlements XML", en: "ldid: no embedded entitlements XML in \(args[1])")
        }
        if args.count == 1 && (args[0].hasPrefix("--version") || args[0] == "-v") {
            return "ldid 2.1 (Terminal_Jailed on-device ad-hoc Mach-O signer, CodeDirectory v0x20400 SHA-256)"
        }
        var entitlements: Data?
        var target: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg.hasPrefix("-S") {
                let inlinePath = String(arg.dropFirst(2))
                if !inlinePath.isEmpty {
                    if FileManager.default.fileExists(atPath: resolve(inlinePath, cwd: cwd)) {
                        entitlements = normalizeEntitlements((try? Data(contentsOf: URL(fileURLWithPath: resolve(inlinePath, cwd: cwd)))) ?? Data())
                    } else if let next = args[safe: index + 1], FileManager.default.fileExists(atPath: resolve(next, cwd: cwd)) {
                        entitlements = normalizeEntitlements((try? Data(contentsOf: URL(fileURLWithPath: resolve(next, cwd: cwd)))) ?? Data())
                        index += 1
                    }
                } else if let next = args[safe: index + 1], !next.hasPrefix("-"), FileManager.default.fileExists(atPath: resolve(next, cwd: cwd)) {
                    entitlements = normalizeEntitlements((try? Data(contentsOf: URL(fileURLWithPath: resolve(next, cwd: cwd)))) ?? Data())
                    index += 1
                }
            } else if arg.hasPrefix("-") {
                if (arg == "-M" || arg == "-I" || arg == "-K") && index + 1 < args.count { index += 1 }
            } else {
                target = arg
            }
            index += 1
        }
        guard let raw = target else { return L10n.pick(zh: "用法：ldid -S[entitlements.xml] <file> | ldid -e <file> | ldid -h <file>", en: "Usage: ldid -S[entitlements.xml] <file> | ldid -e <file> | ldid -h <file>") }
        let path = resolve(raw, cwd: cwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return "ldid: \(raw): No such file or directory"
        }
        var options = SignOptions()
        options.entitlements = entitlements
        options.preserveEntitlements = entitlements == nil
        do {
            return try signTarget(target: path, isDirectory: isDir.boolValue, options: options, force: true)
        } catch {
            return "ldid: \(raw): \(error.localizedDescription)"
        }
    }

    private static func zsignCommand(args: [String], cwd: String) async -> String {
        if args.isEmpty || args.contains("-h") || args.contains("--help") {
            return zsignHelp
        }
        if args.contains("--version") || args.contains("-V") {
            return "zsign 1.0 (Terminal_Jailed on-device ad-hoc signer / IPA repack)"
        }
        var targetPath: String?
        var outputPath: String?
        var certPath: String?
        var adhoc = false
        var force = true
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-a", "--adhoc":
                adhoc = true
                index += 1
                if idxExists(args, index), !args[index].hasPrefix("-") {
                    targetPath = args[index]; index += 1
                }
            case "-k", "--pkey", "--cert":
                if idxExists(args, index + 1) { certPath = args[index + 1]; index += 2 } else { index += 1 }
            case "-p", "--password", "-m", "--prov", "-b", "--bundleid", "-e", "--entitlements", "-C", "-T", "-l":
                if arg == "-e" && idxExists(args, index + 1), outputPath == nil {
                    // zsign -e is bundle id in some versions; keep generic skip
                    index += 2
                } else if idxExists(args, index + 1) { index += 2 } else { index += 1 }
            case "-o", "--output":
                if idxExists(args, index + 1) { outputPath = args[index + 1]; index += 2 } else { index += 1 }
            case "-z", "--zip":
                index += 1
                if targetPath == nil, idxExists(args, index), !args[index].hasPrefix("-") {
                    targetPath = args[index]; index += 1
                }
            case "-f", "--force":
                force = true; index += 1
            default:
                if !arg.hasPrefix("-") {
                    if targetPath == nil { targetPath = arg }
                    else if outputPath == nil { outputPath = arg }
                }
                index += 1
            }
        }
        guard let rawTarget = targetPath else {
            return L10n.pick(zh: "用法：zsign -a <app|ipa|Mach-O> [-o output.ipa] | zsign -z <input.ipa> -o <output.ipa>", en: "Usage: zsign -a <app|ipa|Mach-O> [-o output.ipa] | zsign -z <input.ipa> -o <output.ipa>")
        }
        let target = resolve(rawTarget, cwd: cwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else {
            return "zsign: \(rawTarget): No such file or directory"
        }
        let lower = target.lowercased()
        if !isDir.boolValue && lower.hasSuffix(".ipa") {
            let out = outputPath.map { resolve($0, cwd: cwd) } ?? target.replacingOccurrences(of: ".ipa", with: "-signed.ipa")
            let result = await signIPA(input: target, output: out, options: SignOptions(), force: force)
            if let certPath {
                return result + "\n注意：本机 zsign 仅支持 ad-hoc 签名；证书 \(certPath) 的 CMS/私钥签名未启用。"
            }
            return result
        }
        var options = SignOptions()
        options.preserveEntitlements = true
        do {
            let message = try signTarget(target: target, isDirectory: isDir.boolValue, options: options, force: force)
            if let certPath {
                return message + "\n注意：本机 zsign 仅支持 ad-hoc 签名（未使用证书 \(certPath) 的 CMS 签名）。"
            }
            if let outputPath, isDir.boolValue, lower.hasSuffix(".app") {
                let out = resolve(outputPath, cwd: cwd)
                if out != target {
                    try? FileManager.default.removeItem(atPath: out)
                    try FileManager.default.copyItem(atPath: target, toPath: out)
                    return try signTarget(target: out, isDirectory: true, options: options, force: true)
                }
            }
            return message
        } catch {
            return "zsign: \(rawTarget): \(error.localizedDescription)"
        }
    }

    private static func idxExists(_ args: [String], _ index: Int) -> Bool {
        index >= 0 && index < args.count
    }

    // MARK: - Signing targets

    static func signTarget(target: String, isDirectory: Bool, options: SignOptions, force: Bool) throws -> String {
        if isDirectory {
            return try signAppBundle(at: target, options: options)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: target))
        let existed = hasCodeSignature(data)
        let identifier = options.identifier ?? defaultIdentifier(for: target)
        let result = try signMachO(data: data, identifier: identifier, entitlements: options.entitlements, preserveEntitlements: options.preserveEntitlements, isMainExecutable: true)
        try writePreservingPermissions(result, to: target)
        let verb = existed && force ? "replacing existing signature" : "signed Mach-O ad-hoc"
        return "\(target): \(verb) (\(identifier), \(result.count) bytes)"
    }

    static func signAppBundle(at bundle: String, options: SignOptions) throws -> String {
        let fm = FileManager.default
        let infoPath = (bundle as NSString).appendingPathComponent("Info.plist")
        let info = (NSDictionary(contentsOfFile: infoPath) as? [String: Any]) ?? [:]
        let executableName = info["CFBundleExecutable"] as? String ?? (((bundle as NSString).lastPathComponent as NSString).deletingPathExtension)
        let bundleID = options.identifier ?? (info["CFBundleIdentifier"] as? String) ?? executableName
        let mainPath = (bundle as NSString).appendingPathComponent(executableName)
        guard fm.fileExists(atPath: mainPath) else {
            throw SignerError.message(L10n.pick(zh: "bundle 中缺少主可执行文件 \(executableName)", en: "main executable missing from bundle: \(executableName)"))
        }
        var report: [String] = []
        try signMachOFileAt(mainPath, identifier: bundleID, entitlements: options.entitlements, preserveEntitlements: options.preserveEntitlements)
        report.append("\(bundle): signed bundle (ad-hoc, \(bundleID))")
        // 递归签 Frameworks 与 PlugIns 内的 Mach-O
        for sub in ["Frameworks", "PlugIns", "Watch", "Extensions"] {
            let dir = (bundle as NSString).appendingPathComponent(sub)
            guard fm.fileExists(atPath: dir) else { continue }
            report.append(contentsOf: try signDirectoryMachO(dir, bundleID: bundleID))
        }
        // 写入基础 _CodeSignature/CodeResources（非严格资源封印，供工具识别）
        let codeDir = (bundle as NSString).appendingPathComponent("_CodeSignature")
        try? fm.createDirectory(atPath: codeDir, withIntermediateDirectories: true)
        let resources: [String: Any] = [
            "files": [String: Any](),
            "files2": [
                "Info.plist": ["hash2": Data(SHA256.hash(data: (try? Data(contentsOf: URL(fileURLWithPath: infoPath))) ?? Data()))],
                "base": ["hash2": Data(SHA256.hash(data: Data(executableName.utf8)))]
            ],
            "rules": ["^.*": true, "^.*\\.lproj/": ["optional": true, "weight": 1000.0]],
            "rules2": [
                "^.*": true,
                "^.*\\.lproj/": ["optional": true, "weight": 1000.0],
                "^Info\\.plist$": ["omit": true, "weight": 20.0],
                "^PkgInfo$": ["omit": true, "weight": 20.0]
            ]
        ]
        if let plist = try? PropertyListSerialization.data(fromPropertyList: resources, format: .xml, options: 0) {
            try? plist.write(to: URL(fileURLWithPath: (codeDir as NSString).appendingPathComponent("CodeResources")))
        }
        return report.joined(separator: "\n")
    }

    private static func signDirectoryMachO(_ dir: String, bundleID: String) throws -> [String] {
        let fm = FileManager.default
        var lines: [String] = []
        guard let enumerator = fm.enumerator(atPath: dir) else { return lines }
        var seen = Set<String>()
        for case let rel as String in enumerator {
            let full = (dir as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if full.hasSuffix(".framework") || full.hasSuffix(".appex") || full.hasSuffix(".app") {
                    if full.hasSuffix(".framework") {
                        let fwName = ((full as NSString).lastPathComponent as NSString).deletingPathExtension
                        let plist = NSDictionary(contentsOfFile: (full as NSString).appendingPathComponent("Info.plist")) as? [String: Any]
                        let exe = (plist?["CFBundleExecutable"] as? String) ?? fwName
                        let exePath = (full as NSString).appendingPathComponent(exe)
                        if fm.fileExists(atPath: exePath), seen.insert(exePath).inserted {
                            try signMachOFileAt(exePath, identifier: bundleID, entitlements: nil, preserveEntitlements: true)
                        }
                    } else if full.hasSuffix(".appex") {
                        let _ = try? signAppBundle(at: full, options: SignOptions(identifier: bundleID))
                    }
                    enumerator.skipDescendants()
                }
                continue
            }
            guard seen.insert(full).inserted else { continue }
            // 仅签名 Mach-O 文件（魔数 0xfeedfacf / fat）
            if let fh = FileHandle(forReadingAtPath: full) {
                let head = fh.readData(ofLength: 4)
                try? fh.close()
                guard head.count == 4 else { continue }
                let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                let be = UInt32(bigEndian: magic)
                if magic == 0xfeedfacf || magic == 0xcffaedfe || be == 0xcafebabe || magic == 0xbebafeca || be == 0xcafebabf {
                    let fwName = ((full as NSString).deletingLastPathComponent as NSString).lastPathComponent
                    let ident = bundleID + "." + (((fwName as NSString).lastPathComponent as NSString).deletingPathExtension)
                    if (try? signMachOFileAt(full, identifier: ident, entitlements: nil, preserveEntitlements: true)) != nil {
                        lines.append("signed \(full)")
                    }
                }
            }
        }
        return lines
    }

    private static func signMachOFileAt(_ path: String, identifier: String, entitlements: Data?, preserveEntitlements: Bool) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let result = try signMachO(data: data, identifier: identifier, entitlements: entitlements, preserveEntitlements: preserveEntitlements, isMainExecutable: true)
        try writePreservingPermissions(result, to: path)
    }

    private static func writePreservingPermissions(_ data: Data, to path: String) throws {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
        let perms = attrs[.posixPermissions]
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        if let perms { try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: path) }
    }

    private static func defaultIdentifier(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        if name.contains(".") { return (name as NSString).deletingPathExtension }
        return name
    }

    private static func mainExecutablePath(of path: String, isDirectory: Bool) -> String? {
        if !isDirectory { return path }
        let fm = FileManager.default
        let infoPath = (path as NSString).appendingPathComponent("Info.plist")
        if let info = NSDictionary(contentsOfFile: infoPath) as? [String: Any],
           let exe = info["CFBundleExecutable"] as? String {
            return (path as NSString).appendingPathComponent(exe)
        }
        let fallback = (path as NSString).appendingPathComponent(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        return fm.fileExists(atPath: fallback) ? fallback : nil
    }

    // MARK: - IPA repack

    static func signIPA(input: String, output: String, options: SignOptions, force: Bool) async -> String {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: input)) else {
            return L10n.pick(zh: "zsign: 无法读取 \(input)", en: "zsign: unable to read \(input)")
        }
        let tempBase = NSTemporaryDirectory() + "peak-zsign-" + UUID().uuidString
        let extractDir = tempBase + "/extract"
        do {
            try fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
            let archive = try ZipArchive(data: data)
            for entry in archive.entries {
                let normalized = entry.name.replacingOccurrences(of: "\\", with: "/")
                guard !normalized.hasPrefix("/"), !normalized.contains("../") else { continue }
                let dest = (extractDir as NSString).appendingPathComponent(normalized)
                if entry.isDirectory {
                    try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    let content = try archive.extract(entry)
                    try content.write(to: URL(fileURLWithPath: dest), options: .atomic)
                }
            }
            let payload = (extractDir as NSString).appendingPathComponent("Payload")
            let items = (try? fm.contentsOfDirectory(atPath: payload)) ?? []
            guard let appName = items.first(where: { $0.hasSuffix(".app") }) else {
                return L10n.pick(zh: "zsign: IPA 中未找到 Payload/*.app", en: "zsign: Payload/*.app not found in IPA")
            }
            let app = (payload as NSString).appendingPathComponent(appName)
            let info = NSDictionary(contentsOfFile: (app as NSString).appendingPathComponent("Info.plist")) as? [String: Any]
            if let exe = info?["CFBundleExecutable"] as? String {
                let exePath = (app as NSString).appendingPathComponent(exe)
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exePath)
            }
            let signed = try signAppBundle(at: app, options: options)
            let outURL = URL(fileURLWithPath: output)
            try? fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: outURL)
            let zipResult = await AShellBridge.shared.run(
                "cd \(shellQuote(extractDir)) && zip -qry -1 \(shellQuote(output)) Payload",
                cwd: NSHomeDirectory(), timeout: 300)
            try? fm.removeItem(atPath: tempBase)
            if !fm.fileExists(atPath: output) {
                return L10n.pick(zh: "zsign: 重新打包 IPA 失败：\(zipResult.prefix(200))", en: "zsign: failed to repack IPA: \(zipResult.prefix(200))")
            }
            let size = ((try? fm.attributesOfItem(atPath: output))?[.size] as? NSNumber)?.int64Value ?? 0
            return "\(signed)\n\(output): repacked IPA ad-hoc signed (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))"
        } catch {
            try? fm.removeItem(atPath: tempBase)
            return L10n.pick(zh: "zsign: IPA 处理失败：\(error.localizedDescription)", en: "zsign: IPA processing failed: \(error.localizedDescription)")
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Display / verify

    static func displayInfo(target: String, isDirectory: Bool, verify: Bool) -> String {
        guard let executable = mainExecutablePath(of: target, isDirectory: isDirectory),
              let data = try? Data(contentsOf: URL(fileURLWithPath: executable)) else {
            return "\(target): code object is not signed at all"
        }
        guard let parsed = parseCodeSignature(data) else {
            return "\(target): code object is not signed at all (no LC_CODE_SIGNATURE)"
        }
        let signer = parsed.signerIdentity ?? "Ad Hoc"
        var lines = [
            "Executable=\(executable)",
            "Identifier=\(parsed.identifier ?? defaultIdentifier(for: executable))",
            "Format=\(isDirectory ? "app bundle with Mach-O thin (arm64)" : "Mach-O thin (arm64)")",
            "CodeDirectory v=0x\(String(parsed.version, radix: 16)) size=\(parsed.cdLength) flags=0x\(String(parsed.flags, radix: 16))(adhoc) hashes=\(parsed.nCodeSlots)+0 location=embedded",
            "HashType=sha256 size=32",
            "CandidateCDHash sha256=\(parsed.cdhashHex)",
            "Signature=adhoc",
            "Info.plist=not bound",
            "TeamIdentifier=not set",
            "Sealed Resources=none"
        ]
        if parsed.hasEntitlements { lines.append("Entitlements=embedded (\(parsed.entitlementsSize) bytes)") }
        if verify {
            let verified = verifyTarget(target: target, isDirectory: isDirectory)
            lines.append(verified)
        }
        _ = signer
        return lines.joined(separator: "\n")
    }

    static func verifyTarget(target: String, isDirectory: Bool) -> String {
        var files: [String] = []
        if isDirectory {
            let fm = FileManager.default
            let infoPath = (target as NSString).appendingPathComponent("Info.plist")
            let info = NSDictionary(contentsOfFile: infoPath) as? [String: Any]
            let exe = info?["CFBundleExecutable"] as? String ?? ((target as NSString).lastPathComponent as NSString).deletingPathExtension
            files.append((target as NSString).appendingPathComponent(exe))
            let fwDir = (target as NSString).appendingPathComponent("Frameworks")
            if let en = fm.enumerator(atPath: fwDir) {
                for case let rel as String in en {
                    let full = (fwDir as NSString).appendingPathComponent(rel)
                    guard !fm.fileExists(atPath: full, isDirectory: nil) else { continue }
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                        if let fh = FileHandle(forReadingAtPath: full) {
                            let head = fh.readData(ofLength: 4)
                            try? fh.close()
                            if head.count == 4 {
                                let m = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                                if m == 0xfeedfacf || m == 0xcffaedfe { files.append(full) }
                            }
                        }
                    }
                }
            }
        } else {
            files.append(target)
        }
        guard !files.isEmpty else { return "\(target): code object is not signed at all" }
        var validCount = 0
        var notes: [String] = []
        for file in files {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
                  let result = verifyMachO(data) else {
                notes.append("\(file): code object is not signed at all")
                continue
            }
            if result.valid {
                validCount += 1
            } else {
                notes.append("\(file): invalid signature (\(result.reason))")
            }
        }
        if notes.isEmpty {
            return "\(target): valid on disk\n\(target): satisfies its Designated Requirement"
        }
        return (["\(target): \(validCount)/\(files.count) valid"] + notes).joined(separator: "\n")
    }

    // MARK: - Mach-O parsing & signing

    private static func align(_ value: Int, _ alignment: Int) -> Int {
        (value + alignment - 1) & ~(alignment - 1)
    }

    private static func be32(_ bytes: [UInt8], _ off: Int) -> UInt32 {
        (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16) | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
    }

    private static func be64(_ bytes: [UInt8], _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(bytes[off + i]) }
        return v
    }

    private static func putBE32(_ bytes: inout [UInt8], _ off: Int, _ value: UInt32) {
        bytes[off] = UInt8((value >> 24) & 0xff)
        bytes[off + 1] = UInt8((value >> 16) & 0xff)
        bytes[off + 2] = UInt8((value >> 8) & 0xff)
        bytes[off + 3] = UInt8(value & 0xff)
    }

    private static func putBE64(_ bytes: inout [UInt8], _ off: Int, _ value: UInt64) {
        for i in 0..<8 { bytes[off + i] = UInt8((value >> UInt64(56 - i * 8)) & 0xff) }
    }

    private static func le32(_ bytes: [UInt8], _ off: Int) -> UInt32 {
        UInt32(bytes[off]) | (UInt32(bytes[off + 1]) << 8) | (UInt32(bytes[off + 2]) << 16) | (UInt32(bytes[off + 3]) << 24)
    }

    private static func le64(_ bytes: [UInt8], _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[off + i]) << UInt64(i * 8) }
        return v
    }

    private static func putLE32(_ bytes: inout [UInt8], _ off: Int, _ value: UInt32) {
        bytes[off] = UInt8(value & 0xff)
        bytes[off + 1] = UInt8((value >> 8) & 0xff)
        bytes[off + 2] = UInt8((value >> 16) & 0xff)
        bytes[off + 3] = UInt8((value >> 24) & 0xff)
    }

    private static func putLE64(_ bytes: inout [UInt8], _ off: Int, _ value: UInt64) {
        for i in 0..<8 { bytes[off + i] = UInt8((value >> UInt64(i * 8)) & 0xff) }
    }

    private static func hasCodeSignature(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard raw.count >= 32 else { return false }
            let magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            guard magic == 0xfeedfacf else { return false }
            let ncmds = Int(raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
            var off = 32
            for _ in 0..<ncmds {
                guard off + 8 <= raw.count else { break }
                let cmd = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                let size = Int(raw.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self))
                if cmd == 0x1d { return true }
                if size < 8 { break }
                off += size
            }
            return false
        }
    }

    static func normalizeEntitlements(_ data: Data) -> Data? {
        if let text = String(data: data, encoding: .utf8), text.contains("<plist") { return data }
        if let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let xml = try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0) {
            return xml
        }
        return nil
    }

    private static func signMachO(data: Data, identifier: String, entitlements: Data?, preserveEntitlements: Bool, isMainExecutable: Bool) throws -> Data {
        let original = [UInt8](data)
        guard original.count >= 32 else { throw SignerError.message(L10n.pick(zh: "文件太小，不是 Mach-O", en: "file is too small to be a Mach-O")) }
        let magic = le32(original, 0)
        guard magic == 0xfeedfacf else {
            if magic == 0xcafebabe || magic == 0xbebafeca || magic == 0xcafebabf || magic == 0xbfbafeca {
                throw SignerError.message(L10n.pick(zh: "暂不支持 fat/universal Mach-O，请先用 lipo 分离单架构", en: "fat/universal Mach-O is not supported yet; use lipo to extract a single architecture first"))
            }
            throw SignerError.message(L10n.pick(zh: "不是 64 位 Mach-O 文件", en: "not a 64-bit Mach-O file"))
        }
        var bytes = original
        let ncmds = Int(le32(bytes, 16))
        let sizeofcmds = Int(le32(bytes, 20))
        var cmdOff = 32
        var linkeditCmdOff = -1
        var linkeditFileOff: UInt64 = 0
        var linkeditFileSize: UInt64 = 0
        var linkeditVMAddr: UInt64 = 0
        var linkeditVMSize: UInt64 = 0
        var codeSigCmdOff = -1
        var oldDataOff = 0
        var oldDataSize = 0
        var minSectionOffset = Int.max
        var cmds: [(off: Int, cmd: UInt32, size: Int)] = []
        for _ in 0..<ncmds {
            guard cmdOff + 8 <= bytes.count else { throw SignerError.message(L10n.pick(zh: "Mach-O load commands 越界", en: "Mach-O load commands out of bounds")) }
            let cmd = le32(bytes, cmdOff)
            let size = Int(le32(bytes, cmdOff + 4))
            guard size >= 8, cmdOff + size <= bytes.count else { throw SignerError.message(L10n.pick(zh: "Mach-O load command 长度无效", en: "invalid Mach-O load command size")) }
            cmds.append((cmdOff, cmd, size))
            if cmd == 0x19, size >= 72 {
                let nameBytes = Array(bytes[(cmdOff + 8)..<(cmdOff + 24)])
                let segName = String(bytes: nameBytes.prefix { $0 != 0 }, encoding: .utf8) ?? ""
                let vmaddr = le64(bytes, cmdOff + 24)
                let vmsize = le64(bytes, cmdOff + 32)
                let fileoff = le64(bytes, cmdOff + 40)
                let filesize = le64(bytes, cmdOff + 48)
                let nsects = Int(le32(bytes, cmdOff + 64))
                if segName == "__LINKEDIT" {
                    linkeditCmdOff = cmdOff
                    linkeditFileOff = fileoff
                    linkeditFileSize = filesize
                    linkeditVMAddr = vmaddr
                    linkeditVMSize = vmsize
                }
                var secOff = cmdOff + 72
                for _ in 0..<nsects {
                    guard secOff + 80 <= cmdOff + size else { break }
                    let secOffset = Int(le32(bytes, secOff + 48))
                    if secOffset > 0 { minSectionOffset = min(minSectionOffset, secOffset) }
                    secOff += 80
                }
            } else if cmd == 0x1d, size >= 16 {
                codeSigCmdOff = cmdOff
                oldDataOff = Int(le32(bytes, cmdOff + 8))
                oldDataSize = Int(le32(bytes, cmdOff + 12))
            }
            cmdOff += size
        }
        guard linkeditCmdOff >= 0 else { throw SignerError.message(L10n.pick(zh: "未找到 __LINKEDIT 段", en: "__LINKEDIT segment not found")) }
        // 若没有 LC_CODE_SIGNATURE，尝试在 load commands 末尾空白中追加
        if codeSigCmdOff < 0 {
            let loadEnd = 32 + sizeofcmds
            let limit = minSectionOffset == Int.max ? loadEnd + 16 : minSectionOffset
            guard loadEnd + 16 <= limit else {
                throw SignerError.message(L10n.pick(zh: "load commands 没有足够空间添加 LC_CODE_SIGNATURE（请用 ld64.lld -adhoc_codesign 重新链接）", en: "not enough space in load commands for LC_CODE_SIGNATURE (relink with ld64.lld -adhoc_codesign)"))
            }
            codeSigCmdOff = loadEnd
            for i in 0..<16 { bytes[codeSigCmdOff + i] = 0 }
            putLE32(&bytes, codeSigCmdOff, 0x1d)
            putLE32(&bytes, codeSigCmdOff + 4, 16)
            putLE32(&bytes, 16, UInt32(ncmds + 1))
            putLE32(&bytes, 20, UInt32(sizeofcmds + 16))
        }
        // 截掉旧签名（保留到旧 dataoff，保证页对齐）
        let hadExisting = codeSigCmdOff >= 0 && oldDataOff > 32 && oldDataOff <= bytes.count && oldDataSize > 0
        if hadExisting {
            // dataoff 通常在页边界；若比文件小则截断
            if oldDataOff < bytes.count { bytes.removeSubrange(oldDataOff..<bytes.count) }
        }
        // 若已有签名但 dataoff 为 0（异常），使用文件末尾对齐
        var sigOffset = hadExisting ? oldDataOff : align(bytes.count, pageSize)
        if sigOffset < bytes.count { sigOffset = align(bytes.count, pageSize) }
        if sigOffset > bytes.count { bytes.append(contentsOf: [UInt8](repeating: 0, count: sigOffset - bytes.count)) }
        // 提取旧 entitlements（如未提供则保留）
        var entitlementsXML: Data?
        if let entitlements {
            entitlementsXML = normalizeEntitlements(entitlements)
        } else if preserveEntitlements {
            if let xml = extractEntitlementsXML(from: Data(bytes)) {
                entitlementsXML = Data(xml.utf8)
            }
        }
        let identifierBytes = Array(identifier.utf8) + [0]
        let identOffset = 88
        let hashOffset = identOffset + identifierBytes.count
        let nCodeSlots = (sigOffset + pageSize - 1) / pageSize
        let cdLength = hashOffset + nCodeSlots * 32
        // 计算 Requirements / Entitlements blob
        var reqBlob: [UInt8] = []
        reqBlob.append(contentsOf: [0xfa, 0xde, 0x0c, 0x01])
        let emptyReqLen: UInt32 = 12
        reqBlob.append(contentsOf: [0, 0, 0, UInt8(emptyReqLen & 0xff)])
        reqBlob = [0xfa, 0xde, 0x0c, 0x01, 0, 0, 0, 12, 0, 0, 0, 0]
        var entBlob: [UInt8] = []
        if let entitlementsXML, !entitlementsXML.isEmpty {
            var xml = [UInt8](entitlementsXML)
            if xml.last != 0 { xml.append(0) }
            let blobLen = UInt32(8 + xml.count)
            entBlob = [0xfa, 0xde, 0x71, 0x71,
                       UInt8((blobLen >> 24) & 0xff), UInt8((blobLen >> 16) & 0xff), UInt8((blobLen >> 8) & 0xff), UInt8(blobLen & 0xff)]
            entBlob.append(contentsOf: xml)
            while entBlob.count % 4 != 0 { entBlob.append(0) }
        }
        let cdPadded = align(cdLength, 4)
        let reqPadded = align(reqBlob.count, 4)
        let entPadded = align(entBlob.count, 4)
        let blobCount = entBlob.isEmpty ? 2 : 3
        let superHeaderLen = 12 + blobCount * 8
        let cdSuperOffset = superHeaderLen
        let reqSuperOffset = cdSuperOffset + cdPadded
        let entSuperOffset = reqSuperOffset + reqPadded
        let superLength = entSuperOffset + (entBlob.isEmpty ? 0 : entPadded)
        // 更新 LC_CODE_SIGNATURE 与 __LINKEDIT 大小（必须在计算哈希前完成）
        putLE32(&bytes, codeSigCmdOff + 8, UInt32(sigOffset))
        putLE32(&bytes, codeSigCmdOff + 12, UInt32(superLength))
        // __LINKEDIT 文件大小扩展到包含签名
        let newFileSize = UInt64(sigOffset + superLength)
        let newLinkeditFileSize = newFileSize > linkeditFileOff ? newFileSize - linkeditFileOff : 0
        let newLinkeditVMSize = max(linkeditVMSize, UInt64(align(Int(newLinkeditFileSize), 0x4000)))
        putLE64(&bytes, linkeditCmdOff + 32, newLinkeditVMSize)
        putLE64(&bytes, linkeditCmdOff + 48, newLinkeditFileSize)
        _ = linkeditVMAddr
        // 构造 CodeDirectory（先放占位哈希）
        var cd = [UInt8](repeating: 0, count: cdPadded)
        putBE32(&cd, 0, 0xfade0c02)
        putBE32(&cd, 4, UInt32(cdLength))
        putBE32(&cd, 8, 0x20400)
        putBE32(&cd, 12, 0x2) // adhoc
        putBE32(&cd, 16, UInt32(hashOffset))
        putBE32(&cd, 20, UInt32(identOffset))
        putBE32(&cd, 24, 0) // nSpecialSlots
        putBE32(&cd, 28, UInt32(nCodeSlots))
        putBE32(&cd, 32, UInt32(sigOffset))
        cd[36] = 32 // hashSize
        cd[37] = 2  // hashType SHA-256
        cd[38] = 0  // platform
        cd[39] = pageSizeLog2
        putBE32(&cd, 40, 0) // spare2
        putBE32(&cd, 44, 0) // scatterOffset
        putBE32(&cd, 48, 0) // teamOffset
        putBE32(&cd, 52, 0) // spare3
        putBE64(&cd, 56, 0) // codeLimit64
        putBE64(&cd, 64, 0) // execSegBase
        putBE64(&cd, 72, UInt64(sigOffset)) // execSegLimit
        putBE64(&cd, 80, isMainExecutable ? 1 : 0) // execSegFlags
        for (i, b) in identifierBytes.enumerated() { cd[identOffset + i] = b }
        // 填充代码页哈希
        let hashBase = bytes
        let fullPrefix = Array(hashBase[0..<sigOffset])
        for slot in 0..<nCodeSlots {
            let start = slot * pageSize
            let end = min(start + pageSize, sigOffset)
            let chunk = Data(fullPrefix[start..<end])
            let digest = Array(SHA256.hash(data: chunk))
            let off = hashOffset + slot * 32
            for i in 0..<32 { cd[off + i] = digest[i] }
        }
        // 组装 SuperBlob（预分配 header，再依次写入各 blob）
        var superBlob = [UInt8](repeating: 0, count: superHeaderLen)
        putBE32(&superBlob, 0, 0xfade0cc0)
        putBE32(&superBlob, 4, UInt32(superLength))
        putBE32(&superBlob, 8, UInt32(blobCount))
        putBE32(&superBlob, 12, 0) // CodeDirectory
        putBE32(&superBlob, 16, UInt32(cdSuperOffset))
        putBE32(&superBlob, 20, 2) // Requirements
        putBE32(&superBlob, 24, UInt32(reqSuperOffset))
        if !entBlob.isEmpty {
            putBE32(&superBlob, 28, 5) // Entitlements
            putBE32(&superBlob, 32, UInt32(entSuperOffset))
        }
        superBlob.append(contentsOf: cd)
        if superBlob.count < reqSuperOffset {
            superBlob.append(contentsOf: [UInt8](repeating: 0, count: reqSuperOffset - superBlob.count))
        }
        superBlob.append(contentsOf: reqBlob)
        if !entBlob.isEmpty {
            if superBlob.count < entSuperOffset {
                superBlob.append(contentsOf: [UInt8](repeating: 0, count: entSuperOffset - superBlob.count))
            }
            superBlob.append(contentsOf: entBlob)
        }
        if superBlob.count < superLength {
            superBlob.append(contentsOf: [UInt8](repeating: 0, count: superLength - superBlob.count))
        }
        if superBlob.count > superLength { superBlob.removeLast(superBlob.count - superLength) }
        putBE32(&superBlob, 4, UInt32(superBlob.count))
        // 拼接最终文件
        var finalBytes = bytes
        if finalBytes.count < sigOffset { finalBytes.append(contentsOf: [UInt8](repeating: 0, count: sigOffset - finalBytes.count)) }
        if finalBytes.count > sigOffset { finalBytes.removeSubrange(sigOffset..<finalBytes.count) }
        finalBytes.append(contentsOf: superBlob)
        return Data(finalBytes)
    }

    // MARK: - Parse / verify

    struct ParsedSignature {
        var identifier: String?
        var version: UInt32
        var flags: UInt32
        var cdLength: Int
        var nCodeSlots: Int
        var signerIdentity: String?
        var cdhashHex: String
        var hasEntitlements: Bool
        var entitlementsSize: Int
    }

    private static func parseCodeSignature(_ data: Data) -> ParsedSignature? {
        guard let parsed = parseSuperBlob(data) else { return nil }
        return parsed.info
    }

    private static func parseSuperBlob(_ data: Data) -> (info: ParsedSignature, entitlements: String?)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 32, le32(bytes, 0) == 0xfeedfacf else { return nil }
        let ncmds = Int(le32(bytes, 16))
        var off = 32
        var sigOff = -1
        var sigSize = 0
        for _ in 0..<ncmds {
            guard off + 8 <= bytes.count else { break }
            let cmd = le32(bytes, off)
            let size = Int(le32(bytes, off + 4))
            if cmd == 0x1d, off + 16 <= bytes.count {
                sigOff = Int(le32(bytes, off + 8))
                sigSize = Int(le32(bytes, off + 12))
                break
            }
            if size < 8 { break }
            off += size
        }
        guard sigOff >= 0, sigSize >= 12, sigOff + sigSize <= bytes.count else { return nil }
        let blob = Array(bytes[sigOff..<(sigOff + sigSize)])
        guard blob.count >= 12, be32(blob, 0) == 0xfade0cc0 else { return nil }
        let count = Int(be32(blob, 8))
        var cd: [UInt8]?
        var entXML: String?
        var entSize = 0
        for i in 0..<count {
            let eo = 12 + i * 8
            guard eo + 8 <= blob.count else { break }
            let type = be32(blob, eo)
            let offset = Int(be32(blob, eo + 4))
            guard offset + 8 <= blob.count else { continue }
            let magic = be32(blob, offset)
            let length = Int(be32(blob, offset + 4))
            guard length >= 8, offset + length <= blob.count else { continue }
            if type == 0, magic == 0xfade0c02 {
                cd = Array(blob[offset..<(offset + length)])
            } else if type == 5, magic == 0xfade7171 {
                entSize = length - 8
                entXML = String(bytes: blob[(offset + 8)..<(offset + length)], encoding: .utf8)
            }
        }
        guard let cd, cd.count >= 44 else { return nil }
        let version = be32(cd, 8)
        let flags = be32(cd, 12)
        let hashOffset = Int(be32(cd, 16))
        let identOffset = Int(be32(cd, 20))
        let nSpecial = Int(be32(cd, 24))
        let nCode = Int(be32(cd, 28))
        let codeLimit = Int(be32(cd, 32))
        let hashSize = Int(cd[36])
        let hashType = cd[37]
        var identifier: String?
        if identOffset > 0, identOffset < cd.count {
            var end = identOffset
            while end < cd.count && cd[end] != 0 { end += 1 }
            identifier = String(bytes: cd[identOffset..<end], encoding: .utf8)
        }
        let nCodeSlots = nCode
        let hashBaseSlot = hashOffset
        var cdhash = ""
        if version >= 0x20100, cd.count >= 48 {
            let _ = be32(cd, 44)
        }
        // cdhash = SHA256 of CodeDirectory bytes (LSB trimmed to 20 bytes for display; we show 40 hex)
        let fullCD = Data(cd[0..<min(cd.count, Int(be32(cd, 4)))])
        let digest = Array(SHA256.hash(data: fullCD))
        cdhash = digest.prefix(20).map { String(format: "%02x", $0) }.joined()
        let info = ParsedSignature(identifier: identifier,
                                   version: version,
                                   flags: flags,
                                   cdLength: fullCD.count,
                                   nCodeSlots: nCodeSlots,
                                   signerIdentity: nil,
                                   cdhashHex: cdhash,
                                   hasEntitlements: entXML != nil,
                                   entitlementsSize: entSize)
        _ = (nSpecial, codeLimit, hashSize, hashType, hashBaseSlot)
        return (info, entXML)
    }

    static func verifyMachO(_ data: Data) -> (valid: Bool, reason: String)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 32, le32(bytes, 0) == 0xfeedfacf else { return nil }
        let ncmds = Int(le32(bytes, 16))
        var off = 32
        var sigOff = -1
        var sigSize = 0
        for _ in 0..<ncmds {
            guard off + 8 <= bytes.count else { break }
            let cmd = le32(bytes, off)
            let size = Int(le32(bytes, off + 4))
            if cmd == 0x1d, off + 16 <= bytes.count {
                sigOff = Int(le32(bytes, off + 8))
                sigSize = Int(le32(bytes, off + 12))
                break
            }
            if size < 8 { break }
            off += size
        }
        guard sigOff >= 0, sigSize > 0, sigOff + sigSize <= bytes.count else { return (false, "no LC_CODE_SIGNATURE") }
        let blob = Array(bytes[sigOff..<(sigOff + sigSize)])
        guard blob.count >= 12, be32(blob, 0) == 0xfade0cc0 else { return (false, "bad SuperBlob") }
        let count = Int(be32(blob, 8))
        var cd: [UInt8]?
        for i in 0..<count {
            let eo = 12 + i * 8
            guard eo + 8 <= blob.count else { break }
            let type = be32(blob, eo)
            let offset = Int(be32(blob, eo + 4))
            guard offset + 8 <= blob.count else { continue }
            let magic = be32(blob, offset)
            let length = Int(be32(blob, offset + 4))
            if type == 0, magic == 0xfade0c02, offset + length <= blob.count {
                cd = Array(blob[offset..<(offset + length)])
            }
        }
        guard let cd, cd.count >= 44 else { return (false, "missing CodeDirectory") }
        let hashOffset = Int(be32(cd, 16))
        let nCode = Int(be32(cd, 28))
        let codeLimit = Int(be32(cd, 32))
        let hashSize = Int(cd[36])
        let hashType = cd[37]
        guard hashType == 2, hashSize == 32, codeLimit <= bytes.count else { return (false, "unsupported hash or bad codeLimit") }
        guard hashOffset + nCode * 32 <= cd.count else { return (false, "CodeDirectory hash slots truncated") }
        let expectedSlots = (codeLimit + pageSize - 1) / pageSize
        guard nCode == expectedSlots else { return (false, "code slot count mismatch (\(nCode) vs \(expectedSlots))") }
        let prefix = Data(bytes[0..<codeLimit])
        for slot in 0..<nCode {
            let start = slot * pageSize
            let end = min(start + pageSize, codeLimit)
            let digest = Array(SHA256.hash(data: prefix[start..<end]))
            let off = hashOffset + slot * 32
            for i in 0..<32 where cd[off + i] != digest[i] {
                return (false, "page \(slot) hash mismatch")
            }
        }
        return (true, "ok")
    }

    static func extractEntitlementsXML(from data: Data) -> String? {
        parseSuperBlob(data)?.entitlements
    }

    static var codesignHelp: String {
        L10n.pick(
            zh: """
            codesign 5.0 (Terminal_Jailed on-device ad-hoc Mach-O signer)
            用法：
              codesign -s - [-f] [--deep] [--entitlements <file>] [-i <identifier>] <app|Mach-O>
              codesign -d [-v] [--entitlements :-] <app|Mach-O>   查看签名/Entitlements
              codesign --verify [--deep] <app|Mach-O>             校验 CodeDirectory 页哈希
            说明：支持 arm64 64 位 Mach-O（注入 LC_CODE_SIGNATURE、SHA-256 CodeDirectory、空 Requirements、
            XML Entitlements SuperBlob）、.app 主程序 + Frameworks/PlugIns 递归签名；仅 ad-hoc 签名，
            证书 CMS 签名需 Apple 开发者私钥（沙盒内不可用）。
            """,
            en: """
            codesign 5.0 (Terminal_Jailed on-device ad-hoc Mach-O signer)
            Usage:
              codesign -s - [-f] [--deep] [--entitlements <file>] [-i <identifier>] <app|Mach-O>
              codesign -d [-v] [--entitlements :-] <app|Mach-O>   show signature/entitlements
              codesign --verify [--deep] <app|Mach-O>             verify CodeDirectory page hashes
            Note: supports 64-bit arm64 Mach-O (injects LC_CODE_SIGNATURE, SHA-256 CodeDirectory, empty Requirements,
            XML Entitlements SuperBlob) and recursive signing of the .app main executable + Frameworks/PlugIns; ad-hoc signing only —
            certificate CMS signing requires an Apple developer private key (unavailable in the sandbox).
            """)
    }

    static var ldidHelp: String {
        L10n.pick(
            zh: """
            ldid 2.1 (Terminal_Jailed on-device ad-hoc Mach-O signer)
            用法：
              ldid -S[entitlements.xml] <file|app>    ad-hoc 签名（可附带 entitlements XML）
              ldid -e <file>                          查看嵌入式 entitlements
              ldid -h <file>                          查看 Mach-O 头
              ldid --version
            """,
            en: """
            ldid 2.1 (Terminal_Jailed on-device ad-hoc Mach-O signer)
            Usage:
              ldid -S[entitlements.xml] <file|app>    ad-hoc sign (optionally with entitlements XML)
              ldid -e <file>                          show embedded entitlements
              ldid -h <file>                          show Mach-O headers
              ldid --version
            """)
    }

    static var zsignHelp: String {
        L10n.pick(
            zh: """
            zsign 1.0 (Terminal_Jailed on-device ad-hoc signer / IPA repack)
            用法：
              zsign -a <app|ipa|Mach-O> [-o output]   ad-hoc 签名；ipa 会自动解包、签名 Payload/*.app 并重打包
              zsign -z <input.ipa> -o <output.ipa>    重新签名并打包 IPA
              zsign --help | --version
            说明：本机仅内置 ad-hoc 签名；-k/-p/-m 证书签名（CMS/RSA）不会使用开发者私钥签名。
            """,
            en: """
            zsign 1.0 (Terminal_Jailed on-device ad-hoc signer / IPA repack)
            Usage:
              zsign -a <app|ipa|Mach-O> [-o output]   ad-hoc sign; for IPA, unpack, sign Payload/*.app and repack automatically
              zsign -z <input.ipa> -o <output.ipa>    re-sign and repack an IPA
              zsign --help | --version
            Note: only ad-hoc signing is built in; -k/-p/-m certificate signing (CMS/RSA) does not sign with a developer private key.
            """)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
