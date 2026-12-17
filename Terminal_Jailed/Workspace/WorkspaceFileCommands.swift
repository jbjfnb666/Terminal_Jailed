import Foundation
import Darwin

/// 内置终端的文件修改命令实现：chmod / chown / chgrp / chflags / mkdir / rmdir /
/// touch / rm / cp / mv / ln / readlink / truncate / umask / xattr / mktemp / install。
/// 支持常用选项、递归、多路径以及符号模式；所有路径都经过 root/沙盒权限检查。
@MainActor
enum WorkspaceFileCommands {
    static func run(_ command: String, args: [String], workspace: WorkspaceManager,
                    cwd: String, home: String, resolve: (String) throws -> String) throws -> String? {
        switch command {
        case "chmod": return try chmodCmd(args, workspace: workspace, resolve: resolve)
        case "chown": return try chownCmd(args, groupOnly: false, workspace: workspace, resolve: resolve)
        case "chgrp": return try chownCmd(args, groupOnly: true, workspace: workspace, resolve: resolve)
        case "chflags": return try chflagsCmd(args, workspace: workspace, resolve: resolve)
        case "mkdir": return try mkdirCmd(args, workspace: workspace, resolve: resolve)
        case "rmdir": return try rmdirCmd(args, workspace: workspace, resolve: resolve)
        case "touch": return try touchCmd(args, workspace: workspace, resolve: resolve)
        case "rm", "sbx_rm", "unlink": return try rmCmd(args, workspace: workspace, resolve: resolve)
        case "cp": return try cpCmd(args, workspace: workspace, resolve: resolve)
        case "mv": return try mvCmd(args, workspace: workspace, resolve: resolve)
        case "ln", "link": return try lnCmd(args, command: command, workspace: workspace, resolve: resolve)
        case "readlink": return try readlinkCmd(args, workspace: workspace, resolve: resolve)
        case "truncate": return try truncateCmd(args, workspace: workspace, resolve: resolve)
        case "umask": return try umaskCmd(args)
        case "xattr": return try xattrCmd(args, workspace: workspace, resolve: resolve)
        case "mktemp": return try mktempCmd(args, cwd: cwd, workspace: workspace, resolve: resolve)
        case "install": return try installCmd(args, workspace: workspace, resolve: resolve)
        default: return nil
        }
    }

    // MARK: - Helpers

    private static func ensureWritable(_ workspace: WorkspaceManager) throws {
        guard workspace.tier.canWrite else { throw WorkspaceError.readOnly }
    }

    private static func posixError(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isSymlink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path) || isSymlink(path)
    }

    private static func statInfo(_ path: String, follow: Bool = true) -> stat? {
        var st = stat()
        let result = follow ? stat(path, &st) : lstat(path, &st)
        return result == 0 ? st : nil
    }

    private static func walk(_ path: String, recursive: Bool, body: (String) throws -> Void) throws {
        if recursive, isDirectory(path), !isSymlink(path) {
            let children = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            for child in children.sorted() {
                try walk(path + "/" + child, recursive: true, body: body)
            }
        }
        try body(path)
    }

    private static func formatMode(_ mode: UInt32) -> String {
        String(format: "%04o", mode & 0o7777)
    }

    /// 解析数字或符号模式（u+x / go-w / a=rX 等）。
    private static func applyModeSpec(_ spec: String, current: UInt32, isDirectory: Bool) -> UInt32? {
        if !spec.isEmpty, spec.allSatisfy({ $0 >= "0" && $0 <= "7" }) {
            return UInt32(spec, radix: 8)
        }
        var result = current & 0o7777
        for clause in spec.split(separator: ",", omittingEmptySubsequences: false) {
            guard !clause.isEmpty else { return nil }
            var index = clause.startIndex
            var whoU = false, whoG = false, whoO = false, whoSpecified = false
            while index < clause.endIndex {
                switch clause[index] {
                case "u": whoU = true; whoSpecified = true
                case "g": whoG = true; whoSpecified = true
                case "o": whoO = true; whoSpecified = true
                case "a": whoU = true; whoG = true; whoO = true; whoSpecified = true
                default: break
                }
                if "ugoa".contains(clause[index]) {
                    index = clause.index(after: index)
                } else {
                    break
                }
            }
            if !whoSpecified { whoU = true; whoG = true; whoO = true }
            guard index < clause.endIndex else { return nil }
            let op = clause[index]
            guard op == "+" || op == "-" || op == "=" else { return nil }
            index = clause.index(after: index)
            let permText = clause[index...]
            var bits: UInt32 = 0
            for ch in permText {
                switch ch {
                case "r":
                    if whoU { bits |= 0o400 }
                    if whoG { bits |= 0o040 }
                    if whoO { bits |= 0o004 }
                case "w":
                    if whoU { bits |= 0o200 }
                    if whoG { bits |= 0o020 }
                    if whoO { bits |= 0o002 }
                case "x":
                    if whoU { bits |= 0o100 }
                    if whoG { bits |= 0o010 }
                    if whoO { bits |= 0o001 }
                case "X":
                    if isDirectory || (result & 0o111) != 0 {
                        if whoU { bits |= 0o100 }
                        if whoG { bits |= 0o010 }
                        if whoO { bits |= 0o001 }
                    }
                case "s":
                    if whoU { bits |= 0o4000 }
                    if whoG { bits |= 0o2000 }
                case "t":
                    bits |= 0o1000
                case "u", "g", "o":
                    let shift: UInt32 = ch == "u" ? 6 : (ch == "g" ? 3 : 0)
                    let source = (result >> shift) & 0o7
                    if whoU { bits |= source << 6 }
                    if whoG { bits |= source << 3 }
                    if whoO { bits |= source }
                default:
                    return nil
                }
            }
            switch op {
            case "+":
                result |= bits
            case "-":
                result &= ~bits
            default:
                var mask: UInt32 = 0
                if whoU { mask |= 0o4700 }
                if whoG { mask |= 0o2070 }
                if whoO { mask |= 0o1007 }
                result = (result & ~mask) | bits
            }
            result &= 0o7777
        }
        return result
    }

    // MARK: - chmod

    private static func chmodCmd(_ args: [String], workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var recursive = false
        var silent = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "RfvcHLP".contains($0) }) {
                if arg.contains("R") { recursive = true }
                if arg.contains("f") { silent = true }
                continue
            }
            operands.append(arg)
        }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：chmod [-R] [-f] <mode> <path...>", en: "Usage: chmod [-R] [-f] <mode> <path...>") }
        let spec = operands[0]
        var errors: [String] = []
        var touched = 0
        for raw in operands.dropFirst() {
            do {
                let target = try resolve(raw)
                try walk(target, recursive: recursive) { path in
                    guard let st = statInfo(path, follow: false) else {
                        if !silent { errors.append("chmod: \(path): \(posixError(errno))") }
                        return
                    }
                    let current = UInt32(st.st_mode)
                    guard let newMode = applyModeSpec(spec, current: current, isDirectory: (current & 0o170000) == 0o040000) else {
                        if !silent { errors.append("chmod: 无效模式 \(spec)") }
                        return
                    }
                    if chmod(path, mode_t(newMode)) != 0 {
                        if !silent { errors.append("chmod: \(path): \(posixError(errno))") }
                    } else {
                        touched += 1
                    }
                }
            } catch {
                if !silent { errors.append("chmod: \(raw): \(error.localizedDescription)") }
            }
        }
        if !errors.isEmpty { return errors.joined(separator: "\n") }
        return "chmod \(spec): \(touched) 项"
    }

    // MARK: - chown / chgrp

    private static func resolveUser(_ text: String) -> uid_t? {
        if let numeric = UInt32(text) { return numeric }
        guard let entry = getpwnam(text) else { return nil }
        return entry.pointee.pw_uid
    }

    private static func resolveGroup(_ text: String) -> gid_t? {
        if let numeric = UInt32(text) { return numeric }
        guard let entry = getgrnam(text) else { return nil }
        return entry.pointee.gr_gid
    }

    private static func chownCmd(_ args: [String], groupOnly: Bool, workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var recursive = false
        var noFollow = false
        var silent = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "RfhvHLP".contains($0) }) {
                if arg.contains("R") { recursive = true }
                if arg.contains("h") { noFollow = true }
                if arg.contains("f") { silent = true }
                continue
            }
            operands.append(arg)
        }
        guard operands.count >= 2 else {
            return groupOnly ? L10n.pick(zh: "用法：chgrp [-R] <group> <path...>", en: "Usage: chgrp [-R] <group> <path...>") : L10n.pick(zh: "用法：chown [-R] [owner][:group] <path...>", en: "Usage: chown [-R] [owner][:group] <path...>")
        }
        let spec = operands[0]
        var uid: uid_t = uid_t.max
        var gid: gid_t = gid_t.max
        if groupOnly {
            guard let group = resolveGroup(spec) else { return "chgrp: 无效组：\(spec)" }
            gid = group
        } else if let colon = spec.firstIndex(of: ":") {
            let ownerPart = String(spec[..<colon])
            let groupPart = String(spec[spec.index(after: colon)...])
            if !ownerPart.isEmpty {
                guard let owner = resolveUser(ownerPart) else { return "chown: 无效用户：\(ownerPart)" }
                uid = owner
            }
            if !groupPart.isEmpty {
                guard let group = resolveGroup(groupPart) else { return "chown: 无效组：\(groupPart)" }
                gid = group
            }
        } else if !spec.isEmpty {
            guard let owner = resolveUser(spec) else { return "chown: 无效用户：\(spec)" }
            uid = owner
        }
        if uid == uid_t.max && gid == gid_t.max { return "chown: 缺少用户或组" }
        var errors: [String] = []
        var touched = 0
        let commandName = groupOnly ? "chgrp" : "chown"
        for raw in operands.dropFirst() {
            do {
                let target = try resolve(raw)
                try walk(target, recursive: recursive) { path in
                    let result: Int32
                    if noFollow {
                        result = lchown(path, groupOnly ? uid_t.max : uid, gid)
                    } else {
                        result = chown(path, groupOnly ? uid_t.max : uid, gid)
                    }
                    if result != 0 {
                        let code = errno
                        if !silent {
                            let hint = (code == EPERM) ? "（iOS 沙盒非 root 只能设置当前用户/组）" : ""
                            errors.append("\(commandName): \(path): \(posixError(code))\(hint)")
                        }
                    } else {
                        touched += 1
                    }
                }
            } catch {
                if !silent { errors.append("\(commandName): \(raw): \(error.localizedDescription)") }
            }
        }
        if !errors.isEmpty { return errors.joined(separator: "\n") }
        return "\(commandName) \(spec): \(touched) 项"
    }

    // MARK: - chflags

    private static let chflagTable: [(name: String, value: UInt32)] = [
        ("nodump", 0x00000001), ("uchg", 0x00000002), ("uappnd", 0x00000004),
        ("opaque", 0x00000008), ("hidden", 0x00008000), ("archived", 0x00010000),
        ("schg", 0x00020000), ("sappnd", 0x00040000), ("restricted", 0x00080000)
    ]

    private static func chflagsCmd(_ args: [String], workspace: WorkspaceManager,
                                   resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var recursive = false
        var noFollow = false
        var silent = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "Rfhv".contains($0) }) {
                if arg.contains("R") { recursive = true }
                if arg.contains("h") { noFollow = true }
                if arg.contains("f") { silent = true }
                continue
            }
            operands.append(arg)
        }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：chflags [-R] [-h] <flags> <path...>", en: "Usage: chflags [-R] [-h] <flags> <path...>") }
        let spec = operands[0]
        var setMask: UInt32 = 0
        var clearMask: UInt32 = 0
        if spec != "0" && !spec.isEmpty {
            for rawFlag in spec.split(separator: ",") {
                let name = rawFlag.lowercased()
                let clearing = name.hasPrefix("no")
                let base = clearing ? String(name.dropFirst(2)) : name
                guard let entry = chflagTable.first(where: { $0.name == base }) else {
                    return "chflags: 未知标志 \(rawFlag)"
                }
                if clearing { clearMask |= entry.value } else { setMask |= entry.value }
            }
        }
        var errors: [String] = []
        var touched = 0
        for raw in operands.dropFirst() {
            do {
                let target = try resolve(raw)
                try walk(target, recursive: recursive) { path in
                    guard let st = statInfo(path, follow: !noFollow) else {
                        if !silent { errors.append("chflags: \(path): \(posixError(errno))") }
                        return
                    }
                    let current = UInt32(st.st_flags)
                    let updated = (current & ~clearMask) | setMask
                    if chflags(path, updated) != 0 {
                        if !silent { errors.append("chflags: \(path): \(posixError(errno))") }
                    } else {
                        touched += 1
                    }
                }
            } catch {
                if !silent { errors.append("chflags: \(raw): \(error.localizedDescription)") }
            }
        }
        if !errors.isEmpty { return errors.joined(separator: "\n") }
        return "chflags \(spec): \(touched) 项"
    }

    // MARK: - mkdir / rmdir

    private static func mkdirParents(_ path: String, mode: mode_t) -> Int32 {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
            return isDir.boolValue ? 0 : -1
        }
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != "/" && parent != path {
            let rc = mkdirParents(parent, mode: 0o755)
            if rc != 0 { return rc }
        }
        if mkdir(path, mode) != 0 && errno != EEXIST { return -1 }
        return 0
    }

    private static func mkdirCmd(_ args: [String], workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var parents = false
        var mode: UInt32?
        var operands: [String] = []
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let arg = args[index]
            if !optionsEnded && arg == "--" { optionsEnded = true; index += 1; continue }
            if !optionsEnded && arg == "-p" { parents = true; index += 1; continue }
            if !optionsEnded && arg == "-v" { index += 1; continue }
            if !optionsEnded && arg == "-m", index + 1 < args.count {
                guard let parsed = UInt32(args[index + 1], radix: 8) else { return "mkdir: 无效模式 \(args[index + 1])" }
                mode = parsed; index += 2; continue
            }
            if !optionsEnded && arg.hasPrefix("-m"), arg.count > 2 {
                guard let parsed = UInt32(arg.dropFirst(2), radix: 8) else { return "mkdir: 无效模式 \(arg.dropFirst(2))" }
                mode = parsed; index += 1; continue
            }
            operands.append(arg)
            index += 1
        }
        guard !operands.isEmpty else { return L10n.pick(zh: "用法：mkdir [-p] [-m mode] <path...>", en: "Usage: mkdir [-p] [-m mode] <path...>") }
        var errors: [String] = []
        var created = 0
        for raw in operands {
            do {
                let target = try resolve(raw)
                if FileManager.default.fileExists(atPath: target) {
                    if parents && isDirectory(target) { continue }
                    errors.append("mkdir: \(target): File exists")
                    continue
                }
                let requestMode = mode_t(mode ?? 0o777)
                if parents {
                    if mkdirParents(target, mode: requestMode) != 0 {
                        errors.append("mkdir: \(target): \(posixError(errno))")
                    } else {
                        if let mode { _ = chmod(target, mode_t(mode)) }
                        created += 1
                    }
                } else {
                    if mkdir(target, requestMode) != 0 {
                        errors.append("mkdir: \(target): \(posixError(errno))")
                    } else {
                        if let mode { _ = chmod(target, mode_t(mode)) }
                        created += 1
                    }
                }
            } catch {
                errors.append("mkdir: \(raw): \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? "mkdir: \(created) 个目录" : errors.joined(separator: "\n")
    }

    private static func rmdirCmd(_ args: [String], workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var parents = false
        var operands: [String] = []
        for arg in args {
            if arg == "-p" { parents = true } else { operands.append(arg) }
        }
        guard !operands.isEmpty else { return L10n.pick(zh: "用法：rmdir [-p] <path...>", en: "Usage: rmdir [-p] <path...>") }
        var errors: [String] = []
        var touched = 0
        for raw in operands {
            do {
                var target = try resolve(raw)
                while true {
                    if rmdir(target) != 0 {
                        if touched == 0 { errors.append("rmdir: \(target): \(posixError(errno))") }
                        break
                    }
                    touched += 1
                    guard parents else { break }
                    let parent = (target as NSString).deletingLastPathComponent
                    if parent == target || parent.isEmpty || parent == "/" { break }
                    if !workspace.isAllowed(parent) { break }
                    if parent == workspace.appWorkspacePath || parent == workspace.selectedRoot?.path { break }
                    target = parent
                }
            } catch {
                errors.append("rmdir: \(raw): \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? "rmdir: \(touched) 个目录" : errors.joined(separator: "\n")
    }

    // MARK: - touch

    private static func touchCmd(_ args: [String], workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var noCreate = false
        var useReference: String?
        var operands: [String] = []
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let arg = args[index]
            if !optionsEnded && arg == "--" { optionsEnded = true; index += 1; continue }
            if !optionsEnded && arg == "-c" { noCreate = true; index += 1; continue }
            if !optionsEnded && (arg == "-r"), index + 1 < args.count {
                useReference = args[index + 1]; index += 2; continue
            }
            if !optionsEnded && arg.hasPrefix("-") && arg.count > 1 && arg != "-" {
                index += 1; continue
            }
            operands.append(arg)
            index += 1
        }
        guard !operands.isEmpty else { return L10n.pick(zh: "用法：touch [-c] [-r ref] <path...>", en: "Usage: touch [-c] [-r ref] <path...>") }
        var timestamp = Date()
        if let ref = useReference {
            do {
                let refPath = try resolve(ref)
                guard let st = statInfo(refPath) else { return "touch: \(ref): \(posixError(errno))" }
                timestamp = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
            } catch {
                return "touch: \(ref): \(error.localizedDescription)"
            }
        }
        var errors: [String] = []
        var touched = 0
        for raw in operands {
            do {
                let target = try resolve(raw)
                if !exists(target) {
                    if noCreate { continue }
                    if !FileManager.default.createFile(atPath: target, contents: nil) {
                        errors.append("touch: \(target): 无法创建文件")
                        continue
                    }
                }
                let tv = timespec(tv_sec: Int(timestamp.timeIntervalSince1970), tv_nsec: 0)
                var times = [tv, tv]
                if utimensat(AT_FDCWD, target, &times, 0) != 0 {
                    // 回退到 Foundation 更新修改时间
                    if !FileManager.default.fileExists(atPath: target) {
                        errors.append("touch: \(target): \(posixError(errno))")
                        continue
                    }
                    do {
                        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: target)
                    } catch {
                        errors.append("touch: \(target): \(error.localizedDescription)")
                        continue
                    }
                }
                touched += 1
            } catch {
                errors.append("touch: \(raw): \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? "touch: \(touched) 个文件" : errors.joined(separator: "\n")
    }

    // MARK: - rm

    private static func rmCmd(_ args: [String], workspace: WorkspaceManager,
                              resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var recursive = false
        var force = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "rRfidv".contains($0) }) {
                if arg.contains("r") || arg.contains("R") { recursive = true }
                if arg.contains("f") { force = true }
                continue
            }
            operands.append(arg)
        }
        guard !operands.isEmpty else { return L10n.pick(zh: "用法：rm [-r] [-f] <path...>", en: "Usage: rm [-r] [-f] <path...>") }
        var errors: [String] = []
        var removed = 0
        for raw in operands {
            do {
                let target = try resolve(raw)
                if raw == "/" || target == "/" { errors.append("rm: 拒绝删除根目录"); continue }
                if !exists(target) {
                    if !force { errors.append("rm: \(target): No such file or directory") }
                    continue
                }
                if isDirectory(target) && !isSymlink(target) {
                    if !recursive {
                        errors.append("rm: \(target): is a directory")
                        continue
                    }
                    try FileManager.default.removeItem(atPath: target)
                } else {
                    try FileManager.default.removeItem(atPath: target)
                }
                removed += 1
            } catch {
                if !force { errors.append("rm: \(raw): \(error.localizedDescription)") }
            }
        }
        return errors.isEmpty ? "rm: \(removed) 项" : errors.joined(separator: "\n")
    }

    // MARK: - cp / mv

    private static func copyAttributes(from source: String, to destination: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: source) else { return }
        var keep: [FileAttributeKey: Any] = [:]
        if let permissions = attrs[.posixPermissions] { keep[.posixPermissions] = permissions }
        if let modified = attrs[.modificationDate] { keep[.modificationDate] = modified }
        try? FileManager.default.setAttributes(keep, ofItemAtPath: destination)
    }

    private static func copyTree(source: String, destination: String, recursive: Bool,
                                 force: Bool, noClobber: Bool, preserve: Bool) throws {
        let fm = FileManager.default
        if isSymlink(source) {
            if exists(destination) {
                if noClobber { return }
                if !force { try fm.removeItem(atPath: destination) }
                else { try fm.removeItem(atPath: destination) }
            }
            let linkTarget = try fm.destinationOfSymbolicLink(atPath: source)
            try fm.createSymbolicLink(atPath: destination, withDestinationPath: linkTarget)
            return
        }
        var isDir: ObjCBool = false
        _ = fm.fileExists(atPath: source, isDirectory: &isDir)
        if isDir.boolValue {
            guard recursive else {
                throw NSError(domain: "cp", code: 1, userInfo: [NSLocalizedDescriptionKey: "omitting directory \(source)"])
            }
            var destinationIsDir: ObjCBool = false
            let destinationExists = fm.fileExists(atPath: destination, isDirectory: &destinationIsDir)
            if destinationExists && !destinationIsDir.boolValue {
                return // caller handles collisions
            }
            if !destinationExists {
                try fm.createDirectory(atPath: destination, withIntermediateDirectories: false)
            }
            let children = try fm.contentsOfDirectory(atPath: source).sorted()
            for child in children {
                try copyTree(source: source + "/" + child, destination: destination + "/" + child,
                             recursive: true, force: force, noClobber: noClobber, preserve: preserve)
            }
            if preserve { copyAttributes(from: source, to: destination) }
            return
        }
        if exists(destination) {
            if noClobber { return }
            if isDirectory(destination) {
                throw NSError(domain: "cp", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot overwrite directory \(destination)"])
            }
            try fm.removeItem(atPath: destination)
        }
        try fm.copyItem(atPath: source, toPath: destination)
        if preserve { copyAttributes(from: source, to: destination) }
    }

    private static func cpCmd(_ args: [String], workspace: WorkspaceManager,
                              resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var recursive = false
        var force = false
        var noClobber = false
        var preserve = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "RrfpnavHLP".contains($0) }) {
                if arg.contains("R") || arg.contains("r") || arg.contains("a") { recursive = true }
                if arg.contains("f") { force = true }
                if arg.contains("n") { noClobber = true }
                if arg.contains("p") || arg.contains("a") { preserve = true }
                continue
            }
            operands.append(arg)
        }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：cp [-R] [-f] [-p] <source...> <destination>", en: "Usage: cp [-R] [-f] [-p] <source...> <destination>") }
        let rawDest = operands.last!
        let rawSources = Array(operands.dropLast())
        var errors: [String] = []
        var copied = 0
        do {
            let dest = try resolve(rawDest)
            let destIsDir = isDirectory(dest)
            if rawSources.count > 1 && !destIsDir {
                return "cp: 目标 \(dest) 不是目录"
            }
            for rawSource in rawSources {
                do {
                    let source = try resolve(rawSource)
                    guard exists(source) else {
                        errors.append("cp: \(source): No such file or directory")
                        continue
                    }
                    let target: String
                    if destIsDir {
                        target = (dest as NSString).appendingPathComponent((source as NSString).lastPathComponent)
                    } else {
                        target = dest
                    }
                    // 目录复制到已存在目录内部；文件复制到目录/文件
                    try copyTree(source: source, destination: target, recursive: recursive,
                                 force: force, noClobber: noClobber, preserve: preserve)
                    copied += 1
                } catch {
                    errors.append("cp: \(rawSource): \(error.localizedDescription)")
                }
            }
        } catch {
            return "cp: \(rawDest): \(error.localizedDescription)"
        }
        return errors.isEmpty ? "cp: \(copied) 项 → \(rawDest)" : errors.joined(separator: "\n")
    }

    private static func mvCmd(_ args: [String], workspace: WorkspaceManager,
                              resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var force = false
        var noClobber = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "fnv".contains($0) }) {
                if arg.contains("f") { force = true }
                if arg.contains("n") { noClobber = true }
                continue
            }
            operands.append(arg)
        }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：mv [-f] [-n] <source...> <destination>", en: "Usage: mv [-f] [-n] <source...> <destination>") }
        let rawDest = operands.last!
        let rawSources = Array(operands.dropLast())
        let fm = FileManager.default
        var errors: [String] = []
        var moved = 0
        do {
            let dest = try resolve(rawDest)
            let destIsDir = isDirectory(dest)
            if rawSources.count > 1 && !destIsDir {
                return "mv: 目标 \(dest) 不是目录"
            }
            for rawSource in rawSources {
                do {
                    let source = try resolve(rawSource)
                    guard exists(source) else {
                        errors.append("mv: \(source): No such file or directory")
                        continue
                    }
                    let target = destIsDir ? (dest as NSString).appendingPathComponent((source as NSString).lastPathComponent) : dest
                    if exists(target) {
                        if noClobber { continue }
                        if isDirectory(target), !isSymlink(target), isDirectory(source), !isSymlink(source) {
                            let contents = (try? fm.contentsOfDirectory(atPath: target)) ?? []
                            if !contents.isEmpty {
                                errors.append("mv: \(target): Directory not empty")
                                continue
                            }
                        }
                        try fm.removeItem(atPath: target)
                    }
                    do {
                        try fm.moveItem(atPath: source, toPath: target)
                    } catch {
                        // 跨卷或 Hotd0g 场景回退到复制后删除
                        try copyTree(source: source, destination: target, recursive: true,
                                     force: true, noClobber: false, preserve: true)
                        try fm.removeItem(atPath: source)
                    }
                    moved += 1
                } catch {
                    errors.append("mv: \(rawSource): \(error.localizedDescription)")
                }
            }
        } catch {
            return "mv: \(rawDest): \(error.localizedDescription)"
        }
        return errors.isEmpty ? "mv: \(moved) 项 → \(rawDest)" : errors.joined(separator: "\n")
    }

    // MARK: - ln / readlink

    private static func lnCmd(_ args: [String], command: String, workspace: WorkspaceManager,
                              resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var symbolic = false
        var force = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded, arg.hasPrefix("-"), arg.count > 1,
               arg.dropFirst().allSatisfy({ "sfnviv".contains($0) }) {
                if arg.contains("s") { symbolic = true }
                if arg.contains("f") { force = true }
                continue
            }
            operands.append(arg)
        }
        if command == "link" { symbolic = false }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：ln [-s] [-f] <target> <link>（或多目标 + 目录）", en: "Usage: ln [-s] [-f] <target> <link> (or multiple targets + directory)") }
        let fm = FileManager.default
        var pairs: [(target: String, link: String)] = []
        if operands.count == 2 {
            pairs.append((operands[0], operands[1]))
        } else {
            let rawDir = operands.last!
            do {
                let dir = try resolve(rawDir)
                guard isDirectory(dir) else { return "ln: \(rawDir): 不是目录" }
                for rawTarget in operands.dropLast() {
                    let resolvedTarget = try resolve(rawTarget)
                    pairs.append((rawTarget, (dir as NSString).appendingPathComponent((resolvedTarget as NSString).lastPathComponent)))
                }
            } catch {
                return "ln: \(rawDir): \(error.localizedDescription)"
            }
        }
        var errors: [String] = []
        var linked = 0
        for pair in pairs {
            do {
                let rawTarget = pair.target
                let targetPath = try resolve(rawTarget)
                let linkPath = try resolve(pair.link)
                if exists(linkPath) {
                    if !force { errors.append("ln: \(linkPath): File exists"); continue }
                    try fm.removeItem(atPath: linkPath)
                }
                if symbolic {
                    // 保持 symlink 的字面目标值（POSIX 语义），绝对目标则解析校验。
                    let destination = rawTarget.hasPrefix("/") ? targetPath : rawTarget
                    try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
                } else {
                    try fm.linkItem(atPath: targetPath, toPath: linkPath)
                }
                linked += 1
            } catch {
                errors.append("ln: \(pair.link): \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? "ln: \(linked) 个链接" : errors.joined(separator: "\n")
    }

    private static func readlinkCmd(_ args: [String], workspace: WorkspaceManager,
                                    resolve: (String) throws -> String) throws -> String {
        var canonical = false
        var operands: [String] = []
        for arg in args {
            if arg == "-f" || arg == "-e" || arg == "-m" { canonical = true } else if arg == "-n" { continue } else { operands.append(arg) }
        }
        guard let raw = operands.first else { return L10n.pick(zh: "用法：readlink [-f] <path>", en: "Usage: readlink [-f] <path>") }
        let target = try resolve(raw)
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: target) {
            if canonical {
                return URL(fileURLWithPath: target).resolvingSymlinksInPath().path
            }
            return link
        }
        if canonical { return URL(fileURLWithPath: target).resolvingSymlinksInPath().path }
        return "readlink: \(target): Invalid argument"
    }

    // MARK: - truncate / umask

    private static func parseSize(_ text: String) -> (relative: Int, value: Int64)? {
        var body = text
        var relative = 0
        if body.hasPrefix("+") { relative = 1; body.removeFirst() }
        else if body.hasPrefix("-") { relative = -1; body.removeFirst() }
        guard !body.isEmpty else { return nil }
        var multiplier: Int64 = 1
        if let last = body.last, "KkMmGgTt".contains(last) {
            switch last {
            case "K", "k": multiplier = 1024
            case "M", "m": multiplier = 1024 * 1024
            case "G", "g": multiplier = 1024 * 1024 * 1024
            default: multiplier = 1024 * 1024 * 1024 * 1024
            }
            body.removeLast()
        }
        if body.hasSuffix("B") || body.hasSuffix("b") { body.removeLast() }
        guard let number = Int64(body), number >= 0 else { return nil }
        let (product, overflow) = number.multipliedReportingOverflow(by: multiplier)
        return overflow ? nil : (relative, product)
    }

    private static func truncateCmd(_ args: [String], workspace: WorkspaceManager,
                                    resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var noCreate = false
        var sizeSpec: (relative: Int, value: Int64)?
        var operands: [String] = []
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let arg = args[index]
            if !optionsEnded && arg == "--" { optionsEnded = true; index += 1; continue }
            if !optionsEnded && arg == "-c" { noCreate = true; index += 1; continue }
            if !optionsEnded && arg == "-s", index + 1 < args.count {
                guard let parsed = parseSize(args[index + 1]) else { return "truncate: 无效大小 \(args[index + 1])" }
                sizeSpec = parsed; index += 2; continue
            }
            if !optionsEnded && arg.hasPrefix("-s"), arg.count > 2 {
                guard let parsed = parseSize(String(arg.dropFirst(2))) else { return "truncate: 无效大小 \(arg.dropFirst(2))" }
                sizeSpec = parsed; index += 1; continue
            }
            if !optionsEnded && arg.hasPrefix("-") && arg.count > 1 { index += 1; continue }
            operands.append(arg); index += 1
        }
        guard let sizeSpec else { return L10n.pick(zh: "用法：truncate -s <size[K|M|G|T]> [-c] <path...>", en: "Usage: truncate -s <size[K|M|G|T]> [-c] <path...>") }
        guard !operands.isEmpty else { return "truncate: 缺少文件" }
        var errors: [String] = []
        var touched = 0
        for raw in operands {
            do {
                let target = try resolve(raw)
                if !exists(target) {
                    if noCreate { continue }
                    guard FileManager.default.createFile(atPath: target, contents: nil) else {
                        errors.append("truncate: \(target): 无法创建文件")
                        continue
                    }
                }
                guard let st = statInfo(target) else {
                    errors.append("truncate: \(target): \(posixError(errno))")
                    continue
                }
                var newSize = Int64(st.st_size)
                if sizeSpec.relative > 0 { newSize += sizeSpec.value }
                else if sizeSpec.relative < 0 { newSize -= sizeSpec.value }
                else { newSize = sizeSpec.value }
                if newSize < 0 { newSize = 0 }
                if Darwin.truncate(target, off_t(newSize)) != 0 {
                    errors.append("truncate: \(target): \(posixError(errno))")
                } else {
                    touched += 1
                }
            } catch {
                errors.append("truncate: \(raw): \(error.localizedDescription)")
            }
        }
        return errors.isEmpty ? "truncate: \(touched) 个文件" : errors.joined(separator: "\n")
    }

    private static func umaskCmd(_ args: [String]) throws -> String {
        if let raw = args.first {
            guard raw.allSatisfy({ $0 >= "0" && $0 <= "7" }), let value = UInt32(raw, radix: 8), value <= 0o777 else {
                return "umask: 无效掩码 \(raw)"
            }
            _ = umask(mode_t(value))
            return String(format: "%03o", value)
        }
        let current = umask(0)
        _ = umask(current)
        return String(format: "%03o", current)
    }

    // MARK: - xattr

    private static func getXattrValue(path: String, name: String) -> Data? {
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size >= 0 else { return nil }
        if size == 0 { return Data() }
        var data = Data(count: size)
        let got = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return getxattr(path, name, base, size, 0, 0)
        }
        guard got >= 0 else { return nil }
        if got < size { data.removeSubrange(got..<size) }
        return data
    }

    private static func listXattrNames(path: String) -> [String]? {
        let size = listxattr(path, nil, 0, 0)
        guard size >= 0 else { return nil }
        if size == 0 { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let got = listxattr(path, &buffer, size, 0)
        guard got >= 0 else { return nil }
        var names: [String] = []
        var start = 0
        for index in 0..<got where buffer[index] == 0 {
            if index > start {
                let bytes = buffer[start..<index].map { UInt8(bitPattern: $0) }
                if let name = String(bytes: bytes, encoding: .utf8) { names.append(name) }
            }
            start = index + 1
        }
        return names
    }

    private static func xattrCmd(_ args: [String], workspace: WorkspaceManager,
                                 resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var longFormat = false
        var clearAll = false
        var printName: String?
        var writePair: (String, String)?
        var deleteName: String?
        var operands: [String] = []
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let arg = args[index]
            if !optionsEnded && arg == "--" { optionsEnded = true; index += 1; continue }
            if !optionsEnded && arg == "-l" { longFormat = true; index += 1; continue }
            if !optionsEnded && arg == "-c" { clearAll = true; index += 1; continue }
            if !optionsEnded && arg == "-p", index + 1 < args.count { printName = args[index + 1]; index += 2; continue }
            if !optionsEnded && arg == "-d", index + 1 < args.count { deleteName = args[index + 1]; index += 2; continue }
            if !optionsEnded && arg == "-w", index + 2 < args.count {
                writePair = (args[index + 1], args[index + 2]); index += 3; continue
            }
            operands.append(arg); index += 1
        }
        guard !operands.isEmpty else { return L10n.pick(zh: "用法：xattr [-l] [-c] [-p name] [-w name value] [-d name] <file...>", en: "Usage: xattr [-l] [-c] [-p name] [-w name value] [-d name] <file...>") }
        var output: [String] = []
        for raw in operands {
            do {
                let target = try resolve(raw)
                if let writePair {
                    let name = writePair.0
                    let value = writePair.1
                    let result = value.withCString { setxattr(target, name, $0, strlen($0), 0, 0) }
                    if result != 0 { output.append("xattr: \(target): \(posixError(errno))") }
                } else if let printName {
                    guard let data = getXattrValue(path: target, name: printName) else {
                        output.append("xattr: \(target): \(printName): \(posixError(errno))")
                        continue
                    }
                    output.append(String(decoding: data, as: UTF8.self))
                } else if let deleteName {
                    if removexattr(target, deleteName, 0) != 0 {
                        output.append("xattr: \(target): \(posixError(errno))")
                    }
                } else if clearAll {
                    guard let names = listXattrNames(path: target) else {
                        output.append("xattr: \(target): \(posixError(errno))")
                        continue
                    }
                    for name in names { _ = removexattr(target, name, 0) }
                } else {
                    guard let names = listXattrNames(path: target) else {
                        output.append("xattr: \(target): \(posixError(errno))")
                        continue
                    }
                    for name in names {
                        if longFormat {
                            let data = getXattrValue(path: target, name: name) ?? Data()
                            output.append("\(name): \(String(decoding: data, as: UTF8.self))")
                        } else {
                            output.append(operands.count > 1 ? "\(target): \(name)" : name)
                        }
                    }
                }
            } catch {
                output.append("xattr: \(raw): \(error.localizedDescription)")
            }
        }
        return output.joined(separator: "\n")
    }

    // MARK: - mktemp / install

    private static func mktempCmd(_ args: [String], cwd: String, workspace: WorkspaceManager,
                                  resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var directory = false
        var templateArg: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-d" { directory = true; index += 1; continue }
            if arg == "-t", index + 1 < args.count { templateArg = args[index + 1] + ".XXXXXXXX"; index += 2; continue }
            if arg == "-u" || arg == "-q" { index += 1; continue }
            templateArg = arg
            index += 1
        }
        let tmpDir = NSTemporaryDirectory()
        var template: String
        if let templateArg {
            if templateArg.contains("/") {
                template = try resolve(templateArg)
            } else {
                template = (tmpDir as NSString).appendingPathComponent(templateArg)
            }
            if !template.hasSuffix("XXXXXX") {
                template += (template.hasSuffix(".") ? "" : ".") + "XXXXXX"
            }
        } else {
            template = (tmpDir as NSString).appendingPathComponent("tmp.XXXXXXXX")
        }
        var chars = Array(template.utf8CString)
        if directory {
            guard mkdtemp(&chars) != nil else { return "mktemp: \(template): \(posixError(errno))" }
        } else {
            let fd = mkstemp(&chars)
            guard fd >= 0 else { return "mktemp: \(template): \(posixError(errno))" }
            close(fd)
        }
        return String(cString: chars)
    }

    private static func installCmd(_ args: [String], workspace: WorkspaceManager,
                                   resolve: (String) throws -> String) throws -> String {
        try ensureWritable(workspace)
        var directoryMode = false
        var modeSpec: UInt32?
        var preserve = false
        var createLeading = false
        var operands: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-d" { directoryMode = true; index += 1; continue }
            if arg == "-p" { preserve = true; index += 1; continue }
            if arg == "-D" { createLeading = true; index += 1; continue }
            if arg == "-v" { index += 1; continue }
            if arg == "-m", index + 1 < args.count {
                guard let parsed = UInt32(args[index + 1], radix: 8) else { return "install: 无效模式 \(args[index + 1])" }
                modeSpec = parsed; index += 2; continue
            }
            if arg.hasPrefix("-m"), arg.count > 2 {
                guard let parsed = UInt32(arg.dropFirst(2), radix: 8) else { return "install: 无效模式 \(arg.dropFirst(2))" }
                modeSpec = parsed; index += 1; continue
            }
            operands.append(arg); index += 1
        }
        let fm = FileManager.default
        if directoryMode {
            guard !operands.isEmpty else { return "install: 缺少目录" }
            var errors: [String] = []
            for raw in operands {
                do {
                    let target = try resolve(raw)
                    try fm.createDirectory(atPath: target, withIntermediateDirectories: true)
                    _ = chmod(target, mode_t(modeSpec ?? 0o755))
                } catch {
                    errors.append("install: \(raw): \(error.localizedDescription)")
                }
            }
            return errors.isEmpty ? "install: \(operands.count) 个目录" : errors.joined(separator: "\n")
        }
        guard operands.count >= 2 else { return L10n.pick(zh: "用法：install [-d] [-m mode] [-p] [-D] <source...> <destination>", en: "Usage: install [-d] [-m mode] [-p] [-D] <source...> <destination>") }
        let rawDest = operands.last!
        let rawSources = Array(operands.dropLast())
        var errors: [String] = []
        var installed = 0
        do {
            let dest = try resolve(rawDest)
            let destIsDir = isDirectory(dest)
            if rawSources.count > 1 && !destIsDir { return "install: 目标 \(dest) 不是目录" }
            if createLeading && !destIsDir {
                let parent = (dest as NSString).deletingLastPathComponent
                if !parent.isEmpty { try fm.createDirectory(atPath: parent, withIntermediateDirectories: true) }
            }
            for rawSource in rawSources {
                do {
                    let source = try resolve(rawSource)
                    guard exists(source), !isDirectory(source) else {
                        errors.append("install: \(source): 不是普通文件或不存在")
                        continue
                    }
                    let target = destIsDir ? (dest as NSString).appendingPathComponent((source as NSString).lastPathComponent) : dest
                    if exists(target) { try fm.removeItem(atPath: target) }
                    try fm.copyItem(atPath: source, toPath: target)
                    _ = chmod(target, mode_t(modeSpec ?? 0o755))
                    if preserve { copyAttributes(from: source, to: target) }
                    installed += 1
                } catch {
                    errors.append("install: \(rawSource): \(error.localizedDescription)")
                }
            }
        } catch {
            return "install: \(rawDest): \(error.localizedDescription)"
        }
        return errors.isEmpty ? "install: \(installed) 个文件" : errors.joined(separator: "\n")
    }
}
