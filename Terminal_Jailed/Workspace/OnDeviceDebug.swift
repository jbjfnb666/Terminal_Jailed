import Foundation

/// 搬进应用内的 Xcode / devicectl 风格本机调试命令。
/// 通过内嵌 a-Shell Python 运行 BariStore 的设备会话（pair-verify + TLS-PSK CDTunnel + RSD）。
extension DeveloperTools {
    static var peakDebugHelp: String {
        L10n.pick(
            zh: """
            peakdebug · Terminal_Jailed 本机调试命令（Xcode devicectl 风格，基于 BariStore 设备会话）
            用法：peakdebug <command> [args]
              doctor                         综合诊断：Wi-Fi、回环 VPN、配对、隧道、RSD 服务、开发者模式
              vpn / status                   Wi-Fi / 回环 VPN（10.7.0.1 反射）状态；status 输出 JSON
              pair                           命令行本机配对（更推荐在「调试」页使用，支持 PiP 与通知配对码）
              pairinfo [--json]              查看当前配对记录（不输出私钥）
              deletepair                     删除本机配对记录
              devices                        等同 xcrun devicectl list devices
              info [--json]                  等同 xcrun devicectl device info details
              apps [--json]                  等同 xcrun devicectl device info apps
              services                       列出设备 RSD 服务名
              launch <bundleID> [参数...]    等同 xcrun devicectl device process launch（返回 PID）
              install <file.ipa>             等同 xcrun devicectl device install app（需已签名 IPA）
              uninstall <bundleID>           等同 xcrun devicectl device uninstall app
              lsapp <bundleID> [路径] [--docs]  列出 App 容器（VendContainer）或 Documents 文件
              pull <bundleID> <设备路径> <本地路径> [--docs]
              push <bundleID> <本地路径> <设备路径> [--docs]
              profile <file.mobileprovision> 通过 misagent 安装描述文件
              help                           显示本帮助

            xcrun 兼容子集：
              xcrun devicectl list devices
              xcrun devicectl device info details [--json]
              xcrun devicectl device info apps [--json]
              xcrun devicectl device process launch [--terminate-existing] [--console] <bundleID> [参数...]
              xcrun devicectl device install app <file.ipa>
              xcrun devicectl device uninstall app <bundleID>
              xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <路径> --destination <路径>
              xcrun -f <tool> | xcrun --version
              xcodebuild -version

            前置条件：Wi-Fi + 回环 VPN（直接打开并连接 LocalDevVPN；或 Clash Mi 导入 loopback.yaml）且已完成本机配对。
            逆向/静态分析（终端内置）：file / class-dump / otool / nm / strings / lipo / size /
              codesign -d --entitlements :- / ldid -e / plistutil / r2 / rabin2 / rahash2 / ipsw / adb。
            """,
            en: """
            peakdebug · Terminal_Jailed on-device debugging commands (Xcode devicectl style, based on BariStore device sessions)
            Usage: peakdebug <command> [args]
              doctor                         full diagnostics: Wi-Fi, loopback VPN, pairing, tunnel, RSD services, developer mode
              vpn / status                   Wi-Fi / loopback VPN (10.7.0.1 reflection) status; status prints JSON
              pair                           command-line on-device pairing (prefer the Debug page, which supports PiP and notification codes)
              pairinfo [--json]              show current pairing record (private key is not printed)
              deletepair                     delete the on-device pairing record
              devices                        same as xcrun devicectl list devices
              info [--json]                  same as xcrun devicectl device info details
              apps [--json]                  same as xcrun devicectl device info apps
              services                       list device RSD service names
              launch <bundleID> [args...]    same as xcrun devicectl device process launch (returns PID)
              install <file.ipa>             same as xcrun devicectl device install app (requires a signed IPA)
              uninstall <bundleID>           same as xcrun devicectl device uninstall app
              lsapp <bundleID> [path] [--docs]  list the App container (VendContainer) or Documents files
              pull <bundleID> <device-path> <local-path> [--docs]
              push <bundleID> <local-path> <device-path> [--docs]
              profile <file.mobileprovision> install a provisioning profile via misagent
              help                           show this help

            xcrun compatibility subset:
              xcrun devicectl list devices
              xcrun devicectl device info details [--json]
              xcrun devicectl device info apps [--json]
              xcrun devicectl device process launch [--terminate-existing] [--console] <bundleID> [args...]
              xcrun devicectl device install app <file.ipa>
              xcrun devicectl device uninstall app <bundleID>
              xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <path> --destination <path>
              xcrun -f <tool> | xcrun --version
              xcodebuild -version

            Prerequisites: Wi-Fi + loopback VPN (open and connect LocalDevVPN, or import loopback.yaml in Clash Mi) and on-device pairing completed.
            Reverse engineering/static analysis (built into terminal): file / class-dump / otool / nm / strings / lipo / size /
              codesign -d --entitlements :- / ldid -e / plistutil / r2 / rabin2 / rahash2 / ipsw / adb.
            """)
    }

    static var peakXcrunHelp: String {
        L10n.pick(
            zh: """
            xcrun version 70 (Terminal_Jailed on-device compat subset)
            用法：xcrun [-f|--find <tool>] [--version] devicectl <subcommand>
              devicectl list devices
              devicectl device info details [--json]
              devicectl device info apps [--json]
              devicectl device process launch [--terminate-existing] [--console] <bundleID> [参数...]
              devicectl device install app <file.ipa>
              devicectl device uninstall app <bundleID>
              devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <路径> --destination <路径>
            说明：iOS 沙盒无法运行 macOS 版 xcrun/simctl；上述子集直接在本机通过 RSD 服务调试本机 App。
            """,
            en: """
            xcrun version 70 (Terminal_Jailed on-device compat subset)
            Usage: xcrun [-f|--find <tool>] [--version] devicectl <subcommand>
              devicectl list devices
              devicectl device info details [--json]
              devicectl device info apps [--json]
              devicectl device process launch [--terminate-existing] [--console] <bundleID> [args...]
              devicectl device install app <file.ipa>
              devicectl device uninstall app <bundleID>
              devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <path> --destination <path>
            Note: the iOS sandbox cannot run macOS xcrun/simctl; the subset above debugs local Apps directly through on-device RSD services.
            """)
    }

    static func runBari(_ args: [String], timeout: TimeInterval = 90) async -> String {
        #if TERMINAL_JAILED_DEVELOPER
        return await DebugBridge.shared.runPython(args, timeout: timeout)
        #else
        return L10n.pick(zh: "本机调试命令仅在 Developer 版本提供", en: "On-device debugging commands are available only in the Developer edition")
        #endif
    }

    // MARK: - which 命令查询（终端 / 模型工具共用）

    static let whichBuiltinNames: Set<String> = [
        "cd", "pwd", "echo", "help", "clear", "write", "append", "ps", "top", "neofetch", "mount",
        "nmap", "speedtest-cli", "speedtest", "ncat", "nc", "rar", "sshd", "pkg", "apt", "apt-get",
        "apt-cache", "dpkg", "dpkg-deb", "termenv", "pkg-ashell", "apkg", "sqlite3", "git", "gitoxide",
        "which", "exit", "umask", "export", "unset", "source", "file", "netstat", "route", "arp",
        "traceroute", "traceroute6", "adb", "adb-tools", "fastboot", "ipsw", "idevicerestore", "irecovery",
        "img4tool", "idevice_id", "ideviceinfo", "idevicepair", "idevicesyslog", "idevicescreenshot",
        "idevicebackup2", "plistutil", "frida", "frida-ps", "frida-trace", "frida-ls-devices", "frida-kill",
        "objection", "cycript", "r2", "radare2", "rabin2", "rahash2", "radiff2", "rafind2", "rasm2",
        "class-dump", "ldid", "otool", "nm", "strings", "lipo", "size", "codesign", "zsign", "jtool2", "debugserver",
        "lldb", "peakdebug", "peakdbg", "iosdebug", "xcrun", "xcodebuild", "xcode-select", "swift", "swiftc", "actool",
        "ld64.lld", "man", "apropos", "whatis",
        "mandoc", "mandocdb", "ifconfig", "ping", "ping6", "telnet", "rlogin", "rsh", "rcp", "sha256",
        "df", "date", "uname", "whoami", "id", "chmod", "chown", "chgrp", "chflags", "touch", "mkdir",
        "rmdir", "rm", "cp", "mv", "ln", "readlink", "truncate", "xattr", "mktemp", "install", "gawk",
        "awk", "zip", "unzip", "funzip", "zipnote", "zipsplit", "7z", "7za", "7zr", "unrar", "curl",
        "ssh", "scp", "sftp", "ssh-keygen", "openssl", "vim", "vi", "python3", "python", "pip", "pip3",
        "perl", "clang", "clang++", "cc", "c++", "ld", "llvm-ar", "wasm-ld", "wasmkit", "ffmpeg",
        "ffprobe", "node", "lua", "jq", "gix", "lg2", "tar", "gzip", "gunzip", "zcat", "grep", "egrep",
        "fgrep", "sed", "sort", "uniq", "head", "tail", "wc", "tr", "cut", "tee", "find", "stat", "du",
        "tree", "basename", "dirname", "env", "printenv", "timeout", "sleep", "uptime", "xargs", "true", "false",
        "bc", "dc", "cal", "col", "expand", "unexpand", "fold", "join", "paste", "split", "pr", "units",
        "hexdump", "watch", "wasm", "docker", "fzf", "fd", "rg", "make", "cmake", "rsync", "openrsync"
    ]

    static func ashCommandNames() -> Set<String> {
        let paths = [Bundle.main.bundlePath + "/commandDictionary.plist",
                     Bundle.main.bundlePath + "/extraCommandsDictionary.plist",
                     Bundle.main.bundlePath + "/llvmDictionary.plist"]
        var names = Set<String>()
        for path in paths {
            if let dict = NSDictionary(contentsOfFile: path) as? [String: Any] {
                for key in dict.keys { names.insert(key.lowercased()) }
            }
        }
        return names
    }

    /// 查询命令路径/类型：单条 `which <cmd>`、复合 shell 行或模型工具都复用这里的判断逻辑。
    static func whichLookup(_ rawNames: [String]) -> String {
        let names = rawNames.filter { !$0.hasPrefix("-") && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !names.isEmpty else { return L10n.pick(zh: "用法：which <command...>", en: "Usage: which <command...>") }
        let fm = FileManager.default
        let bundle = Bundle.main.bundlePath
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory()
        let dirs = PeakCommandPaths.searchDirectories()
        let ash = ashCommandNames()
        var lines: [String] = []
        for name in names {
            if name.contains("/") {
                let candidate = name.hasPrefix("/") ? name : (docs as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: candidate) { lines.append(candidate) }
                else { lines.append("which: no \(name) in PATH") }
                continue
            }
            var found: String?
            outer: for dir in dirs {
                for suffix in ["", ".wasm3", ".wasm"] {
                    let candidate = (dir as NSString).appendingPathComponent(name + suffix)
                    var isDirectory: ObjCBool = false
                    if fm.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue {
                        found = candidate
                        break outer
                    }
                }
            }
            if let found {
                lines.append(found)
            } else if whichBuiltinNames.contains(name.lowercased()) {
                lines.append("\(name): Terminal_Jailed builtin")
            } else if ash.contains(name.lowercased()) {
                lines.append("\(name): a-Shell builtin (\(bundle)/bin/\(name))")
            } else {
                lines.append("which: no \(name) in PATH")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func deviceDebugCLI(args: [String], cwd: String, timeout: TimeInterval? = nil) async -> String {
        guard let sub = args.first?.lowercased() else { return peakDebugHelp }
        let rest = Array(args.dropFirst())
        switch sub {
        case "help", "--help", "-h":
            return peakDebugHelp
        case "pair":
            let home = ModelStore.documentsDirectory.path + "/.baristore"
            let status = home + "/peak-pair-status.json"
            let cancel = home + "/peak-pair-cancel"
            return await runBari(["pair", "--name", "Terminal_Jailed", "--status", status, "--cancel", cancel, "--wait", "180"], timeout: 240)
        case "status":
            return await runBari(["status"], timeout: 30)
        case "vpn", "vpncheck":
            return await runBari(["vpn"], timeout: 30)
        case "devices", "list":
            return await runBari(["devices"], timeout: 120)
        case "info", "deviceinfo", "details":
            return await runBari(["info"] + rest, timeout: 150)
        case "apps", "applist":
            return await runBari(["apps"] + rest, timeout: 120)
        case "launch":
            guard !rest.isEmpty else { return L10n.pick(zh: "用法：peakdebug launch <bundleID> [参数...]", en: "Usage: peakdebug launch <bundleID> [args...]") }
            return await runBari(["launch"] + rest, timeout: 120)
        case "install":
            guard let raw = rest.first else { return L10n.pick(zh: "用法：peakdebug install <file.ipa>", en: "Usage: peakdebug install <file.ipa>") }
            return await runBari(["install", rawTerminalPath(raw, cwd: cwd)] + Array(rest.dropFirst()), timeout: 300)
        case "uninstall":
            guard !rest.isEmpty else { return L10n.pick(zh: "用法：peakdebug uninstall <bundleID>", en: "Usage: peakdebug uninstall <bundleID>") }
            return await runBari(["uninstall"] + rest, timeout: 120)
        case "profile":
            guard let raw = rest.first else { return L10n.pick(zh: "用法：peakdebug profile <file.mobileprovision>", en: "Usage: peakdebug profile <file.mobileprovision>") }
            return await runBari(["profile", rawTerminalPath(raw, cwd: cwd)] + Array(rest.dropFirst()), timeout: 120)
        case "lsapp", "ls":
            return await runBari(["lsapp"] + rest, timeout: 120)
        case "pull":
            guard rest.count >= 3 else { return L10n.pick(zh: "用法：peakdebug pull <bundleID> <设备路径> <本地路径> [--docs]", en: "Usage: peakdebug pull <bundleID> <device-path> <local-path> [--docs]") }
            var mapped = rest
            mapped[2] = rawTerminalPath(mapped[2], cwd: cwd)
            return await runBari(["pull"] + mapped, timeout: 150)
        case "push":
            guard rest.count >= 3 else { return L10n.pick(zh: "用法：peakdebug push <bundleID> <本地路径> <设备路径> [--docs]", en: "Usage: peakdebug push <bundleID> <local-path> <device-path> [--docs]") }
            var mapped = rest
            mapped[1] = rawTerminalPath(mapped[1], cwd: cwd)
            return await runBari(["push"] + mapped, timeout: 180)
        case "services":
            return await runBari(["services"], timeout: 150)
        case "doctor", "check":
            return await runBari(["doctor"], timeout: 150)
        case "pairinfo":
            return await runBari(["pairinfo"] + rest, timeout: 25)
        case "deletepair":
            return await runBari(["deletepair"], timeout: 25)
        case "clash", "vpnconfig":
            return L10n.pick(zh: "回环 VPN（推荐 LocalDevVPN）：打开 LocalDevVPN 并连接即可，然后在终端运行 `peakdebug vpn` 或 `peakdebug status` 检测 10.7.0.1 反射。\n备选 Clash Mi 回环配置：https://barismd.github.io/BariStore/loopback.yaml（或点「调试」页的「添加到 Clash Mi」）。", en: "Loopback VPN (LocalDevVPN recommended): open and connect LocalDevVPN, then run `peakdebug vpn` or `peakdebug status` to check 10.7.0.1 reflection.\nAlternative Clash Mi loopback config: https://barismd.github.io/BariStore/loopback.yaml (or tap \"Add to Clash Mi\" on the Debug page).")
        default:
            return L10n.pick(zh: "peakdebug: 未知子命令 \(sub)\n\n", en: "peakdebug: unknown subcommand \(sub)\n\n") + peakDebugHelp
        }
    }

    static func xcrunCompat(args: [String], cwd: String, timeout: TimeInterval? = nil) async -> String {
        if args.isEmpty || args.contains("--help") || args.contains("-h") {
            return peakXcrunHelp
        }
        if args.contains("--version") {
            return "xcrun version 70 (Terminal_Jailed on-device: iOS 27.0 SDK + clang/LLVM 22 + ld64.lld + codesign/ldid/zsign + devicectl)"
        }
        if let findIndex = args.firstIndex(where: { $0 == "-f" || $0 == "--find" }), findIndex + 1 < args.count {
            return IOSBuildChain.findTool(args[findIndex + 1])
        }
        if args.contains("--show-sdk-path") || args.contains("--show-sdk-version") || args.contains("--sdk") {
            return await IOSBuildChain.xcrun(args: args, cwd: cwd, timeout: timeout)
        }
        if let first = args.first, first == "simctl" {
            return L10n.pick(zh: "xcrun simctl: 本机是物理 iOS 设备，没有 iOS Simulator。请使用 `xcrun devicectl` 子集或本机 iOS 构建链（xcodebuild/clang/ld64.lld）。", en: "xcrun simctl: this is a physical iOS device with no iOS Simulator. Use the `xcrun devicectl` subset or the on-device iOS build chain (xcodebuild/clang/ld64.lld).")
        }
        if let first = args.first, ["xcodebuild", "swiftc", "swift", "codesign", "ldid", "zsign", "xcode-select", "actool"].contains(first) {
            return await IOSBuildChain.xcrun(args: args, cwd: cwd, timeout: timeout)
        }
        guard let devicectlIndex = args.firstIndex(of: "devicectl") else {
            return L10n.pick(zh: "xcrun: 当前仅支持 devicectl 子集与 --find/--version：\n", en: "xcrun: only the devicectl subset and --find/--version are supported:\n") + peakXcrunHelp
        }
        let tokens = Array(args[(devicectlIndex + 1)...])
        guard let sub = tokens.first else { return peakXcrunHelp }
        if sub == "list" {
            let rest = Array(tokens.dropFirst())
            if rest.first == "devices" || rest.isEmpty {
                return await deviceDebugCLI(args: ["devices"], cwd: cwd, timeout: timeout)
            }
            return L10n.pick(zh: "xcrun devicectl list: 仅支持 `list devices`", en: "xcrun devicectl list: only `list devices` is supported")
        }
        guard sub == "device" else {
            return L10n.pick(zh: "xcrun devicectl: 未知子命令 \(sub)\n", en: "xcrun devicectl: unknown subcommand \(sub)\n") + peakXcrunHelp
        }

        // 通用选项解析（--device / --timeout / --json-output / --log-output 等）
        var positionals: [String] = []
        var options: [String: String] = [:]
        var flags = Set<String>()
        var index = 1
        let valueOptions: Set<String> = ["--device", "-d", "--timeout", "--json-output", "--log-output", "--domain-type", "--domain-identifier", "--source", "--destination", "--environment", "--stdout", "--stderr", "--style", "--device-name"]
        while index < tokens.count {
            let token = tokens[index]
            if token.hasPrefix("-") {
                if valueOptions.contains(token), index + 1 < tokens.count {
                    options[token] = tokens[index + 1]
                    index += 2
                    continue
                }
                flags.insert(token)
                index += 1
                continue
            }
            positionals.append(token)
            index += 1
        }
        guard let verb = positionals.first?.lowercased() else { return peakXcrunHelp }
        let rest = Array(positionals.dropFirst())
        switch verb {
        case "info":
            let kind = rest.first?.lowercased() ?? "details"
            if kind == "apps" || kind == "applist" {
                var cliArgs = ["apps"]
                if flags.contains("--json") || options["--json-output"] != nil { cliArgs.append("--json") }
                return await deviceDebugCLI(args: cliArgs, cwd: cwd, timeout: timeout)
            }
            if kind == "details" || kind == "detail" || kind == "device" {
                var cliArgs = ["info"]
                if flags.contains("--json") || options["--json-output"] != nil { cliArgs.append("--json") }
                let output = await deviceDebugCLI(args: cliArgs, cwd: cwd, timeout: timeout)
                if let jsonPath = options["--json-output"], !jsonPath.isEmpty {
                    let target = rawTerminalPath(jsonPath, cwd: cwd)
                    if let object = DebugBridge.lastJSONObject(in: output) {
                        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
                            try? data.write(to: URL(fileURLWithPath: target))
                        }
                    }
                }
                return output
            }
            return L10n.pick(zh: "xcrun devicectl device info: 支持 details 或 apps（processes/files 暂未实现）", en: "xcrun devicectl device info: supports details or apps (processes/files are not implemented yet)")
        case "process":
            guard let action = rest.first?.lowercased(), action == "launch" else {
                return L10n.pick(zh: "xcrun devicectl device process: 仅支持 launch <bundleID> [参数...]", en: "xcrun devicectl device process: only launch <bundleID> [args...] is supported")
            }
            let launchArgs = Array(rest.dropFirst())
            guard let bundleID = launchArgs.first, !bundleID.hasPrefix("-") else {
                return L10n.pick(zh: "用法：xcrun devicectl device process launch [--terminate-existing] [--console] <bundleID> [参数...]", en: "Usage: xcrun devicectl device process launch [--terminate-existing] [--console] <bundleID> [args...]")
            }
            var cliArgs = ["launch", bundleID]
            var appArgs: [String] = []
            var idx = 1
            while idx < launchArgs.count {
                let token = launchArgs[idx]
                if token == "--console" {
                    // 行式命令不保持控制台流；启动并返回 PID 即可
                    idx += 1; continue
                }
                if token == "--environment" || token == "--stdout" || token == "--stderr" {
                    idx += 2; continue
                }
                if token.hasPrefix("-") { idx += 1; continue }
                appArgs.append(token)
                idx += 1
            }
            cliArgs.append(contentsOf: appArgs)
            return await deviceDebugCLI(args: cliArgs, cwd: cwd, timeout: timeout)
        case "install":
            guard rest.first?.lowercased() == "app", rest.count >= 2 else {
                return L10n.pick(zh: "用法：xcrun devicectl device install app <file.ipa>", en: "Usage: xcrun devicectl device install app <file.ipa>")
            }
            return await deviceDebugCLI(args: ["install", rawTerminalPath(rest[1], cwd: cwd)], cwd: cwd, timeout: timeout)
        case "uninstall":
            guard rest.first?.lowercased() == "app", rest.count >= 2 else {
                return L10n.pick(zh: "用法：xcrun devicectl device uninstall app <bundleID>", en: "Usage: xcrun devicectl device uninstall app <bundleID>")
            }
            return await deviceDebugCLI(args: ["uninstall", rest[1]], cwd: cwd, timeout: timeout)
        case "copy":
            guard let direction = rest.first?.lowercased(), direction == "from" || direction == "to" else {
                return L10n.pick(zh: "用法：xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <路径> --destination <路径>", en: "Usage: xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <path> --destination <path>")
            }
            let domainType = options["--domain-type"] ?? "appDataContainer"
            guard domainType == "appDataContainer" else {
                return L10n.pick(zh: "xcrun devicectl device copy: 仅支持 --domain-type appDataContainer（通过 house_arrest 访问 App 数据容器）", en: "xcrun devicectl device copy: only --domain-type appDataContainer is supported (accesses App data containers via house_arrest)")
            }
            guard let bundle = options["--domain-identifier"] ?? options["-d"], let source = options["--source"], let destination = options["--destination"] else {
                return L10n.pick(zh: "用法：xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <路径> --destination <路径>", en: "Usage: xcrun devicectl device copy from|to --domain-type appDataContainer --domain-identifier <bundleID> --source <path> --destination <path>")
            }
            func clean(_ value: String) -> String {
                var v = value
                if v.hasPrefix("file://") { v = String(v.dropFirst("file://".count)) }
                return v
            }
            if direction == "from" {
                var remote = clean(source)
                if !remote.hasPrefix("/") { remote = "/" + remote }
                let local = rawTerminalPath(clean(destination), cwd: cwd)
                return await deviceDebugCLI(args: ["pull", bundle, remote, local], cwd: cwd, timeout: timeout)
            } else {
                let local = rawTerminalPath(clean(source), cwd: cwd)
                var remote = clean(destination)
                if !remote.hasPrefix("/") { remote = "/" + remote }
                return await deviceDebugCLI(args: ["push", bundle, local, remote], cwd: cwd, timeout: timeout)
            }
        case "info", "list":
            return await deviceDebugCLI(args: ["devices"], cwd: cwd, timeout: timeout)
        default:
            return L10n.pick(zh: "xcrun devicectl: 未知子命令 \(verb)\n", en: "xcrun devicectl: unknown subcommand \(verb)\n") + peakXcrunHelp
        }
    }

    static func xcodebuildCompat(args: [String]) -> String {
        if args.contains("-version") || args.contains("--version") || args.contains("-v") {
            return "Xcode 27.0\nBuild version 27A266a (Terminal_Jailed on-device toolchain: clang 22 + iPhoneOS 27.0 SDK + ld64.lld + codesign/ldid/zsign)"
        }
        if args.contains("-showsdks") {
            return L10n.pick(zh: "iOS 27.0 -sdk iphoneos27.0 (iPhoneOS27.0.sdk + clang/LLVM 22 + ld64.lld；Swift 编译器未内置)", en: "iOS 27.0 -sdk iphoneos27.0 (iPhoneOS27.0.sdk + clang/LLVM 22 + ld64.lld; Swift compiler not built in)")
        }
        return L10n.pick(zh: "xcodebuild: 请直接运行 `xcodebuild build`（完整端侧构建链由 IOSBuildChain 提供：iOS 27.0 SDK + clang + ld64.lld + codesign）。\n用法：xcodebuild -version | -showsdks | [-project X.xcodeproj] [-scheme NAME] [-configuration Debug] build", en: "xcodebuild: run `xcodebuild build` directly (the full on-device build chain is provided by IOSBuildChain: iOS 27.0 SDK + clang + ld64.lld + codesign).\nUsage: xcodebuild -version | -showsdks | [-project X.xcodeproj] [-scheme NAME] [-configuration Debug] build")
    }

    static func loopbackHelp() -> String {
        L10n.pick(
            zh: """
            当前方案：LocalDevVPN（打开并连接即可，无需配置；连接后保持 Wi-Fi）。
            备选 Clash Mi 回环配置（loopback.yaml）：
              mode: rule
              proxies: []
              rules:
                - MATCH,DIRECT
              tun:
                enable: true
                stack: gvisor
                auto-route: true
                loopback-address:
                  - 10.7.0.1
            在 Clash Mi 中添加配置链接：https://barismd.github.io/BariStore/loopback.yaml
            或点按「调试」页的「添加到 Clash Mi」按钮一键导入并连接。
            """,
            en: """
            Recommended: LocalDevVPN (just open and connect; no configuration needed; keep Wi-Fi connected).
            Alternative Clash Mi loopback configuration (loopback.yaml):
              mode: rule
              proxies: []
              rules:
                - MATCH,DIRECT
              tun:
                enable: true
                stack: gvisor
                auto-route: true
                loopback-address:
                  - 10.7.0.1
            Add the configuration URL in Clash Mi: https://barismd.github.io/BariStore/loopback.yaml
            Or tap "Add to Clash Mi" on the Debug page to import and connect in one step.
            """)
    }
}
