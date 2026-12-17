import Foundation
import Observation
import CryptoKit
import UIKit

@_silgen_name("_NSGetEnviron")
private func peakNSGetEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>

@MainActor
@Observable
final class TerminalSession {
    var cwd: String
    var transcript: String = ""
    var history: [String] = []
    var busy = false
    var webEnabled: () -> Bool = { false }

    private let workspace: WorkspaceManager
    private let skills: SkillStore
    private var rawLine = ""
    private var activeControl: AShellRunControl?
    private var livePumpTask: Task<Void, Never>?
    private var streamedCurrentRun = false
    private(set) var runningCommand: String?
    var canInterrupt: Bool { busy && activeControl != nil }

    static let isDeveloper: Bool = {
#if TERMINAL_JAILED_DEVELOPER
        return true
#else
        return false
#endif
    }()

    private static let developerCommands: Set<String> = [
        "xxd", "hexdump", "base64", "sha256", "df", "date", "uname", "whoami", "id",
        "neofetch", "search", "websearch", "fetch", "curl", "skill", "agent",
        "wc", "sort", "uniq", "tree", "du", "chmod", "sed", "ln", "readlink",
        "top", "kill", "sudo"
    ]

    init(workspace: WorkspaceManager, skills: SkillStore) {
        self.workspace = workspace
        self.skills = skills
        self.cwd = workspace.selectedRoot?.path ?? workspace.appWorkspacePath
        // ensurePrefix 改为首次执行终端命令时懒初始化，避免占用 App 启动主线程。
    }

    private var homePath: String {
        workspace.selectedRoot?.path ?? workspace.appWorkspacePath
    }

    var prompt: String {
        let home = homePath
        if cwd == home { return "~" }
        if cwd.hasPrefix(home + "/") { return "~" + cwd.dropFirst(home.count) }
        return cwd
    }

    /// 切换默认 root 目录后，让终端从该目录开始。
    func syncWorkingDirectory() {
        cwd = homePath
    }

    func clear() {
        transcript = ""
        history.removeAll()
    }

    /// Startup for a freshly opened terminal window: banner + cd to root + one ls.
    func runStartup() async {
        cwd = workspace.appWorkspacePath
        let hint = L10n.pick(
            zh: "Terminal_Jailed · 输入 help 查看常用命令，输入 helpall 输出全部可用的命令",
            en: "Terminal_Jailed · type help for common commands, helpall for all available commands")
        appendNotice(hint)
        _ = await run("ls")
    }

    /// Ctrl+C：请求中断当前正在运行的终端命令。
    func interruptCurrent() {
        guard busy, let control = activeControl else { return }
        EngineLog.shared.add("TERMINAL interrupt \(runningCommand ?? "")")
        control.interrupt()
    }

    /// 强制终止当前进程（SIGKILL 级）。
    func forceTerminateCurrent() {
        guard busy, let control = activeControl else { return }
        EngineLog.shared.add("TERMINAL force kill \(runningCommand ?? "")")
        control.forceKill()
    }

    private func appendTranscriptText(_ text: String) {
        guard !text.isEmpty else { return }
        transcript += text
        if transcript.count > 240_000 {
            transcript = String(transcript.suffix(200_000))
        }
    }

    /// 统一处理超时：nil、<= 0、非有限值均表示不设置超时。
    nonisolated static func normalizedTimeout(_ value: TimeInterval?) -> TimeInterval? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    struct TimeoutInvocation {
        let timeout: TimeInterval?
        let command: String
        let error: String?
    }

    /// 词法扫描下一个 token（支持单/双引号与反斜杠转义），返回 token 与结束位置。
    nonisolated private static func scanToken(in text: String, from start: String.Index) -> (value: String, end: String.Index)? {
        var index = start
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
        guard index < text.endIndex else { return nil }
        var value = ""
        var quote: Character?
        var escaped = false
        var cursor = index
        while cursor < text.endIndex {
            let char = text[cursor]
            if escaped {
                value.append(char)
                escaped = false
                cursor = text.index(after: cursor)
                continue
            }
            if char == "\\" && quote != "'" {
                escaped = true
                cursor = text.index(after: cursor)
                continue
            }
            if let q = quote {
                if char == q { quote = nil } else { value.append(char) }
                cursor = text.index(after: cursor)
                continue
            }
            if char == "'" || char == "\"" {
                quote = char
                cursor = text.index(after: cursor)
                continue
            }
            if char.isWhitespace { break }
            value.append(char)
            cursor = text.index(after: cursor)
        }
        return (value, cursor)
    }

    /// 解析 timeout 时长：纯秒数（可为小数），支持 s/m/h/d 后缀，无上限。
    nonisolated static func parseTimeoutDuration(_ raw: String) -> TimeInterval? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        var multiplier: Double = 1
        if let last = text.last, last.isLetter {
            switch last {
            case "s": multiplier = 1
            case "m": multiplier = 60
            case "h": multiplier = 3600
            case "d": multiplier = 86400
            default: return nil
            }
            text.removeLast()
        }
        guard let value = Double(text), value.isFinite, value >= 0 else { return nil }
        let result = value * multiplier
        guard result.isFinite else { return nil }
        return result >= 0 ? result : nil
    }

    /// 识别行首的 `timeout [OPTION] DURATION COMMAND [ARG]...`；非 timeout 行返回 nil。
    nonisolated static func parseTimeoutInvocation(_ line: String) -> TimeoutInvocation? {
        var cursor = line.startIndex
        guard let first = scanToken(in: line, from: cursor), first.value.lowercased() == "timeout" else {
            return nil
        }
        cursor = first.end
        while let token = scanToken(in: line, from: cursor) {
            cursor = token.end
            let value = token.value
            if value == "--help" || value == "-h" {
                return TimeoutInvocation(timeout: nil, command: line, error: "help")
            }
            if value == "--" { continue }
            if value.hasPrefix("-") && value != "-" {
                switch value {
                case "-s", "--signal", "-k", "--kill-after":
                    guard scanToken(in: line, from: cursor) != nil else {
                        return TimeoutInvocation(timeout: nil, command: line, error: "\(value) requires an argument")
                    }
                    cursor = scanToken(in: line, from: cursor)!.end
                    continue
                case "-v", "--verbose", "--preserve-status", "--foreground":
                    continue
                default:
                    if value.hasPrefix("--signal=") || value.hasPrefix("--kill-after=") || value.hasPrefix("-s") || value.hasPrefix("-k") {
                        continue
                    }
                    return TimeoutInvocation(timeout: nil, command: line, error: "invalid option '\(value)'")
                }
            }
            guard let seconds = parseTimeoutDuration(value) else {
                return TimeoutInvocation(timeout: nil, command: line, error: "invalid duration '\(value)'")
            }
            let remaining = line[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !remaining.isEmpty else {
                return TimeoutInvocation(timeout: nil, command: line, error: "missing command")
            }
            return TimeoutInvocation(timeout: seconds > 0 ? seconds : nil, command: remaining, error: nil)
        }
        return TimeoutInvocation(timeout: nil, command: line, error: "missing duration and command")
    }

    nonisolated static func timeoutUsage() -> String {
        L10n.pick(
            zh: "用法：timeout [选项] <秒数> <命令> [参数...]\n  -s/--signal <信号>  超时发送的信号（兼容选项）\n  秒数支持小数与 s/m/h/d 后缀，不设上限；0 表示不超时。终端默认不设置 timeout。",
            en: "Usage: timeout [OPTION] <seconds> COMMAND [ARG]...\n  -s/--signal SIGNAL  signal to send on timeout (compatible option)\n  Seconds accept decimals and s/m/h/d suffixes with no upper limit; 0 disables timeout. The terminal has no timeout by default.")
    }

    func run(_ raw: String, cwd override: String? = nil, timeout: TimeInterval? = nil) async -> String {
        let previous = cwd
        if let override {
            do {
                cwd = try resolve(override)
            } catch {
                return L10n.t("cwd 无效：\(error.localizedDescription)")
            }
        }
        defer { if override != nil { cwd = previous } }
        let original = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return "" }
        history.append(original)
        let prefix = "\(prompt) $ \(original)\n"
        transcript += prefix
        busy = true
        runningCommand = original
        defer {
            livePumpTask?.cancel()
            livePumpTask = nil
            activeControl = nil
            runningCommand = nil
            busy = false
        }
        var line = original
        var effectiveTimeout = Self.normalizedTimeout(timeout)
        if let invocation = Self.parseTimeoutInvocation(original) {
            if let error = invocation.error {
                let output = error == "help"
                    ? Self.timeoutUsage()
                    : "timeout: \(error)\n" + Self.timeoutUsage()
                transcript += output.hasSuffix("\n") ? output : output + "\n"
                return output
            }
            line = invocation.command
            if let lineTimeout = Self.normalizedTimeout(invocation.timeout) {
                effectiveTimeout = effectiveTimeout.map { min($0, lineTimeout) } ?? lineTimeout
            }
        }
        rawLine = line
        let control = AShellRunControl()
        activeControl = control
        streamedCurrentRun = false
        livePumpTask?.cancel()
        livePumpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 55_000_000)
                guard !Task.isCancelled else { break }
                let chunk = control.drainLive()
                guard let self else { break }
                if !chunk.isEmpty {
                    self.streamedCurrentRun = true
                    self.appendTranscriptText(chunk)
                }
            }
        }
        let output: String
        #if TERMINAL_JAILED_DEVELOPER
        if Self.shouldUseShell(line), AShellBridge.shared.isAvailable {
            output = await AShellBridge.shared.run("dash -c " + Self.shellQuote(line),
                                                   cwd: cwd, timeout: effectiveTimeout, control: control)
        } else {
            output = await execute(line, timeout: effectiveTimeout, control: control)
        }
        #else
        output = await execute(line, timeout: effectiveTimeout, control: control)
        #endif
        livePumpTask?.cancel()
        livePumpTask = nil
        let remaining = control.drainLive()
        if !remaining.isEmpty {
            streamedCurrentRun = true
            appendTranscriptText(remaining)
        }
        if streamedCurrentRun {
            if !transcript.hasSuffix("\n") { transcript += "\n" }
        } else if !output.isEmpty {
            appendTranscriptText(output.hasSuffix("\n") ? output : output + "\n")
        }
        if transcript.count > 240_000 {
            transcript = String(transcript.suffix(200_000))
        }
        return output
    }

    func appendNotice(_ text: String) {
        appendTranscriptText(text + "\n")
    }

    // MARK: - Execution

    #if TERMINAL_JAILED_DEVELOPER
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 带管道/重定向/通配符/变量展开等 shell 语法的行交给 a-Shell 的 sh。
    private static func shouldUseShell(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let first = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)?.lowercased() ?? ""
        let protected: Set<String> = [
            "pkg", "apt", "apt-get", "apt-cache", "dpkg", "dpkg-deb", "termenv", "pkg-ashell", "apkg",
            "sqlite3", "nmap", "speedtest-cli", "speedtest", "nc", "ncat", "git", "gawk",
            "bash", "zsh", "sh", "dash", "ashell"
        ]
        if protected.contains(first) { return false }
        let meta = ["|", "&&", "||", ";", ">", "<", "$", "`", "*", "?", "~", "#"]
        return meta.contains { trimmed.contains($0) }
    }
    #endif

    private func execute(_ line: String, timeout: TimeInterval?, control: AShellRunControl? = nil) async -> String {
        var tokens = Self.tokenize(line)
        guard let command = tokens.first else { return "" }
        tokens.removeFirst()

        var redirect: (target: String, append: Bool)? = nil
        if let index = tokens.firstIndex(where: { $0 == ">" || $0 == ">>" }), index + 1 < tokens.count {
            redirect = (tokens[index + 1], tokens[index] == ">>")
            tokens.removeSubrange(index...(index + 1))
        }

        do {
            #if TERMINAL_JAILED_DEVELOPER
            if let handled = await DeveloperTools.run(command: command.lowercased(),
                                                      args: tokens,
                                                      cwd: cwd,
                                                      workspace: workspace,
                                                      rawLine: rawLine,
                                                      timeout: timeout,
                                                      control: control) {
                return handled
            }
            #endif
            var output = try await executeCommand(command.lowercased(), tokens, timeout: timeout, control: control)
            if let redirect {
                let path = try resolve(redirect.target)
                if redirect.append {
                    let old = (try? workspace.read(path, maxBytes: 4_000_000)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    try workspace.write(path, data: Data((old + output).utf8))
                } else {
                    try workspace.write(path, data: Data(output.utf8))
                }
                output = L10n.t("写入 \(path)（\(output.utf8.count) 字节）")
            }
            return output
        } catch {
            return "\(command): \(error.localizedDescription)"
        }
    }

    private func executeCommand(_ command: String, _ args: [String], timeout: TimeInterval? = nil, control: AShellRunControl? = nil) async throws -> String {
        if !Self.isDeveloper && Self.developerCommands.contains(command) {
            return L10n.t("\(command) 仅在 Developer 版终端提供")
        }
        if let handled = try WorkspaceFileCommands.run(command, args: args, workspace: workspace,
                                                       cwd: cwd, home: homePath,
                                                       resolve: { try self.resolve($0) }) {
            return handled
        }
        switch command {
        case "help", "?":
            return helpText
        case "helpall", "commands":
            return PeakCommandPaths.helpAllText()
        case "clear":
            transcript = ""
            return ""
        case "pwd":
            return cwd
        case "cd":
            let target = try resolve(args.first ?? workspace.appWorkspacePath)
            _ = try workspace.list(target)
            cwd = target
            return "cd \(target)"
        case "ls", "sbx_ls":
            return try listCommand(args)
        case "cat", "sbx_cat":
            guard let path = args.first else { return L10n.t("用法：cat <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 400_000)
            return String(decoding: data, as: UTF8.self)
        case "head", "tail":
            var count = 10
            var path: String?
            var index = 0
            while index < args.count {
                if args[index] == "-n", index + 1 < args.count {
                    count = Int(args[index + 1]) ?? count
                    index += 2
                    continue
                }
                path = args[index]
                index += 1
            }
            guard let path else { return L10n.t("用法：\(command) [-n N] <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 1_000_000)
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            let slice = command == "head" ? lines.prefix(count) : lines.suffix(count)
            return slice.joined(separator: "\n")
        case "grep":
            var ignoreCase = false
            var pattern: String?
            var path: String?
            for arg in args {
                if arg == "-i" { ignoreCase = true }
                else if pattern == nil { pattern = arg }
                else if path == nil { path = arg }
            }
            guard let pattern, let path else { return L10n.t("用法：grep [-i] <pattern> <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 1_000_000)
            let text = String(decoding: data, as: UTF8.self)
            let needle = ignoreCase ? pattern.lowercased() : pattern
            let hits = text.split(separator: "\n", omittingEmptySubsequences: false).filter {
                ignoreCase ? $0.lowercased().contains(needle) : $0.contains(pattern)
            }
            return hits.joined(separator: "\n")
        case "find":
            var path: String?
            var query: String?
            var index = 0
            while index < args.count {
                if args[index] == "-name", index + 1 < args.count {
                    query = args[index + 1]
                    index += 2
                    continue
                }
                if path == nil { path = args[index] } else if query == nil { query = args[index] }
                index += 1
            }
            let target = try resolve(path ?? cwd)
            guard let query else { return L10n.t("用法：find <path> [-name <pattern>]") }
            let hits = try workspace.search(target, query: query)
            return L10n.t("找到 \(hits.count) 项\n") + hits.prefix(120).map(\.path).joined(separator: "\n")
        case "stat":
            guard let path = args.first else { return L10n.t("用法：stat <path>") }
            let target = try resolve(path)
            guard let stat = workspace.stat(target) else { return L10n.t("无法读取 \(target)") }
            return stat.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        case "mkdir":
            guard let path = args.last else { return L10n.t("用法：mkdir <path>") }
            try workspace.mkdir(try resolve(path))
            return L10n.t("创建 \(path)")
        case "touch":
            guard let path = args.first else { return L10n.t("用法：touch <path>") }
            let target = try resolve(path)
            if (try? workspace.read(target, maxBytes: 1)) == nil {
                try workspace.write(target, data: Data())
            }
            return "touch \(target)"
        case "rm", "sbx_rm":
            guard let path = args.last else { return L10n.t("用法：rm <path>") }
            try workspace.remove(try resolve(path))
            return L10n.t("删除 \(path)")
        case "cp":
            guard args.count >= 2 else { return L10n.t("用法：cp <src> <dst>") }
            let src = try resolve(args[0])
            let dst = try resolve(args[1])
            let data = try workspace.read(src, maxBytes: 8_000_000)
            try workspace.write(dst, data: data)
            return L10n.t("复制 \(src) → \(dst)")
        case "mv":
            guard args.count >= 2 else { return L10n.t("用法：mv <src> <dst>") }
            let src = try resolve(args[0])
            let dst = try resolve(args[1])
            let data = try workspace.read(src, maxBytes: 8_000_000)
            try workspace.write(dst, data: data)
            try workspace.remove(src)
            return L10n.t("移动 \(src) → \(dst)")
        case "echo":
            return args.joined(separator: " ")
        case "write", "sbx_write":
            guard args.count >= 2 else { return L10n.t("用法：write <path> <text>") }
            let path = try resolve(args[0])
            let text = args.dropFirst().joined(separator: " ")
            try workspace.write(path, data: Data(text.utf8))
            return L10n.t("写入 \(path)（\(text.utf8.count) 字节）")
        case "append":
            guard args.count >= 2 else { return L10n.t("用法：append <path> <text>") }
            let path = try resolve(args[0])
            let old = (try? workspace.read(path, maxBytes: 4_000_000)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let text = args.dropFirst().joined(separator: " ")
            try workspace.write(path, data: Data((old + text).utf8))
            return L10n.t("追加 \(path)")
        case "xxd", "hexdump":
            guard let path = args.first else { return L10n.t("用法：xxd <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 4096)
            return data.enumerated().map { String(format: "%04x  %02x", $0.offset, $0.element) }.joined(separator: "\n")
        case "base64":
            guard let path = args.first else { return L10n.t("用法：base64 <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 1_000_000)
            return data.base64EncodedString()
        case "sha256":
            guard let path = args.first else { return L10n.t("用法：sha256 <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 32_000_000)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "df":
            let free = ModelStore.freeDiskBytes()
            return L10n.t("可用存储：\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))")
        case "date":
            return DateFormatter.localizedString(from: Date(), dateStyle: .full, timeStyle: .medium)
        case "uname", "sw_vers", "hostname", "whoami", "id":
            return NativeSystemCommands.handle(name: command, args: args) ?? command
        case "neofetch":
            return """
            Terminal_Jailed · iOS
            Device: \(Hardware.marketingName) (\(Hardware.deviceIdentifier))
            OS: \(Hardware.osVersion)
            GPU: \(Hardware.metalName)
            Memory: \(Hardware.formatGB(Hardware.physicalGB)) (available \(Hardware.formatGB(Hardware.availableGB())))
            Tier: \(workspace.tier.title)
            Roots: \(workspace.roots.count)
            """
        case "which":
            return whichCommand(args)
        case "env", "printenv":
            return await envCommand(command, args: args, timeout: timeout, control: control)
        case "ps":
            let filter = args.first { arg in
                !arg.hasPrefix("-") && arg.lowercased() != "aux"
            }
            return await SystemProcessTools.psOutput(filter: filter)

        case "top":
            if !Self.isDeveloper {
                return L10n.t("top 仅在 Developer 版终端提供")
            }
            return await SystemProcessTools.topOutput()

        case "kill", "sudo":
            return L10n.t("iOS 沙盒不提供 kill/sudo；进程信息可用 ps。")
        case "search", "websearch":
            guard webEnabled() else { return L10n.t("联网未开启") }
            let query = args.joined(separator: " ")
            guard !query.isEmpty else { return L10n.t("用法：search <query>") }
            let hits = try await WebTools.search(query, limit: 5)
            return WebTools.format(hits)
        case "fetch", "curl":
            guard webEnabled() else { return L10n.t("联网未开启") }
            guard let raw = args.first, let url = URL(string: raw) else { return L10n.t("用法：fetch <url>") }
            let page = try await WebTools.fetch(url)
            return "\(page.title)\n\(url.absoluteString)\n\n\(page.text)"
        case "skill":
            guard let name = args.first else {
                return skills.skills.map { "\($0.name): \($0.description)" }.joined(separator: "\n")
            }
            guard let skill = skills.skill(named: name) else { return L10n.t("未找到 Skill：\(name)") }
            return "# \(skill.name)\n\(String(skill.content.prefix(8000)))"
        case "agent":
            return L10n.t("终端不支持递归启动 Agent。")
        case "sbxhelp":
            return helpText
        case "sbx_status":
            return L10n.t("\(workspace.tier.title) · \(workspace.engineSummary)\n根：")
                + workspace.roots.map(\.path).joined(separator: "\n")
        case "sbx_containers":
            return try await executeCommand("ls", ["/private/var/mobile/Containers/Data/Application"])
        case "sbx_sysgroups":
            return try await executeCommand("ls", ["/var/containers/Shared/SystemGroup"])
        case "sbx_grant":
            guard let path = args.first else { return L10n.t("用法：sbx_grant <path>") }
            return try workspace.grant(path: path)
        case "sbx_release":
            return L10n.t("沙盒扩展句柄由 WorkspaceManager 持有，切换档位或重启 App 时释放。")
        case "sbx_probe", "sbx_paths", "roots":
            return workspace.roots.map {
                "\($0.name) [\($0.engine.label)] \($0.path)\($0.readOnly ? " (ro)" : "")"
            }.joined(separator: "\n")
        case "sbx_remount":
            workspace.prepareEscape()
            return workspace.engineSummary
        case "wc":
            guard let path = args.last else { return L10n.t("用法：wc <path>") }
            let data = try workspace.read(try resolve(path), maxBytes: 4_000_000)
            let text = String(decoding: data, as: UTF8.self)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
            let words = text.split(whereSeparator: { $0.isWhitespace }).count
            return L10n.t("\(lines) 行 \(words) 词 \(data.count) 字节 \(path)")
        case "sort":
            guard let path = args.last else { return L10n.t("用法：sort <path>") }
            let text = String(decoding: try workspace.read(try resolve(path), maxBytes: 4_000_000), as: UTF8.self)
            return text.split(separator: "\n", omittingEmptySubsequences: false).sorted().joined(separator: "\n")
        case "uniq":
            guard let path = args.last else { return L10n.t("用法：uniq <path>") }
            let text = String(decoding: try workspace.read(try resolve(path), maxBytes: 4_000_000), as: UTF8.self)
            var seen = Set<String>()
            var out: [String] = []
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let value = String(line)
                if seen.insert(value).inserted { out.append(value) }
            }
            return out.joined(separator: "\n")
        case "tree":
            let target = try resolve(args.first ?? cwd)
            let depth = Int(args.dropFirst().first(where: { $0.hasPrefix("-L") })?.dropFirst(2) ?? "") ?? 3
            return try tree(target, depth: depth, prefix: "")
        case "du":
            let target = try resolve(args.last ?? cwd)
            let total = try directorySize(target)
            return "\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))\t\(target)"
        case "chmod":
            guard args.count >= 2, let mode = Int(args[0], radix: 8) else { return L10n.t("用法：chmod <octal> <path>") }
            let target = try resolve(args[1])
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target)
            return "chmod \(args[0]) \(target)"
        case "sed":
            var inPlace = false
            var expression: String?
            var path: String?
            for arg in args {
                if arg == "-i" { inPlace = true }
                else if expression == nil { expression = arg }
                else if path == nil { path = arg }
            }
            guard let expression, let path, expression.hasPrefix("s/") else { return L10n.t("用法：sed [-i] 's/old/new/g' <path>") }
            let parts = expression.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return L10n.t("表达式无效") }
            let old = String(parts[0])
            let new = String(parts[1])
            let target = try resolve(path)
            let text = String(decoding: try workspace.read(target, maxBytes: 4_000_000), as: UTF8.self)
            let replaced = text.replacingOccurrences(of: old, with: new)
            if inPlace {
                try workspace.write(target, data: Data(replaced.utf8))
                return L10n.t("已替换 \(target)")
            }
            return replaced
        case "ln":
            guard args.count >= 2 else { return L10n.t("用法：ln -s <target> <link>") }
            let symbolic = args.contains("-s")
            let values = args.filter { $0 != "-s" }
            guard values.count >= 2 else { return L10n.t("用法：ln -s <target> <link>") }
            let target = try resolve(values[0])
            let link = try resolve(values[1])
            if symbolic {
                try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            } else {
                try FileManager.default.linkItem(atPath: target, toPath: link)
            }
            return L10n.t("链接 \(link) → \(target)")
        case "readlink":
            guard let path = args.first else { return L10n.t("用法：readlink <path>") }
            return URL(fileURLWithPath: try resolve(path)).resolvingSymlinksInPath().path
        default:
            #if TERMINAL_JAILED_DEVELOPER
            if AShellBridge.shared.isAvailable {
                return await AShellBridge.shared.run(rawLine, cwd: cwd, timeout: timeout, control: control)
            }
            #endif
            return L10n.t("未知命令：\(command)。输入 help 查看。")
        }
    }

    private func whichCommand(_ args: [String]) -> String {
        return DeveloperTools.whichLookup(args)
    }

    private func currentEnvironment() -> [String: String] {
        var result: [String: String] = [:]
        if let envp = peakNSGetEnviron().pointee {
            var pointer = envp
            while let entry = pointer.pointee {
                let line = String(cString: entry)
                if let eq = line.firstIndex(of: "=") {
                    result[String(line[..<eq])] = String(line[line.index(after: eq)...])
                }
                pointer = pointer.advanced(by: 1)
            }
        }
        if result.isEmpty { result = ProcessInfo.processInfo.environment }
        for (key, value) in PeakCommandPaths.environmentMetadata() {
            result[key] = value
        }
        // 展示时确保 PATH 包含全部 Terminal_Jailed 命令目录（即使尚未加载 a-Shell 运行时）。
        var parts = (result["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in PeakCommandPaths.pathDirectories().reversed() where !parts.contains(dir) {
            parts.insert(dir, at: 0)
        }
        if !parts.isEmpty { result["PATH"] = parts.joined(separator: ":") }
        return result
    }

    private func isValidEnvironmentName(_ name: String) -> Bool {
        guard let first = name.first, first == "_" || first.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    private func envCommand(_ command: String, args: [String], timeout: TimeInterval? = nil, control: AShellRunControl? = nil) async -> String {
        if command == "printenv" {
            let env = currentEnvironment()
            if args.isEmpty {
                return env.keys.sorted().map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n")
            }
            return args.compactMap { env[$0] }.joined(separator: "\n")
        }
        var ignore = false
        var unset: [String] = []
        var overrides: [String: String] = [:]
        var showDirs = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--dirs" || arg == "--paths" {
                showDirs = true
                index += 1
                continue
            }
            if arg == "-i" || arg == "--ignore-environment" || arg == "-" {
                ignore = true
                index += 1
                continue
            }
            if (arg == "-u" || arg == "--unset") && index + 1 < args.count {
                unset.append(args[index + 1])
                index += 2
                continue
            }
            if let eq = arg.firstIndex(of: "="), eq > arg.startIndex {
                let key = String(arg[..<eq])
                if isValidEnvironmentName(key) {
                    overrides[key] = String(arg[arg.index(after: eq)...])
                    index += 1
                    continue
                }
            }
            break
        }
        if showDirs && index >= args.count {
            return PeakCommandPaths.describeDirectories()
        }
        var env = ignore ? [:] : currentEnvironment()
        for key in unset { env.removeValue(forKey: key) }
        for (key, value) in overrides { env[key] = value }
        let remaining = Array(args[index...])
        if remaining.isEmpty {
            return env.keys.sorted().map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n")
        }
        #if TERMINAL_JAILED_DEVELOPER
        if AShellBridge.shared.isAvailable {
            if ignore {
                let line = "env -i " + remaining.map(Self.shellQuote).joined(separator: " ")
                return await AShellBridge.shared.run(line, cwd: cwd, timeout: timeout, control: control)
            }
            var script: [String] = []
            for key in unset { script.append("unset \(key)") }
            for key in overrides.keys.sorted() {
                script.append("export \(key)=\(Self.shellQuote(overrides[key] ?? ""))")
            }
            script.append("exec " + remaining.map(Self.shellQuote).joined(separator: " "))
            let line = "dash -c " + Self.shellQuote(script.joined(separator: "; "))
            return await AShellBridge.shared.run(line, cwd: cwd, timeout: timeout, control: control)
        }
        #endif
        return L10n.pick(zh: "env: 仅 Developer 版支持运行子命令；直接运行 env 查看环境变量与命令目录（env --dirs）",
                         en: "env: running a subcommand is only supported in the Developer edition; run bare `env` to print environment and `env --dirs` for command directories")
    }

    private func listCommand(_ args: [String]) throws -> String {
        var longFormat = false
        var human = false
        var operands: [String] = []
        var optionsEnded = false
        for arg in args {
            if !optionsEnded && arg == "--" { optionsEnded = true; continue }
            if !optionsEnded && arg.hasPrefix("-"), arg.count > 1 {
                let flags = arg.dropFirst()
                if flags.contains("l") { longFormat = true }
                if flags.contains("h") { human = true }
            } else {
                operands.append(arg)
            }
        }
        if operands.isEmpty { operands = ["."] }
        let multiple = operands.count > 1
        var lines: [String] = []
        for (index, raw) in operands.enumerated() {
            let resolved = try resolve(raw)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir) else {
                lines.append("ls: \(raw): No such file or directory")
                continue
            }
            if multiple {
                if index > 0 { lines.append("") }
                lines.append("\(raw):")
            }
            if !isDir.boolValue {
                lines.append(formatListEntry(name: (raw as NSString).lastPathComponent, path: resolved,
                                             longFormat: longFormat, human: human, isDirectory: false, sizeHint: 0))
                continue
            }
            let entries = try workspace.list(resolved)
            if entries.isEmpty {
                lines.append(L10n.t("（空目录）"))
                continue
            }
            let sorted = entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for entry in sorted {
                lines.append(formatListEntry(name: entry.name, path: entry.path,
                                             longFormat: longFormat, human: human,
                                             isDirectory: entry.isDirectory, sizeHint: entry.size))
            }
        }
        return lines.joined(separator: "\n")
    }

    private func formatListEntry(name: String, path: String, longFormat: Bool, human: Bool,
                                 isDirectory: Bool, sizeHint: Int64) -> String {
        let displayName = name + (isDirectory ? "/" : "")
        guard longFormat else { return displayName }
        let fm = FileManager.default
        var st = stat()
        if lstat(path, &st) == 0 {
            let mode = st.st_mode
            let type: Character
            switch mode & 0o170000 {
            case 0o040000: type = "d"
            case 0o120000: type = "l"
            case 0o020000: type = "c"
            case 0o060000: type = "b"
            case 0o010000: type = "p"
            case 0o140000: type = "s"
            default: type = "-"
            }
            var perms = String(type)
            let bits: [(mode_t, Character)] = [(0o400, "r"), (0o200, "w"), (0o100, "x"),
                                                (0o040, "r"), (0o020, "w"), (0o010, "x"),
                                                (0o004, "r"), (0o002, "w"), (0o001, "x")]
            for (bit, ch) in bits { perms.append((mode & bit) != 0 ? ch : "-") }
            let owner: String
            if let pw = getpwuid(st.st_uid) { owner = String(cString: pw.pointee.pw_name) } else { owner = "\(st.st_uid)" }
            let group: String
            if let gr = getgrgid(st.st_gid) { group = String(cString: gr.pointee.gr_name) } else { group = "\(st.st_gid)" }
            let size: String
            if human {
                size = ByteCountFormatter.string(fromByteCount: Int64(st.st_size), countStyle: .file)
            } else {
                size = String(st.st_size)
            }
            let date = Self.lsDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)))
            var suffix = ""
            if type == "l", let target = try? fm.destinationOfSymbolicLink(atPath: path) {
                suffix = " -> \(target)"
            }
            let paddedSize = size.count >= 8 ? size : String(repeating: " ", count: 8 - size.count) + size
            return "\(perms) 1 \(owner) \(group) \(paddedSize) \(date) \(displayName)\(suffix)"
        }
        let sizeText = human ? ByteCountFormatter.string(fromByteCount: sizeHint, countStyle: .file) : String(sizeHint)
        return "\(isDirectory ? "d" : "-")--------- 1 mobile mobile \(sizeText) \(displayName)"
    }

    private static let lsDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM dd HH:mm"
        return formatter
    }()

    private func resolve(_ path: String) throws -> String {
        var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "." }
        if value == "~" { value = homePath }
        else if value.hasPrefix("~/") { value = homePath + String(value.dropFirst(1)) }
        if !value.hasPrefix("/") { value = (cwd as NSString).appendingPathComponent(value) }
        value = workspace.normalizeAppPath(value)
        let standardized = URL(fileURLWithPath: value).standardizedFileURL.path
        guard workspace.isAllowed(standardized) else { throw WorkspaceError.outsideRoots }
        return standardized
    }

    private func tree(_ path: String, depth: Int, prefix: String) throws -> String {
        guard depth >= 0 else { return "" }
        let entries = try workspace.list(path)
        var lines: [String] = []
        for (index, entry) in entries.prefix(200).enumerated() {
            let last = index == min(entries.count, 200) - 1
            lines.append("\(prefix)\(last ? "└── " : "├── ")\(entry.name)\(entry.isDirectory ? "/" : "")")
            if entry.isDirectory && depth > 0 {
                let child = try tree(entry.path, depth: depth - 1, prefix: prefix + (last ? "    " : "│   "))
                if !child.isEmpty { lines.append(child) }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func directorySize(_ path: String) throws -> Int64 {
        var total: Int64 = 0
        var stack = [path]
        var visited = 0
        while let current = stack.popLast(), visited < 5000 {
            visited += 1
            let entries = (try? workspace.list(current)) ?? []
            for entry in entries {
                if entry.isDirectory {
                    stack.append(entry.path)
                } else {
                    total += entry.size
                }
            }
        }
        return total
    }

    private var helpText: String {
        if L10n.isEnglish {
            var text = """
            Terminal_Jailed terminal · \(Self.isDeveloper ? "Developer" : "Public") · in-process, permission-aware
            ls [-l] [path]      cd <path>          pwd
            cat <path>          head/tail [-n N] <path>
            grep [-i] <pat> <file>                find <path> [-name <pat>]
            stat <path>         mkdir <path>       touch <path>
            rm <path>           cp/mv <src> <dst>  echo <text> [> file] [>> file]
            write <path> <text> append <path> <text>
            ps [filter]         top (Developer)
            pkg list|install|remove   apt update|install   dpkg -l| -s
            sqlite3 <db> <sql>  nmap <host>  speedtest-cli  nc <host> <port>
            git <cmd>  mount  neofetch  termenv  ashell
            env [--dirs]  printenv [name...]  which [cmd...]
            timeout [options] <seconds> <command...>  (default: no timeout)
            help | helpall  (common commands / all available commands)
            sbxhelp | sbx_status | sbx_ls | sbx_cat | sbx_write | sbx_rm
            sbx_containers | sbx_sysgroups | sbx_grant <path> | sbx_probe | sbx_remount
            """
            if !Self.isDeveloper {
                text += "\nAll commands required for LLM tool calls are included; ps/top/kill/sudo and arbitrary binary execution are not supported."
            }
            if Self.isDeveloper {
                text += """

                Developer extras:
                wc / sort / uniq / tree [-L n] / du / sed [-i]
                chmod [-R] chown [-R] chgrp [-R] chflags [-R] mkdir [-p] rmdir [-p]
                touch [-c] rm [-rf] cp [-R] mv [-f] ln [-sf] readlink truncate umask xattr mktemp install
                which [cmd...]  ps  top  sh -c "cmd1; cmd2"  ls [-la] <path...>
                helpall lists every available command; env --dirs lists all command directories (root micro-env + bundle)
                timeout [options] <seconds> <command>  no upper limit; default is no timeout
                uname / sw_vers / hostname / whoami / id (system-native)  date / df / xxd / hexdump / base64 / sha256 / neofetch
                root micro-env: ~/usr/bin, ~/bin, ~/sbin, ~/usr/sbin (all commands); ~/usr/lib, ~/Library (dependencies)
                escape links in root: Applications, AppGroups, ContainersShared, Media, MobileLibrary, SystemData, SystemGroups
                search/websearch <q> / fetch/curl <url> / skill <name>
                a-Shell 2.4.0: sh/dash (bash/zsh compat entry) python3 pip3 perl vim clang wasm-ld
                  ffmpeg ffprobe curl ssh scp sftp ssh-keygen make tar gzip gawk zip unzip
                  unrar node lua jq gix/lg2 awk sed grep less nano(pico) man wasmkit
                  sshd [status|start|stop|restart|port n|url]  rar a|l|t|x|e
                  (clang offline wasm32-wasip1 sysroot; interactive full-screen programs such as vim editing are limited)
                  Built-in SSH/SFTP server, default port 2222: users mobile/root/terminal_jailed, password alpine
                """
            } else {
                text += "\nMore Unix/web/skill commands are available in the Developer edition."
            }
            return text
        }
        var text = """
        Terminal_Jailed terminal · \(Self.isDeveloper ? "Developer" : "Public") · in-process, permission-aware
        ls [-l] [path]      cd <path>          pwd
        cat <path>          head/tail [-n N] <path>
        grep [-i] <pat> <file>                find <path> [-name <pat>]
        stat <path>         mkdir <path>       touch <path>
        rm <path>           cp/mv <src> <dst>  echo <text> [> file] [>> file]
        write <path> <text> append <path> <text>
        ps [filter]         top (Developer)
        pkg list|install|remove   apt update|install   dpkg -l| -s
        sqlite3 <db> <sql>  nmap <host>  speedtest-cli  nc <host> <port>
        git <cmd>  mount  neofetch  termenv  ashell
        env [--dirs]  printenv [name...]  timeout [options] <seconds> <command...>
        which [cmd...]  help 常用命令 / helpall 全部命令  (默认不设 timeout；timeout 秒数不设上限)
        sbxhelp | sbx_status | sbx_ls | sbx_cat | sbx_write | sbx_rm
        sbx_containers | sbx_sysgroups | sbx_grant <path> | sbx_probe | sbx_remount
        """
        if !Self.isDeveloper {
            text += "\n大模型 tool-call 必需命令均已包含；不支持 ps/top/kill/sudo/任意二进制执行。"
        }
        if Self.isDeveloper {
            text += """

            Developer extras:
            wc / sort / uniq / tree [-L n] / du / sed [-i]
            chmod [-R] chown [-R] chgrp [-R] chflags [-R] mkdir [-p] rmdir [-p]
            touch [-c] rm [-rf] cp [-R] mv [-f] ln [-sf] readlink truncate umask xattr mktemp install
            which [cmd...]  ps  top  sh -c "命令1; 命令2"  ls [-la] <多个路径...>
            helpall 输出全部可用命令；env --dirs 查看全部命令目录
            uname / sw_vers / hostname / whoami / id（系统原生）  date / df / xxd / hexdump / base64 / sha256 / neofetch
            root 微型环境：~/usr/bin、~/bin、~/sbin、~/usr/sbin（全部命令）；~/usr/lib、~/Library（依赖）
            root 漏洞快捷链接：Applications、AppGroups、ContainersShared、Media、MobileLibrary、SystemData、SystemGroups
            search/websearch <q> / fetch/curl <url> / skill <name>
            a-Shell 2.4.0: sh/dash (bash/zsh 兼容入口) python3 pip3 perl vim clang wasm-ld
              ffmpeg ffprobe curl ssh scp sftp ssh-keygen make tar gzip gawk zip unzip
              unrar node lua jq gix/lg2 awk sed grep less nano(pico) man wasmkit
              sshd [status|start|stop|restart|port n|url]  rar a|l|t|x|e
              (clang 离线 wasm32-wasip1 sysroot；交互式全屏程序如 vim 编辑受限)
              内置 SSH/SFTP 服务默认端口 2222：用户 mobile/root/terminal_jailed，密码 alpine
            """
        } else {
            text += "\n更完整的 Unix/web/skill 命令在 Developer 版提供。"
        }
        return text
    }

    // MARK: - Tokenizer

    static func tokenize(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for char in line {
            if escaped {
                current.append(char)
                escaped = false
                continue
            }
            if char == "\\" {
                escaped = true
                continue
            }
            if let q = quote {
                if char == q { quote = nil } else { current.append(char) }
                continue
            }
            if char == "\"" || char == "'" {
                quote = char
                continue
            }
            if char == " " || char == "\t" {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }
            current.append(char)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
