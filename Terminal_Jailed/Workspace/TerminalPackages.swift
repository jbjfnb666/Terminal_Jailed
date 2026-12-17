import Foundation
import UIKit
import Darwin
import SQLite3
import Network

/// Developer 版终端的包管理器和额外系统命令。
/// - `pkg` / `apt` / `dpkg` / `termenv`：独立前缀 `Documents/.terminal`
/// - a-Shell 运行时存在的命令（python3、perl、vim、clang、ffmpeg、curl、ssh…）走 AShellBridge
/// - 运行时之外的常用工具（sqlite3、git、nmap、speedtest-cli、mount、neofetch、nc…）用原生实现补齐
/// Terminal_Jailed 命令目录与数据目录快捷链接的统一来源。
/// 供 AShellBridge（PATH / 环境变量）、which、env --dirs 与 Agent 系统提示共用。
enum PeakCommandPaths {
    struct Entry {
        enum Scope { case data, bundle }
        let path: String
        let scope: Scope
        let zh: String
        let en: String
        let inPath: Bool
    }

    static var bundlePath: String {
        URL(fileURLWithPath: Bundle.main.bundlePath).standardizedFileURL.path
    }

    static var documentsPath: String {
        NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? NSHomeDirectory() + "/Documents"
    }

    static var libraryPath: String {
        NSSearchPathForDirectoriesInDomains(.libraryDirectory, .userDomainMask, true).first
            ?? NSHomeDirectory() + "/Library"
    }

    static var workspacePath: String { documentsPath + "/root" }
    /// 默认 root 微型环境目录（jailbreak 风格的 /var/jb 结构）。
    static var commandLinkPath: String { workspacePath }

    static let bundleRelativeDirectories: [(relative: String, zh: String, en: String)] = [
        ("bin", "a-Shell 内置命令与 WASM 工具", "a-Shell bundled commands & WASM tools"),
        ("Library/bin", "内置 Python 脚本命令", "Bundled Python console scripts"),
        ("PkgSeed/Documents/bin", "预装 a-Shell pkg 命令（种子源）", "Bundled a-Shell pkg commands (seed source)"),
        ("npm/bin", "npm / npx 命令", "npm / npx commands"),
        ("node_modules/.bin", "Node 模块命令", "Node module commands")
    ]

    /// 全部命令目录（PATH 查找顺序优先，随后是仅作为种子的目录）。
    static func entries() -> [Entry] {
        let docs = documentsPath
        let lib = libraryPath
        let bundle = bundlePath
        let root = workspacePath
        return [
            Entry(path: root + "/usr/bin", scope: .data,
                  zh: "root 微型环境命令（全部可执行命令快捷链接）", en: "root micro-env commands (all executable command symlinks)", inPath: true),
            Entry(path: root + "/bin", scope: .data,
                  zh: "root/bin -> usr/bin", en: "root/bin -> usr/bin", inPath: true),
            Entry(path: root + "/sbin", scope: .data,
                  zh: "root/sbin -> usr/bin", en: "root/sbin -> usr/bin", inPath: true),
            Entry(path: root + "/usr/sbin", scope: .data,
                  zh: "root/usr/sbin -> bin", en: "root/usr/sbin -> bin", inPath: true),
            Entry(path: docs + "/bin", scope: .data,
                  zh: "a-Shell 原生 pkg / 用户命令", en: "a-Shell native pkg / user commands", inPath: true),
            Entry(path: lib + "/bin", scope: .data,
                  zh: "pip / Python 控制台脚本", en: "pip / Python console scripts", inPath: true),
            Entry(path: docs + "/.terminal/bin", scope: .data,
                  zh: "Terminal_Jailed 终端命令包装", en: "Terminal_Jailed terminal command wrappers", inPath: true),
            Entry(path: docs + "/perl5/bin", scope: .data,
                  zh: "Perl 本地脚本", en: "Perl local scripts", inPath: true),
            Entry(path: bundle + "/bin", scope: .bundle,
                  zh: "a-Shell 内置命令与 WASM 工具", en: "a-Shell bundled commands & WASM tools", inPath: true),
            Entry(path: bundle + "/Library/bin", scope: .bundle,
                  zh: "内置 Python 脚本命令", en: "Bundled Python console scripts", inPath: true),
            Entry(path: bundle + "/npm/bin", scope: .bundle,
                  zh: "npm / npx 命令", en: "npm / npx commands", inPath: true),
            Entry(path: bundle + "/node_modules/.bin", scope: .bundle,
                  zh: "Node 模块命令", en: "Node module commands", inPath: true),
            Entry(path: bundle + "/PkgSeed/Documents/bin", scope: .bundle,
                  zh: "预装 a-Shell pkg 命令（种子源）", en: "Bundled a-Shell pkg commands (seed source)", inPath: false)
        ]
    }

    static func directoryCount(_ path: String) -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: path))?.count ?? 0
    }

    static func existingEntries(includeSeed: Bool = true) -> [Entry] {
        let fm = FileManager.default
        return entries().filter { (includeSeed || $0.inPath) && fm.fileExists(atPath: $0.path) }
    }

    /// PATH 中应包含的命令目录（按优先级）。
    static func pathDirectories() -> [String] {
        let fm = FileManager.default
        return entries().filter { $0.inPath && fm.fileExists(atPath: $0.path) }.map(\.path)
    }

    static func searchDirectories() -> [String] {
        var dirs = entries().map(\.path)
        dirs.append(bundlePath)
        let envPath = getenv("PATH").map { String(cString: $0) } ?? ""
        dirs += envPath.split(separator: ":").map(String.init)
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func environmentMetadata() -> [String: String] {
        let fm = FileManager.default
        let all = entries().filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let bundleDirs = entries().filter { $0.scope == .bundle && fm.fileExists(atPath: $0.path) }.map(\.path)
        let dataDirs = entries().filter { $0.scope == .data && fm.fileExists(atPath: $0.path) }.map(\.path)
        return [
            "TERMINAL_JAILED_BUNDLE": bundlePath,
            "TERMINAL_JAILED_ROOT": workspacePath,
            "TERMINAL_JAILED_BIN_DIRS": all.joined(separator: ":"),
            "TERMINAL_JAILED_BUNDLE_BIN_DIRS": bundleDirs.joined(separator: ":"),
            "TERMINAL_JAILED_DATA_BIN_DIRS": dataDirs.joined(separator: ":"),
            "TERMINAL_JAILED_COMMAND_LINK": commandLinkPath,
            "TERMINAL_JAILED_COMMAND_GUIDE": commandLinkPath + "/README.txt"
        ]
    }

    /// Build/refresh the jailbreak-style mini root environment and its command/library/escape links.
    @discardableResult
    static func ensureWorkspaceLinks() -> String {
        MicroEnvironment.ensure()
    }

    /// Full command list for `helpall` (native builtins + every command symlink/directory entry).
    static func helpAllText() -> String {
        let native: [String] = [
            "help", "helpall", "clear", "pwd", "cd", "ls", "cat", "head", "tail", "grep", "find", "stat",
            "mkdir", "touch", "rm", "cp", "mv", "echo", "write", "append", "xxd", "hexdump", "base64", "sha256",
            "df", "date", "uname", "sw_vers", "hostname", "whoami", "id", "neofetch", "which", "env", "printenv",
            "timeout", "ps", "top", "kill", "sudo", "search", "websearch", "fetch", "curl", "skill", "agent",
            "sbxhelp", "sbx_status", "sbx_ls", "sbx_cat", "sbx_write", "sbx_rm", "sbx_containers", "sbx_sysgroups",
            "sbx_grant", "sbx_release", "sbx_probe", "sbx_paths", "roots", "sbx_remount", "exit", "export", "unset",
            "source", "alias", "history", "wc", "sort", "uniq", "tree", "du", "chmod", "sed", "ln", "readlink", "truncate",
            "umask", "xattr", "mktemp", "install", "pkg", "apt", "apt-get", "dpkg", "dpkg-deb", "termenv", "sh", "dash", "bash", "zsh"
        ]
        let all = Array(Set(native + allCommandNames())).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var lines: [String] = []
        if L10n.isEnglish {
            lines.append("Terminal_Jailed available commands (\(all.count)):")
        } else {
            lines.append("Terminal_Jailed 全部可用命令（\(all.count) 个）：")
        }
        var line = ""
        for name in all {
            if line.isEmpty {
                line = name
            } else if line.count + name.count + 2 > 96 {
                lines.append("  " + line)
                line = name
            } else {
                line += "  " + name
            }
        }
        if !line.isEmpty { lines.append("  " + line) }
        return lines.joined(separator: "\n")
    }

    /// All executable command names (for helpall / completion).
    static func allCommandNames() -> [String] {
        let fm = FileManager.default
        var names = Set<String>()
        for entry in entries() where entry.inPath {
            guard let files = try? fm.contentsOfDirectory(atPath: entry.path) else { continue }
            for file in files where !file.hasPrefix(".") {
                var name = file
                if name.hasSuffix(".wasm3") { name = String(name.dropLast(6)) }
                else if name.hasSuffix(".wasm") { name = String(name.dropLast(5)) }
                if !name.isEmpty { names.insert(name) }
            }
        }
        return names.sorted()
    }

    static func describeDirectories() -> String {
        let fm = FileManager.default
        var lines: [String] = []
        if L10n.isEnglish {
            lines.append("Terminal_Jailed command directories (PATH lookup order):")
        } else {
            lines.append("Terminal_Jailed 命令目录（PATH 查找顺序）：")
        }
        for entry in entries() {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: entry.path, isDirectory: &isDir) && isDir.boolValue
            let count = exists ? directoryCount(entry.path) : 0
            let tag = entry.scope == .bundle ? "[bundle]" : "[data]  "
            let pathTag = entry.inPath ? "PATH" : "seed"
            let desc = L10n.isEnglish ? entry.en : entry.zh
            let status = exists ? "\(count) entries" : "missing"
            lines.append("  \(tag) \(entry.path) · \(pathTag) · \(status) — \(desc)")
        }
        let root = workspacePath
        lines.append(L10n.isEnglish ? "root micro-env layout:" : "root 微型环境结构：")
        lines.append("  \(root)/usr/bin -> \(directoryCount(root + "/usr/bin")) commands; bin/sbin/usr/sbin -> usr/bin")
        lines.append("  \(root)/usr/lib, usr/include, usr/share, usr/libexec -> app libraries/dependencies")
        lines.append("  \(root)/Library -> \(bundlePath)/Library; AppBundle -> \(bundlePath)")
        for item in MicroEnvironment.escapeLinks {
            lines.append("  \(root)/\(item.name) -> \(item.path)")
        }
        lines.append("Tips: `env` prints environment; `env --dirs` prints this map; `which <cmd>` resolves a command; `helpall` lists all available commands.")
        return lines.joined(separator: "\n")
    }

    static func guideText() -> String {
        MicroEnvironment.guideText(linkedCommands: directoryCount(workspacePath + "/usr/bin"),
                                   escapeLinked: MicroEnvironment.escapeLinks.count)
    }

    /// Compact command directory summary for prompts.
    static func systemPromptSummary() -> String {
        describeDirectories()
    }

}

@MainActor
enum DeveloperTools {
    struct Package {
        let name: String
        let version: String
        let summary: String
        let commands: [String]
        let dependencies: [String]
    }

    static let packages: [Package] = [
        .init(name: "ashell", version: "2.4.0", summary: "a-Shell 2.4.0 运行时（32 并发 dash 池 + bash/zsh 兼容层 + clang/LLVM 22 + wasm 命令）", commands: ["sh", "dash", "bash", "zsh", "ios_system"], dependencies: ["terminal-env"]),
        .init(name: "terminal-env", version: "1.0", summary: "Terminal_Jailed 终端包环境（pkg/apt/dpkg/termenv）", commands: ["pkg", "apt", "apt-get", "dpkg", "termenv", "mkdeb", "plugin-run"], dependencies: []),
        .init(name: "vim", version: "9.1", summary: "Vim 文本编辑器", commands: ["vim", "vimdiff", "ex", "vi"], dependencies: []),
        .init(name: "git", version: "2.x", summary: "Git 版本控制（gitoxide/gix 兼容层）", commands: ["git", "gix", "ein"], dependencies: []),
        .init(name: "sqlite", version: "3.x", summary: "SQLite 3 数据库命令行", commands: ["sqlite3"], dependencies: []),
        .init(name: "gawk", version: "5.x", summary: "GNU awk 文本处理（a-Shell wasm）", commands: ["gawk", "awk"], dependencies: []),
        .init(name: "neofetch", version: "7.1", summary: "系统信息展示", commands: ["neofetch"], dependencies: []),
        .init(name: "mount", version: "1.0", summary: "挂载点列表", commands: ["mount"], dependencies: []),
        .init(name: "text-cmds", version: "1.0", summary: "文本处理套件（cat/grep/sed/sort/head/tail/wc…）", commands: ["cat", "grep", "sed", "sort", "uniq", "head", "tail", "wc", "tr", "cut", "tee"], dependencies: []),
        .init(name: "basic-cmds", version: "1.0", summary: "基础命令套件（basename/dirname/env/sleep/id/uptime…）", commands: ["basename", "dirname", "env", "printenv", "id", "sleep", "uname", "uptime", "which", "xargs", "true", "false"], dependencies: ["adv-cmds"]),
        .init(name: "adv-cmds", version: "1.0", summary: "高级基础命令（bc/dc/cal/col/expand/fold/join/paste/split/units/watch…）", commands: ["bc", "dc", "cal", "col", "expand", "unexpand", "fold", "join", "paste", "split", "pr", "units", "hexdump", "watch"], dependencies: []),
        .init(name: "file-cmds", version: "5.45", summary: "file 文件类型识别（libmagic 兼容；Mach-O/ELF/图片/压缩包/归档/plist/脚本等）", commands: ["file"], dependencies: []),
        .init(name: "doc-cmds", version: "1.14", summary: "文档与手册命令（man/apropos/whatis/mandoc，使用 a-Shell mandoc 运行时）", commands: ["man", "apropos", "whatis", "mandoc", "mandocdb"], dependencies: ["ashell"]),
        .init(name: "network-cmds", version: "1.0", summary: "网络诊断套件（ifconfig/netstat/route/arp/ping/ping6/traceroute/traceroute6）", commands: ["ifconfig", "netstat", "route", "arp", "ping", "ping6", "traceroute", "traceroute6"], dependencies: ["ashell"]),
        .init(name: "darwintools", version: "1.2", summary: "Darwin 工具集（原生 Mach-O 解析：otool/nm/size/strings/lipo + codesign/ldid/zsign ad-hoc 签名）", commands: ["otool", "nm", "size", "strings", "strip", "ar", "lipo", "codesign", "ldid", "zsign"], dependencies: ["clang"]),
        .init(name: "xcode-toolchain", version: "27.0", summary: "端侧 iOS App 构建链（iPhoneOS 27.0 SDK + clang/LLVM 22 + ld64.lld + xcodebuild/xcrun + codesign/ldid/zsign）", commands: ["xcodebuild", "xcrun", "xcode-select", "clang", "clang++", "cc", "c++", "ld", "ld64.lld", "swift", "swiftc", "codesign", "ldid", "zsign", "actool"], dependencies: ["ashell", "darwintools"]),
        .init(name: "remote-cmds", version: "1.0", summary: "远程命令套件（telnet/rlogin/rsh/rcp/nc/ncat）", commands: ["telnet", "rlogin", "rsh", "rcp", "ncat", "nc"], dependencies: ["ncat", "ashell"]),
        .init(name: "nmap", version: "7.9", summary: "网络端口扫描（原生 TCP connect 扫描）", commands: ["nmap"], dependencies: []),
        .init(name: "speedtest-cli", version: "2.1", summary: "网络测速（Cloudflare/OVH 下载测速）", commands: ["speedtest-cli", "speedtest"], dependencies: []),
        .init(name: "adb-tools", version: "35.0", summary: "Android Debug Bridge 工具（adb connect/devices/shell/fastboot 兼容；原生 TCP ADB 协议客户端）", commands: ["adb", "fastboot"], dependencies: []),
        .init(name: "ipsw", version: "1.0", summary: "iOS IPSW 固件工具（ipsw.me 版本列表/下载、本地 IPSW 元数据解析与按需解压）", commands: ["ipsw"], dependencies: []),
        .init(name: "idevicerestore", version: "1.0", summary: "iOS 固件恢复兼容入口（idevicerestore/irecovery/img4tool；沙盒无 USB/libusb 直连）", commands: ["idevicerestore", "irecovery", "img4tool"], dependencies: ["libirecovery"]),
        .init(name: "libirecovery", version: "1.0", summary: "irecovery 运行库（依赖）", commands: [], dependencies: []),
        .init(name: "libimobiledevice", version: "1.3", summary: "iOS 设备通信工具（idevice_id/ideviceinfo/idevicepair/idevicesyslog/idevicescreenshot；USB 沙盒兼容层）", commands: ["idevice_id", "ideviceinfo", "idevicepair", "idevicesyslog", "idevicescreenshot", "idevicebackup2"], dependencies: ["libplist"]),
        .init(name: "libplist", version: "2.6", summary: "plist 转换工具 plistutil（XML/Binary/JSON 互转）", commands: ["plistutil"], dependencies: []),
        .init(name: "frida", version: "16.5", summary: "Frida 动态插桩兼容入口（frida/frida-ps/frida-trace/frida-ls-devices；探测本机 frida-server 端口）", commands: ["frida", "frida-ps", "frida-trace", "frida-ls-devices", "frida-kill"], dependencies: []),
        .init(name: "objection", version: "1.11", summary: "Objection 运行时移动安全测试框架兼容入口（基于 Frida）", commands: ["objection"], dependencies: ["frida"]),
        .init(name: "radare2", version: "5.9", summary: "逆向分析工具（r2/rabin2/rahash2/radiff2/rafind2 子集）", commands: ["radare2", "r2", "rabin2", "rahash2", "radiff2", "rafind2", "rasm2"], dependencies: []),
        .init(name: "class-dump", version: "4.0", summary: "从 Mach-O 符号表提取 Objective-C 类名与符号", commands: ["class-dump"], dependencies: []),
        .init(name: "ldid", version: "2.1", summary: "端侧 ad-hoc Mach-O 签名器（ldid -S / codesign / zsign，注入 CodeDirectory + Entitlements）", commands: ["ldid"], dependencies: []),
        .init(name: "debugserver", version: "1.0", summary: "LLDB 调试服务兼容入口（沙盒无法附加其他进程，提供命令与说明）", commands: ["debugserver", "lldb"], dependencies: []),
        .init(name: "cycript", version: "0.9", summary: "Cycript 运行时兼容入口（沙盒限制说明）", commands: ["cycript"], dependencies: []),
        .init(name: "jtool2", version: "2.0", summary: "Mach-O 分析兼容入口（映射到 otool/nm/class-dump 子集）", commands: ["jtool2"], dependencies: ["darwintools"]),
        .init(name: "perl", version: "5.40", summary: "Perl 解释器", commands: ["perl", "perl5"], dependencies: []),
        .init(name: "python3", version: "3.13", summary: "Python 3 解释器与 pip", commands: ["python3", "python", "pip3"], dependencies: []),
        .init(name: "apt", version: "2.3", summary: "APT 兼容命令行前端", commands: ["apt", "apt-get", "apt-cache"], dependencies: ["dpkg", "terminal-env"]),
        .init(name: "dpkg", version: "1.22", summary: "dpkg 兼容命令行前端", commands: ["dpkg", "dpkg-deb"], dependencies: ["terminal-env"]),
        .init(name: "curl", version: "8.x", summary: "curl 网络传输工具", commands: ["curl"], dependencies: []),
        .init(name: "nginx", version: "1.27", summary: "Nginx 兼容入口（a-Shell 未内置 nginx 服务端）", commands: ["nginx"], dependencies: []),
        .init(name: "ncat", version: "0.9", summary: "Ncat/Netcat 网络连接工具", commands: ["ncat", "nc"], dependencies: []),
        .init(name: "openssh-client", version: "9.9", summary: "OpenSSH 客户端（ssh/scp/sftp/ssh-keygen）", commands: ["ssh", "scp", "sftp", "ssh-keygen", "ssh-agent", "ssh-add"], dependencies: ["openssh-common"]),
        .init(name: "openssh-server", version: "9.9", summary: "内置 SSH/SFTP 服务端（libssh 进程内实现，端口 2222，用户 mobile/root/terminal_jailed，密码 alpine）", commands: ["sshd"], dependencies: ["openssh-common"]),
        .init(name: "openssh-common", version: "9.9", summary: "OpenSSH 公共组件", commands: [], dependencies: []),
        .init(name: "ffmpeg", version: "7.x", summary: "音视频处理（ffmpeg/ffprobe）", commands: ["ffmpeg", "ffprobe"], dependencies: []),
        .init(name: "zip", version: "3.0", summary: "ZIP 压缩/解压（a-Shell wasm zip/unzip）", commands: ["zip", "unzip", "funzip", "zipnote", "zipsplit"], dependencies: []),
        .init(name: "gzip", version: "1.13", summary: "gzip 压缩/解压", commands: ["gzip", "gunzip", "zcat"], dependencies: []),
        .init(name: "unrar", version: "7.0", summary: "RAR 解压", commands: ["unrar"], dependencies: []),
        .init(name: "7zip", version: "24.0", summary: "7-Zip 兼容入口（.zip/.rar 转交 unzip/unrar；不支持 .7z 编解码）", commands: ["7z", "7za", "7zr"], dependencies: []),
        .init(name: "rar", version: "7.0", summary: "RAR 工具（rar a 生成标准 RAR4 存储模式归档；l/t/x 转交 unrar；unrar 解压）", commands: ["rar"], dependencies: []),
        .init(name: "clang", version: "22", summary: "Clang/LLVM 编译器与 wasm32-wasip1 C/C++ SDK（内置 sysroot）", commands: ["clang", "clang++", "cc", "c++", "ld", "llvm-ar", "wasm-ld"], dependencies: ["darwintools"]),
        .init(name: "openssl", version: "3.0", summary: "OpenSSL 库与命令行", commands: ["openssl"], dependencies: []),
        .init(name: "libssl3", version: "3.0", summary: "OpenSSL 运行库（依赖）", commands: [], dependencies: []),
        .init(name: "libcurl4", version: "8.x", summary: "libcurl 运行库（依赖）", commands: [], dependencies: ["libssl3"]),
        .init(name: "libssh2", version: "1.11", summary: "libssh2 运行库（依赖）", commands: [], dependencies: ["libssl3"]),
        .init(name: "ncurses", version: "6.5", summary: "终端界面库（依赖）", commands: [], dependencies: []),
        .init(name: "libsqlite3", version: "3.x", summary: "SQLite 运行库（依赖）", commands: [], dependencies: []),
    ]

    private static let installedKey = "terminal_jailed.terminal.packages.installed.v3"
    private static var installed: Set<String> = {
        if let saved = UserDefaults.standard.stringArray(forKey: installedKey) {
            return Set(saved)
        }
        // Developer 版默认预装全部套件。
        return Set(packages.map(\.name))
    }()

    static var prefixURL: URL {
        ModelStore.documentsDirectory.appendingPathComponent(".terminal", isDirectory: true)
    }

    static var prefixPath: String { prefixURL.path }

    private static var prefixEnsured = false

    static func ensurePrefix() {
        if prefixEnsured { return }
        prefixEnsured = true
        let fm = FileManager.default
        for sub in ["bin", "sbin", "lib", "include", "share/man", "etc/apt",
                    "var/lib/dpkg/info", "var/lib/apt/lists",
                    "var/cache/apt/archives", "var/log", "tmp", "repo/pool", "home"] {
            try? fm.createDirectory(at: prefixURL.appendingPathComponent(sub, isDirectory: true),
                                    withIntermediateDirectories: true)
        }
        let status = prefixURL.appendingPathComponent("var/lib/dpkg/status")
        if !fm.fileExists(atPath: status.path) {
            let lines = packages.filter { installed.contains($0.name) }.map { pkg in
                "Package: \(pkg.name)\nVersion: \(pkg.version)\nStatus: install ok installed\nDescription: \(pkg.summary)\n"
            }.joined(separator: "\n")
            try? lines.write(to: status, atomically: true, encoding: .utf8)
        }
        // 填充 .terminal/bin：链接 App bundle 中实际可用的脚本与 wasm 命令，避免空目录。
        let bundleBin = Bundle.main.bundlePath + "/bin"
        let linkNames = ["pkg", "apt", "apt-get", "dpkg", "dpkg-deb", "termenv", "mkdeb", "plugin-run",
                         "pip", "pip3", "gawk.wasm", "zip.wasm3", "unzip.wasm3", "sqlite3.wasm3",
                         "funzip.wasm3", "zipnote.wasm3", "zipsplit.wasm3"]
        for name in linkNames {
            let target = bundleBin + "/" + name
            guard fm.fileExists(atPath: target) else { continue }
            let link = prefixPath + "/bin/" + name
            if let existing = try? fm.destinationOfSymbolicLink(atPath: link), existing == target { continue }
            try? fm.removeItem(atPath: link)
            try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)
        }
        // 写入环境说明，便于探查 .terminal 目录时了解可用命令。
        let readme = prefixURL.appendingPathComponent("README.txt")
        if !fm.fileExists(atPath: readme.path) {
            try? """
            Terminal_Jailed Developer terminal prefix
            ---------------------------------
            bin/     pkg/apt/dpkg/termenv 及其它命令包装（指向 App bundle 实际脚本）
            etc/     profile / apt 配置
            var/     dpkg 状态与 apt 索引
            repo/    本地包仓库目录
            """.write(to: readme, atomically: true, encoding: .utf8)
        }

        let profile = prefixURL.appendingPathComponent("etc/profile")
        let profileText = """
        # Terminal_Jailed developer terminal environment
        TERM_ROOT="$HOME/Documents/.terminal"
        export TERM_ROOT
        PREFIX="$TERM_ROOT"
        export PREFIX
        PATH="$TERM_ROOT/bin:$TERM_ROOT/sbin:$PREFIX/../bin:$PATH"
        export PATH
        """
        try? profileText.write(to: profile, atomically: true, encoding: .utf8)
    }

    private static func saveInstalled() {
        UserDefaults.standard.set(Array(installed).sorted(), forKey: installedKey)
        ensureStatusFile()
    }

    private static func ensureStatusFile() {
        let status = prefixURL.appendingPathComponent("var/lib/dpkg/status")
        let lines = packages.filter { installed.contains($0.name) }.map { pkg in
            "Package: \(pkg.name)\nVersion: \(pkg.version)\nStatus: install ok installed\nDescription: \(pkg.summary)\n"
        }.joined(separator: "\n")
        try? FileManager.default.createDirectory(at: status.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? lines.write(to: status, atomically: true, encoding: .utf8)
    }

    private static func findPackage(_ name: String) -> Package? {
        let key = name.lowercased()
        return packages.first {
            $0.name.lowercased() == key
                || $0.commands.contains { $0.lowercased() == key }
        }
    }

    // MARK: - Entry point

    /// 返回 nil 表示交回 TerminalSession 继续处理。
    static func run(command: String,
                    args: [String],
                    cwd: String,
                    workspace: WorkspaceManager,
                    rawLine: String = "",
                    timeout: TimeInterval? = nil,
                    control: AShellRunControl? = nil) async -> String? {
        ensurePrefix()
        switch command {
        case "pkg", "pkg-ashell", "apkg":
            // 使用 a-Shell 原生 pkg（$APPDIR/bin/pkg 脚本）：从 a-Shell-commands 软件源下载
            // packages/<name> 安装脚本并通过 dash 执行，安装文件到 ~/Documents/bin、~/Library 等。
            guard AShellBridge.shared.isAvailable else {
                return L10n.pick(zh: "pkg: 需要 a-Shell 运行时（仅 Developer 版嵌入 AShellRuntime 后可用）", en: "pkg: requires the a-Shell runtime (available when the Developer edition embeds AShellRuntime)")
            }
            let nativeArgs = args.map(shellQuote).joined(separator: " ")
            let line = "pkg" + (nativeArgs.isEmpty ? "" : " " + nativeArgs)
            return await AShellBridge.shared.run(line, cwd: cwd, timeout: timeout, control: control)
        case "apt", "apt-get", "apt-cache":
            return apt(command: command, args: args)
        case "dpkg", "dpkg-deb":
            return dpkg(command: command, args: args)
        case "termenv":
            return termenv(args)
        case "bash", "zsh":
            guard AShellBridge.shared.isAvailable else {
                return L10n.pick(zh: "\(command): 需要 a-Shell 运行时（仅 Developer 版嵌入 AShellRuntime 后可用）", en: "\(command): requires the a-Shell runtime (available when the Developer edition embeds AShellRuntime)")
            }
            return await runCompatShell(shell: command, args: args, cwd: cwd, workspace: workspace, timeout: timeout, control: control)
        case "sh", "dash":
            guard AShellBridge.shared.isAvailable else {
                return "\(command): 需要 a-Shell 运行时（仅 Developer 版嵌入 AShellRuntime 后可用）"
            }
            let stripped = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = stripped.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            let rest = parts.count > 1 ? String(parts[1]) : ""
            // a-Shell 2.4.0 内置 POSIX dash 框架（支持 ; && | 重定向等完整 POSIX 语法）；
            // sh 映射到 dash（a-Shell 自带的 sh_main 不支持分号等语法）。
            return await AShellBridge.shared.run("dash" + (rest.isEmpty ? "" : " " + rest), cwd: cwd, timeout: timeout, control: control)
        case "ashell", "ashell-runtime":
            return ashellStatus()
        case "sqlite3":
            return sqlite3FromRaw(rawLine, fallback: args)
        case "mount":
            return mount(args)
        case "neofetch":
            return neofetch()
        case "nmap":
            return await nmap(args)
        case "speedtest-cli", "speedtest":
            return await speedtest()
        case "ncat", "nc":
            return await netcat(args)
        case "gawk":
            guard AShellBridge.shared.isAvailable else {
                return L10n.pick(zh: "gawk: 需要 a-Shell 运行时（gawk.wasm3 随 Developer 版嵌入）", en: "gawk: requires the a-Shell runtime (gawk.wasm3 is bundled with the Developer edition)")
            }
            return await AShellBridge.shared.run(rawLine, cwd: cwd, timeout: timeout, control: control)
        case "zip", "unzip", "funzip", "zipnote", "zipsplit", "zipcloak", "unzipsfx", "zcat":
            guard AShellBridge.shared.isAvailable else {
                return L10n.pick(zh: "\(command): 需要 a-Shell 运行时（Developer 版内置 zip/unzip wasm 命令）", en: "\(command): requires the a-Shell runtime (the Developer edition bundles zip/unzip wasm commands)")
            }
            let bridgeLine = command == "zcat" ? "gunzip -c " + args.map(shellQuote).joined(separator: " ") : rawLine
            return await AShellBridge.shared.run(bridgeLine, cwd: cwd, timeout: timeout, control: control)
        case "7z", "7za", "7zr":
            return await sevenZip(args: args, rawLine: rawLine, cwd: cwd)
        case "rar":
            return await rar(args: args, rawLine: rawLine, cwd: cwd, workspace: workspace)
        case "sshd":
            return sshd(args: args)
        case "nginx":
            let lower = args.map { $0.lowercased() }
            if lower.contains("-v") || lower.contains("-V") {
                return L10n.pick(zh: "nginx: 兼容入口（a-Shell 2.4.0 未内置 nginx 服务端/模块）", en: "nginx: compatibility entry (a-Shell 2.4.0 does not bundle nginx server/modules)")
            }
            if lower.contains("-t") || lower.contains("-T") {
                return L10n.pick(zh: "nginx: 配置测试不可用（未内置 nginx）；静态文件服务可使用：python3 -m http.server 8080", en: "nginx: configuration testing is unavailable (nginx is not bundled); use python3 -m http.server 8080 for static files")
            }
            if lower.contains("-s") {
                return L10n.pick(zh: "nginx: 没有由 Terminal_Jailed 启动的 nginx 进程可控制；python3 -m http.server 在后台线程运行，退出 App 后自动停止。", en: "nginx: no nginx process started by Terminal_Jailed to control; python3 -m http.server runs in a background thread and stops when the App exits.")
            }
            return L10n.pick(zh: "nginx: a-Shell 2.4.0 未内置 nginx 二进制。可用 a-Shell Python 启动静态服务器：python3 -m http.server 8080（默认当前目录，前台运行直到退出；终端默认不设超时，如需限制可加 timeout 命令）", en: "nginx: a-Shell 2.4.0 does not bundle an nginx binary. Use a-Shell Python to start a static server: python3 -m http.server 8080 (serves the current directory in the foreground until exited; the terminal has no timeout by default — prefix with `timeout <seconds>` if you want a limit)")
        case "git":
            return await git(args, cwd: cwd)
        case "curl":
            if AShellBridge.shared.isAvailable { return nil }
            return await curlFallback(args, cwd: cwd)
        case "file":
            return fileCommand(args: args, cwd: cwd)
        case "netstat", "route", "arp":
            return networkInspectCommand(command: command, args: args)
        case "traceroute", "traceroute6":
            return await tracerouteCommand(command: command, args: args)
        case "rsh", "rcp":
            return remoteCompatCommand(command: command, args: args, cwd: cwd)
        case "adb", "fastboot":
            return await adbCommand(command: command, args: args)
        case "ipsw":
            return await ipswCommand(args: args, cwd: cwd, workspace: workspace)
        case "idevicerestore", "irecovery", "img4tool":
            return iosRestoreCompat(command: command, args: args)
        case "idevice_id", "ideviceinfo", "idevicepair", "idevicesyslog", "idevicescreenshot", "idevicebackup2":
            return libimobileCompat(command: command, args: args)
        case "plistutil":
            return plistutilCommand(args: args, cwd: cwd)
        case "frida", "frida-ps", "frida-trace", "frida-ls-devices", "frida-kill":
            return await fridaCommand(command: command, args: args)
        case "objection", "cycript":
            return reverseCompat(command: command, args: args)
        case "r2", "radare2", "rabin2", "radiff2", "rahash2", "rafind2", "rasm2":
            return await radareCommand(command: command, args: args, cwd: cwd)
        case "class-dump":
            return classDumpCommand(args: args, cwd: cwd)
        case "codesign", "ldid", "zsign":
            return await IOSSigner.command(name: command, args: args, cwd: cwd)
        case "otool", "nm", "strings", "lipo", "size", "jtool2":
            return darwinToolCommand(command: command, args: args, cwd: cwd)
        case "debugserver", "lldb":
            return debugCompat(command: command, args: args)
        case "watch":
            return L10n.pick(zh: "watch: 行式终端不支持全屏刷新；可用 `while true; do <cmd>; sleep 2; done`（终端默认不设超时，可加 timeout 限制运行时间）。", en: "watch: line-oriented terminals do not support full-screen refresh; use `while true; do <cmd>; sleep 2; done` instead (no timeout by default; prefix with `timeout <seconds>` to limit it).")
        case "peakdebug", "peakdbg", "iosdebug":
            return await deviceDebugCLI(args: args, cwd: cwd, timeout: timeout)
        case "xcrun":
            return await IOSBuildChain.xcrun(args: args, cwd: cwd, timeout: timeout)
        case "xcode-select":
            return IOSBuildChain.xcodeSelectCommand(args: args)
        case "xcodebuild":
            return await IOSBuildChain.xcodebuild(args: args, cwd: cwd)
        case "swift", "swiftc":
            return await IOSBuildChain.swiftCommand(name: command, args: args, cwd: cwd)
        case "clang", "clang++", "cc", "c++":
            let joined = args.joined(separator: " ")
            if args.first == "--ios-sdk" || joined.contains("arm64-apple-ios") || joined.contains("iphoneos") ||
                joined.contains("iPhoneOS") || args.contains(where: { $0.hasPrefix("-isysroot") }) {
                return await IOSBuildChain.clangCommand(name: command, args: args, cwd: cwd, forceIOS: true)
            }
            return nil
        case "which":
            return whichLookup(args)
        default:
            return nil
        }
    }

    /// bash/zsh 兼容入口：支持 -c、脚本文件、常见选项与 bash/zsh 语法翻译，
    /// 实际在并发 dash 池上执行（32 个并发槽位，不再受 6 个 dash 限制）。
    static func runCompatShell(shell: String,
                               args: [String],
                               cwd: String,
                               workspace: WorkspaceManager?,
                               timeout: TimeInterval? = nil,
                               control: AShellRunControl? = nil) async -> String {
        if args.contains("--version") || args.contains("-version") || args.first == "-V" {
            return ShellCompat.versionLine(for: shell)
        }
        if args.contains("--help") || args.contains("-h") {
            return ShellCompat.helpText(for: shell)
        }
        var index = 0
        var commandString: String?
        var scriptPath: String?
        var modeFlags = Set<Character>()
        var parseOptions = true
        while index < args.count {
            let arg = args[index]
            if parseOptions, arg == "--" {
                parseOptions = false
                index += 1
                continue
            }
            if parseOptions, arg == "-c" {
                guard index + 1 < args.count else { return "\(shell): -c requires a command" }
                commandString = args[index + 1]
                index += 2
                break
            }
            if parseOptions, arg == "-s" {
                index += 1
                break
            }
            if parseOptions, arg == "-o" || arg == "-O" || arg == "+o" {
                index += 1
                if index < args.count { index += 1 }
                continue
            }
            if parseOptions, arg.hasPrefix("--") {
                index += 1
                continue
            }
            if parseOptions, arg.hasPrefix("-"), arg.count > 1 {
                let flags = arg.dropFirst()
                if flags.allSatisfy({ "euxlfivnxr".contains($0) }) {
                    for flag in flags { modeFlags.insert(flag) }
                    index += 1
                    continue
                }
            }
            if scriptPath == nil {
                scriptPath = arg
                index += 1
                break
            }
            break
        }
        let tail = Array(args[min(index, args.count)...])
        let rawScript: String
        let positional: [String]
        if let commandString {
            rawScript = commandString
            positional = tail.isEmpty ? [shell] : tail
        } else if let scriptPath {
            let resolved = compatResolvePath(scriptPath, cwd: cwd, workspace: workspace)
            var data: Data?
            if let workspace, let allowed = try? workspace.read(resolved, maxBytes: 2_000_000) {
                data = allowed
            } else {
                data = FileManager.default.contents(atPath: resolved)
            }
            guard let data else { return "\(shell): \(scriptPath): No such file or directory" }
            guard let text = String(data: data, encoding: .utf8) else {
                return "\(shell): \(scriptPath): not a text script"
            }
            rawScript = text
            positional = [scriptPath] + tail
        } else {
            return ShellCompat.helpText(for: shell)
        }
        var prefix = ""
        if modeFlags.contains("e") { prefix += "set -e\n" }
        if modeFlags.contains("u") { prefix += "set -u\n" }
        if modeFlags.contains("x") { prefix += "set -x\n" }
        let translated = prefix + ShellCompat.translate(rawScript, shell: shell)
        var line = "dash -c " + shellQuote(translated)
        for value in positional { line += " " + shellQuote(value) }
        return await AShellBridge.shared.run(line, cwd: cwd, timeout: timeout, control: control)
    }

    private static func compatResolvePath(_ path: String, cwd: String, workspace: WorkspaceManager?) -> String {
        let joined: String
        if path.hasPrefix("/") {
            joined = path
        } else if path.hasPrefix("~/") {
            joined = NSHomeDirectory() + "/" + path.dropFirst(2)
        } else {
            joined = (cwd as NSString).appendingPathComponent(path)
        }
        let normalized = workspace?.normalizeAppPath(joined) ?? joined
        return URL(fileURLWithPath: normalized).standardizedFileURL.path
    }

    private static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        if value.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - pkg / apt / dpkg / termenv

    private static func pkg(_ args: [String]) -> String {
        guard let sub = args.first?.lowercased() else {
            return L10n.pick(
                zh: """
                pkg 1.0 · Terminal_Jailed developer package manager
                用法：pkg <command>
                  list [--all]        列出已安装/全部套件
                  search <关键词>     搜索套件
                  show <套件>         查看套件信息与依赖
                  install <套件…>     安装套件及其依赖
                  remove <套件…>      卸载套件
                  update              刷新内置软件源
                  which <命令>        查看命令属于哪个套件
                """,
                en: """
                pkg 1.0 · Terminal_Jailed developer package manager
                Usage: pkg <command>
                  list [--all]        list installed/all packages
                  search <keyword>    search packages
                  show <package>      show package information and dependencies
                  install <package...> install packages and their dependencies
                  remove <package...> remove packages
                  update              refresh the built-in package index
                  which <command>     show which package provides a command
                """)
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            let all = rest.contains("--all") || rest.contains("-a")
            let items = packages.filter { all || installed.contains($0.name) }
            let header = all
                ? L10n.pick(zh: "共 \(packages.count) 个套件（● 已安装）", en: "\(packages.count) packages total (● installed)")
                : L10n.pick(zh: "已安装 \(items.count) 个套件", en: "\(items.count) installed packages")
            let rows = items.map { pkg in
                "\(installed.contains(pkg.name) ? "●" : "○") \(pkg.name.leftPadded(to: 16)) \(pkg.version.leftPadded(to: 8)) \(pkg.summary)"
            }
            return ([header] + rows).joined(separator: "\n")
        case "search":
            let needle = rest.joined(separator: " ").lowercased()
            let hits = packages.filter {
                needle.isEmpty || $0.name.lowercased().contains(needle) || $0.summary.lowercased().contains(needle)
                    || $0.commands.contains { $0.lowercased().contains(needle) }
            }
            return hits.isEmpty
                ? L10n.pick(zh: "没有找到匹配的套件", en: "No matching packages found")
                : hits.map { "\($0.name) \($0.version) - \($0.summary)" }.joined(separator: "\n")
        case "show", "info":
            guard let name = rest.first, let pkg = findPackage(name) else {
                return L10n.pick(zh: "未找到套件：\(rest.first ?? "")", en: "Package not found: \(rest.first ?? "")")
            }
            return """
            Package: \(pkg.name)
            Version: \(pkg.version)
            Status: \(installed.contains(pkg.name) ? "install ok installed" : "not installed")
            Description: \(pkg.summary)
            Commands: \(pkg.commands.isEmpty ? "-" : pkg.commands.joined(separator: ", "))
            Depends: \(pkg.dependencies.isEmpty ? "-" : pkg.dependencies.joined(separator: ", "))
            """
        case "install", "add":
            guard !rest.isEmpty else {
                return L10n.pick(zh: "用法：pkg install <套件…>", en: "Usage: pkg install <package...>")
            }
            var output: [String] = []
            var toInstall: [String] = []
            func collect(_ name: String) {
                if name.lowercased() == "openssh" {
                    collect("openssh-client")
                    collect("openssh-server")
                    return
                }
                guard let pkg = findPackage(name) else {
                    output.append(L10n.pick(zh: "未找到套件：\(name)", en: "Package not found: \(name)"))
                    return
                }
                if toInstall.contains(pkg.name) { return }
                for dep in pkg.dependencies { collect(dep) }
                toInstall.append(pkg.name)
            }
            for name in rest { collect(name) }
            var newly: [String] = []
            for name in toInstall where !installed.contains(name) {
                installed.insert(name)
                newly.append(name)
            }
            saveInstalled()
            if newly.isEmpty && !toInstall.isEmpty {
                output.append(L10n.pick(zh: "已安装（无需变更）：", en: "Already installed (no changes): ")
                    + toInstall.joined(separator: ", "))
            } else if !newly.isEmpty {
                output.append(L10n.pick(zh: "已安装：", en: "Installed: ") + newly.joined(separator: ", "))
            }
            let deps = Set(toInstall.flatMap { name in
                packages.first(where: { $0.name == name })?.dependencies ?? []
            })
            output.append(L10n.pick(zh: "依赖：", en: "Dependencies: ")
                + (deps.isEmpty ? L10n.pick(zh: "无", en: "none") : deps.sorted().joined(separator: ", ")))
            return output.joined(separator: "\n")
        case "remove", "uninstall", "del":
            guard !rest.isEmpty else {
                return L10n.pick(zh: "用法：pkg remove <套件…>", en: "Usage: pkg remove <package...>")
            }
            var output: [String] = []
            for name in rest {
                guard let pkg = findPackage(name) else {
                    output.append(L10n.pick(zh: "未找到套件：\(name)", en: "Package not found: \(name)"))
                    continue
                }
                if installed.remove(pkg.name) != nil {
                    output.append(L10n.pick(zh: "已卸载：\(pkg.name)", en: "Removed: \(pkg.name)"))
                } else {
                    output.append(L10n.pick(zh: "未安装：\(pkg.name)", en: "Not installed: \(pkg.name)"))
                }
            }
            saveInstalled()
            return output.joined(separator: "\n")
        case "update", "upgrade":
            ensurePrefix()
            ensureStatusFile()
            return L10n.pick(
                zh: "内置软件源已是最新（\(packages.count) 个套件，本地前缀 \(prefixPath)）",
                en: "Built-in package index is up to date (\(packages.count) packages, local prefix \(prefixPath))")
        case "which":
            guard let cmd = rest.first else {
                return L10n.pick(zh: "用法：pkg which <命令>", en: "Usage: pkg which <command>")
            }
            if let pkg = findPackage(cmd) {
                return L10n.pick(
                    zh: "\(cmd) 由套件 \(pkg.name) \(pkg.version) 提供\(installed.contains(pkg.name) ? "" : "（未安装）")",
                    en: "\(cmd) is provided by package \(pkg.name) \(pkg.version)\(installed.contains(pkg.name) ? "" : " (not installed)")")
            }
            return L10n.pick(zh: "未找到命令：\(cmd)", en: "Command not found: \(cmd)")
        case "files":
            guard let name = rest.first, let pkg = findPackage(name) else {
                return L10n.pick(zh: "未找到套件", en: "Package not found")
            }
            return pkg.commands.isEmpty
                ? L10n.pick(zh: "\(pkg.name) 只有依赖库", en: "\(pkg.name) contains only dependency libraries")
                : pkg.commands.joined(separator: "\n")
        default:
            return L10n.pick(
                zh: "pkg: 未知命令 \(sub)。运行 pkg 查看帮助。",
                en: "pkg: unknown command \(sub). Run pkg for help.")
        }
    }

    private static func apt(command: String, args: [String]) -> String {
        let aptUsage = L10n.pick(
            zh: "用法：apt <update|install|remove|search|show|list> …",
            en: "Usage: apt <update|install|remove|search|show|list> ...")
        guard let sub = args.first?.lowercased(), sub != "--help", sub != "-h", sub != "help" else {
            return aptUsage
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "update":
            return pkg(["update"])
        case "install":
            return pkg(["install"] + rest)
        case "remove", "purge", "autoremove":
            return pkg(["remove"] + rest)
        case "search":
            return pkg(["search"] + rest)
        case "show":
            return pkg(["show"] + rest)
        case "list":
            return pkg(["list", "--all"])
        default:
            return L10n.pick(zh: "apt: 不支持的命令 \(sub)", en: "apt: unsupported command \(sub)")
        }
    }

    private static func dpkg(command: String, args: [String]) -> String {
        if command == "dpkg-deb" {
            return L10n.pick(
                zh: "dpkg-deb: 当前环境支持 pkg/apt 套件管理；.deb 原生二进制无法在非越狱沙盒中直接执行。",
                en: "dpkg-deb: use pkg/apt for package management in this environment; native .deb binaries cannot be executed directly in the non-jailbroken sandbox.")
        }
        let dpkgUsage = L10n.pick(
            zh: "用法：dpkg <-l|-s <pkg>|-L <pkg>|--print-architecture>",
            en: "Usage: dpkg <-l|-s <pkg>|-L <pkg>|--print-architecture>")
        guard let first = args.first else { return dpkgUsage }
        if first == "--help" || first == "-h" || first == "help" { return dpkgUsage }
        switch first {
        case "-l", "--list":
            let filter = args.dropFirst().first
            let items = packages.filter { installed.contains($0.name) && (filter == nil || $0.name.contains(filter!)) }
            var lines = ["Desired=Unknown/Install/Remove| Status=Not/Inst/Conf-files/Unpacked/halF-conf/Half-inst/trig-aWait/Trig-pend"]
            lines.append("| Status=Not/Inst/Conf-files/Unpacked/halF-conf/Half-inst/trig-aWait/Trig-pend")
            lines.append("ii  " + "Name".leftPadded(to: 18) + "Version".leftPadded(to: 10) + "Description")
            for p in items {
                lines.append("ii  \(p.name.leftPadded(to: 18))\(p.version.leftPadded(to: 10))\(p.summary)")
            }
            return lines.joined(separator: "\n")
        case "-s", "--status":
            guard let name = args.dropFirst().first, let pkg = findPackage(name) else {
                return L10n.pick(zh: "dpkg-query: 未找到套件 \(args.dropFirst().first ?? "")",
                                 en: "dpkg-query: package not found: \(args.dropFirst().first ?? "")")
            }
            return "Package: \(pkg.name)\nStatus: \(installed.contains(pkg.name) ? "install ok installed" : "deinstall ok config-files")\nVersion: \(pkg.version)\nDepends: \(pkg.dependencies.joined(separator: ", "))"
        case "-L", "--listfiles":
            guard let name = args.dropFirst().first, let pkg = findPackage(name) else {
                return L10n.pick(zh: "dpkg: 未找到套件", en: "dpkg: package not found")
            }
            return ([prefixPath + "/bin/" + pkg.name] + pkg.commands.map { prefixPath + "/bin/" + $0 }).joined(separator: "\n")
        case "--print-architecture":
            return "iphoneos-arm64"
        case "-i", "--install":
            return L10n.pick(
                zh: "dpkg: .deb 原生二进制无法在非越狱 App 沙盒中执行；请使用 pkg install <套件>（已内置全部请求的套件）。",
                en: "dpkg: native .deb binaries cannot be executed in the non-jailbroken App sandbox; use pkg install <package> (all requested packages are bundled).")
        case "--version":
            return "Debian dpkg compatibility layer 1.22 (Terminal_Jailed pkg)"
        default:
            return L10n.pick(zh: "dpkg: 不支持的选项 \(first)", en: "dpkg: unsupported option \(first)")
        }
    }

    private static func termenv(_ args: [String]) -> String {
        let sub = args.first?.lowercased() ?? "status"
        switch sub {
        case "init":
            ensurePrefix()
            return L10n.pick(zh: "termenv 前缀已初始化：\(prefixPath)", en: "termenv prefix initialized: \(prefixPath)")
        case "status":
            ensurePrefix()
            return L10n.pick(
                zh: """
                termenv 1.0 (Terminal_Jailed developer)
                TERM_ROOT=\(prefixPath)
                PREFIX=\(prefixPath)
                PATH 包含 \(prefixPath)/bin
                a-Shell 运行时：\(AShellBridge.shared.isAvailable ? "已加载" : "未嵌入（仅 Developer 版包含）")
                SSH/SFTP 服务：\(PeakSSHServerIsRunning() ? "运行中 · \(PeakSSHServerURL())" : "未运行（sshd start）")
                dpkg 套件：\(installed.count) 个
                """,
                en: """
                termenv 1.0 (Terminal_Jailed developer)
                TERM_ROOT=\(prefixPath)
                PREFIX=\(prefixPath)
                PATH includes \(prefixPath)/bin
                a-Shell runtime: \(AShellBridge.shared.isAvailable ? "loaded" : "not embedded (Developer edition only)")
                SSH/SFTP service: \(PeakSSHServerIsRunning() ? "running · \(PeakSSHServerURL())" : "stopped (run sshd start)")
                dpkg packages: \(installed.count)
                """)
        case "on":
            return L10n.pick(zh: "激活命令：source ~/Documents/.terminal/etc/profile", en: "Activation command: source ~/Documents/.terminal/etc/profile")
        case "off":
            return L10n.pick(zh: "已移除激活（Terminal_Jailed 终端默认已包含 .terminal/bin）", en: "Activation removed (Terminal_Jailed terminal already includes .terminal/bin by default)")
        case "clean":
            return L10n.pick(zh: "缓存已清理", en: "Cache cleaned")
        case "run":
            let rest = Array(args.dropFirst())
            return rest.isEmpty
                ? L10n.pick(zh: "用法：termenv run <命令>", en: "Usage: termenv run <command>")
                : L10n.pick(zh: "请直接运行：\(rest.joined(separator: " "))", en: "Run the command directly: \(rest.joined(separator: " "))")
        default:
            return L10n.pick(zh: "用法：termenv <init|status|on|off|clean|run>",
                             en: "Usage: termenv <init|status|on|off|clean|run>")
        }
    }

    private static func ashellStatus() -> String {
        if AShellBridge.shared.isAvailable {
            return L10n.pick(
                zh: "a-Shell 2.4.0 运行时已加载（ios_system.framework + 命令框架 + LLVM wasm sysroot + WASM 命令）",
                en: "a-Shell 2.4.0 runtime loaded (ios_system.framework + command framework + LLVM wasm sysroot + WASM commands)")
        }
        return L10n.pick(
            zh: "a-Shell 运行时未嵌入。Developer 版会复制 AShellRuntime 到 App 后启用 python3/perl/vim/clang/ffmpeg/ssh/curl 等完整命令。",
            en: "a-Shell runtime is not embedded. The Developer edition bundles AShellRuntime in the App, enabling full commands such as python3/perl/vim/clang/ffmpeg/ssh/curl.")
    }

    // MARK: - sqlite3

    private static func sqlite3FromRaw(_ raw: String, fallback: [String]) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let commandRange = trimmed.range(of: "sqlite3", options: .caseInsensitive) else {
            return sqlite3(fallback)
        }
        var rest = String(trimmed[commandRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return sqlite3(fallback) }
        var db: String
        if rest.hasPrefix("'") || rest.hasPrefix("\"") {
            let quote = rest.first!
            rest.removeFirst()
            if let end = rest.firstIndex(of: quote) {
                db = String(rest[..<end])
                rest = String(rest[rest.index(after: end)...]).trimmingCharacters(in: .whitespaces)
            } else {
                db = rest
                rest = ""
            }
        } else if let space = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            db = String(rest[..<space])
            rest = String(rest[space...]).trimmingCharacters(in: .whitespaces)
        } else {
            db = rest
            rest = ""
        }
        // 去掉 SQL 外层成对引号（TerminalSession 传入的 rawLine 保留了 shell 引号）。
        if rest.count >= 2, let first = rest.first, let last = rest.last,
           (first == "'" || first == "\""), first == last {
            rest = String(rest.dropFirst().dropLast())
        }
        return sqlite3([db, rest])
    }

    private static func sqlite3(_ args: [String]) -> String {
        guard let dbPath = args.first else {
            return L10n.pick(
                zh: "用法：sqlite3 <数据库文件> <SQL>  （支持 .tables / .schema / SELECT / INSERT / UPDATE / DELETE）",
                en: "Usage: sqlite3 <database-file> <SQL>  (supports .tables / .schema / SELECT / INSERT / UPDATE / DELETE)")
        }
        var sqlArgs = Array(args.dropFirst())
        if sqlArgs.first == "-cmd", sqlArgs.count >= 2 { sqlArgs.removeFirst() }
        let sql = sqlArgs.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else {
            return L10n.pick(zh: "用法：sqlite3 <数据库文件> <SQL>", en: "Usage: sqlite3 <database-file> <SQL>")
        }

        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? L10n.pick(zh: "无法打开数据库", en: "Unable to open database")
            if let db { sqlite3_close(db) }
            return "sqlite3: \(message)"
        }
        defer { sqlite3_close(db) }

        if sql.hasPrefix(".") {
            let parts = sql.split(separator: " ", maxSplits: 1).map(String.init)
            let dot = parts[0].lowercased()
            let query: String
            switch dot {
            case ".tables": query = "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"
            case ".schema": query = "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name"
            case ".databases": return "main: \(dbPath)"
            case ".quit", ".exit": return ""
            default:
                return L10n.pick(zh: "sqlite3: 不支持的点命令 \(dot)", en: "sqlite3: unsupported dot command \(dot)")
            }
            return runSQLiteQuery(db, query)
        }
        return runSQLiteQuery(db, sql)
    }

    private static func runSQLiteQuery(_ db: OpaquePointer, _ sql: String) -> String {
        var output: [String] = []
        var remaining = sql
        var guardCount = 0
        while guardCount < 256 {
            guardCount += 1
            let trimmed = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { break }
            var stmt: OpaquePointer?
            var nextSQL = ""
            let rc: Int32 = trimmed.withCString { cstr in
                var tail: UnsafePointer<CChar>?
                let code = sqlite3_prepare_v2(db, cstr, -1, &stmt, &tail)
                if let tail { nextSQL = String(cString: tail) }
                return code
            }
            guard rc == SQLITE_OK, let stmt else {
                output.append("Error: \(String(cString: sqlite3_errmsg(db)))")
                break
            }
            let columns = Int(sqlite3_column_count(stmt))
            if columns > 0 {
                let header = (0..<columns).map { String(cString: sqlite3_column_name(stmt, Int32($0))) }
                output.append(header.joined(separator: "|"))
                while true {
                    let step = sqlite3_step(stmt)
                    if step == SQLITE_ROW {
                        var row: [String] = []
                        for index in 0..<columns {
                            if let text = sqlite3_column_text(stmt, Int32(index)) {
                                row.append(String(cString: text))
                            } else {
                                row.append("NULL")
                            }
                        }
                        output.append(row.joined(separator: "|"))
                    } else if step == SQLITE_DONE {
                        break
                    } else {
                        output.append("Error: \(String(cString: sqlite3_errmsg(db)))")
                        break
                    }
                }
            } else {
                let step = sqlite3_step(stmt)
                if step != SQLITE_DONE && step != SQLITE_ROW {
                    output.append("Error: \(String(cString: sqlite3_errmsg(db)))")
                }
            }
            sqlite3_finalize(stmt)
            if nextSQL.isEmpty || nextSQL == remaining { break }
            remaining = nextSQL
        }
        return output.joined(separator: "\n")
    }

    // MARK: - mount

    private static func mount(_ args: [String]) -> String {
        var pointer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&pointer, MNT_NOWAIT)
        guard let pointer, count > 0 else {
            return L10n.pick(zh: "mount: 无法读取挂载点", en: "mount: unable to read mount points")
        }
        var lines: [String] = []
        for index in 0..<Int(count) {
            let fs = pointer[index]
            let from = cString(fs.f_mntfromname)
            let on = cString(fs.f_mntonname)
            let type = cString(fs.f_fstypename)
            lines.append("\(from) on \(on) (\(type))")
        }
        return lines.sorted().joined(separator: "\n")
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
    }

    // MARK: - neofetch

    private static func neofetch() -> String {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let battery = device.batteryLevel >= 0 ? String(format: "%.0f%%", device.batteryLevel * 100) : L10n.pick(zh: "未知", en: "unknown")
        let uptime = Int(ProcessInfo.processInfo.systemUptime)
        let days = uptime / 86400
        let hours = (uptime % 86400) / 3600
        let minutes = (uptime % 3600) / 60
        let free = ByteCountFormatter.string(fromByteCount: ModelStore.freeDiskBytes(), countStyle: .file)
        let art = [
            "        .:'          ",
            "    __ :'__          ",
            " .'`  `-'  ``.       ",
            ":          .-'       ",
            "`.__.-.__.'         "
        ]
        let info = [
            "\(NSFullUserName())@\(device.name)",
            "-----------------",
            "OS: iOS \(Hardware.osVersion) \(Hardware.deviceIdentifier)",
            "Host: \(Hardware.marketingName)",
            "Kernel: Darwin \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Uptime: \(days)d \(hours)h \(minutes)m",
            "Shell: Terminal_Jailed Terminal (developer)",
            "Resolution: \(Int(UIScreen.main.bounds.width * UIScreen.main.scale))x\(Int(UIScreen.main.bounds.height * UIScreen.main.scale))",
            "CPU: \(Hardware.metalName)",
            "Memory: \(Hardware.formatGB(Hardware.physicalGB)) (available \(Hardware.formatGB(Hardware.availableGB())))",
            "Disk: \(free) free",
            "Battery: \(battery)",
            "Locale: \(Locale.preferredLanguages.first ?? "en")"
        ]
        let count = max(art.count, info.count)
        var lines: [String] = []
        for index in 0..<count {
            let left = index < art.count ? art[index] : String(repeating: " ", count: 21)
            let right = index < info.count ? info[index] : ""
            lines.append(left.leftPadded(to: 22) + right)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - nmap / nc

    private static func nmap(_ args: [String]) async -> String {
        var target: String?
        var portSpec = "21,22,23,25,53,80,110,143,443,445,3306,3389,5432,6379,8080,8443"
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "-p", index + 1 < args.count {
                portSpec = args[index + 1]
                index += 2
                continue
            }
            if arg.hasPrefix("-p") {
                portSpec = String(arg.dropFirst(2))
                index += 1
                continue
            }
            if arg.hasPrefix("-") { index += 1; continue }
            if target == nil { target = arg }
            index += 1
        }
        guard let target, !target.isEmpty else {
            return L10n.pick(zh: "用法：nmap [-p 22,80,1-1024] <host>",
                             en: "Usage: nmap [-p 22,80,1-1024] <host>")
        }
        let ports = parsePorts(portSpec)
        let host = target.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var openPorts: [Int] = []
        let lock = NSLock()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let group = DispatchGroup()
                let semaphore = DispatchSemaphore(value: 32)
                for port in ports {
                    semaphore.wait()
                    group.enter()
                    DispatchQueue.global().async {
                        if PortProbe.check(host: host, port: UInt16(port), timeout: 0.6) {
                            lock.lock(); openPorts.append(port); lock.unlock()
                        }
                        semaphore.signal()
                        group.leave()
                    }
                }
                group.wait()
                continuation.resume()
            }
        }
        let sorted = openPorts.sorted()
        var lines = ["Starting Nmap 7.94 (Terminal_Jailed native TCP connect scan)", "Nmap scan report for \(target)"]
        if sorted.isEmpty {
            lines.append("All \(ports.count) scanned ports are closed or filtered")
        } else {
            lines.append("PORT     STATE")
            for port in sorted {
                lines.append("\(String(port).leftPadded(to: 5))/tcp open")
            }
        }
        lines.append("Nmap done: 1 host scanned, \(sorted.count) open port(s)")
        return lines.joined(separator: "\n")
    }

    private static func parsePorts(_ spec: String) -> [Int] {
        var result: [Int] = []
        for part in spec.split(separator: ",") {
            let pieces = part.split(separator: "-").compactMap { Int($0) }
            if pieces.count == 2, pieces[0] <= pieces[1] {
                for port in pieces[0]...pieces[1] where port > 0 && port <= 65535 && result.count < 2048 {
                    result.append(port)
                }
            } else if let port = pieces.first, port > 0, port <= 65535 {
                result.append(port)
            }
        }
        return Array(Set(result)).sorted()
    }

    private static func netcat(_ args: [String]) async -> String {
        let positional = args.filter { !$0.hasPrefix("-") }
        guard positional.count >= 2, let port = UInt16(positional[1]) else {
            return L10n.pick(
                zh: "用法：nc [-z] <host> <port>   （当前终端不支持交互式 stdin 转发）",
                en: "Usage: nc [-z] <host> <port>   (interactive stdin forwarding is not supported in this terminal)")
        }
        let host = positional[0]
        let open = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async {
                continuation.resume(returning: PortProbe.check(host: host, port: port, timeout: 1.5))
            }
        }
        return open ? "\(host) \(port) open" : "\(host) \(port) closed or timed out"
    }

    private final class PortProbe {
        static func check(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var info: UnsafeMutablePointer<addrinfo>?
            let service = String(port)
            guard getaddrinfo(host, service, &hints, &info) == 0, let first = info else { return false }
            defer { freeaddrinfo(info) }
            var current: UnsafeMutablePointer<addrinfo>? = first
            while let addr = current {
                let fd = socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
                if fd >= 0 {
                    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    let flags = fcntl(fd, F_GETFL, 0)
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                    let rc = connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
                    var open = false
                    if rc == 0 {
                        open = true
                    } else if errno == EINPROGRESS {
                        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let selected = poll(&descriptor, 1, Int32(timeout * 1000))
                        if selected > 0 {
                            var soError: Int32 = 0
                            var length = socklen_t(MemoryLayout<Int32>.size)
                            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
                            open = soError == 0
                        }
                    }
                    close(fd)
                    if open { return true }
                }
                current = addr.pointee.ai_next
            }
            return false
        }

    }

    // MARK: - speedtest / curl / git

    private static func speedtest() async -> String {
        let candidates = [
            "https://speed.cloudflare.com/__down?bytes=2000000",
            "https://proof.ovh.net/files/1Mb.dat"
        ]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        var lastError = L10n.pick(zh: "网络不可用", en: "Network unavailable")
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            let started = Date()
            do {
                let (data, response) = try await session.data(from: url)
                let elapsed = max(0.001, Date().timeIntervalSince(started))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, !data.isEmpty else {
                    lastError = "HTTP \(status)"
                    continue
                }
                let mbps = Double(data.count) * 8 / elapsed / 1_000_000
                return String(format: "Speedtest: %.2f Mbps  (%.1f MB in %.2f s)", mbps, Double(data.count) / 1_000_000, elapsed)
            } catch {
                lastError = error.localizedDescription
            }
        }
        return "speedtest: \(lastError)"
    }

    private static func curlFallback(_ args: [String], cwd: String) async -> String {
        var urlString: String?
        var output: String?
        var method: String?
        var body: String?
        let headers = NSMutableDictionary()
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-o", "--output":
                if index + 1 < args.count { output = args[index + 1]; index += 2; continue }
            case "-X", "--request":
                if index + 1 < args.count { method = args[index + 1]; index += 2; continue }
            case "-d", "--data", "--data-raw":
                if index + 1 < args.count { body = args[index + 1]; index += 2; continue }
            case "-H", "--header":
                if index + 1 < args.count {
                    let header = args[index + 1]
                    if let colon = header.firstIndex(of: ":") {
                        let key = String(header[..<colon]).trimmingCharacters(in: .whitespaces)
                        let value = String(header[header.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                        headers[key] = value
                    }
                    index += 2; continue
                }
            default:
                if arg.hasPrefix("http://") || arg.hasPrefix("https://") { urlString = arg }
            }
            index += 1
        }
        guard let urlString, let url = URL(string: urlString) else {
            return L10n.pick(zh: "curl: 缺少 URL（无 a-Shell 运行时仅支持简单 GET/POST）", en: "curl: missing URL (without the a-Shell runtime only simple GET/POST is supported)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        if let body { request.httpBody = Data(body.utf8) }
        for (key, value) in headers {
            if let key = key as? String, let value = value as? String {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let target = output.map { ($0 as NSString).isAbsolutePath ? $0 : (cwd as NSString).appendingPathComponent($0) }
            if let target {
                try data.write(to: URL(fileURLWithPath: target))
                return "HTTP \(status) → \(target) (\(data.count) bytes)"
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            return "curl: \(error.localizedDescription)"
        }
    }

    /// 7-Zip 兼容层：.zip 交给 a-Shell wasm unzip/zip，.rar 解压交给 unrar；.7z 编解码未内置。
    private static func sevenZip(args: [String], rawLine: String, cwd: String) async -> String {
        guard !args.isEmpty else {
            return L10n.pick(
                zh: "7z: 兼容入口。a-Shell 2.4.0 未内置 7-Zip（不支持 .7z 编解码）。\n  .zip: 7z a/l/x/t archive.zip ... 会转交 zip/unzip\n  .rar: 7z x archive.rar 会转交 unrar\n  原生命令: zip/unzip/unrar",
                en: "7z: compatibility entry. a-Shell 2.4.0 does not bundle 7-Zip (.7z is not supported).\n  .zip: 7z a/l/x/t archive.zip ... is forwarded to zip/unzip\n  .rar: 7z x archive.rar is forwarded to unrar\n  Native commands: zip/unzip/unrar")
        }
        let sub = args[0].lowercased()
        let rest = Array(args.dropFirst())
        if sub == "-h" || sub == "--help" || sub == "i" || sub == "-version" || sub == "--version" {
            return L10n.pick(
                zh: "7z: 兼容入口（a-Shell 2.4.0 未内置 7-Zip；.zip 转交 zip/unzip，.rar 解压转交 unrar，不支持 .7z 编解码）",
                en: "7z: compatibility entry (a-Shell 2.4.0 does not bundle 7-Zip; .zip is forwarded to zip/unzip, .rar extraction to unrar; .7z is not supported)")
        }
        guard AShellBridge.shared.isAvailable else {
            return L10n.pick(zh: "7z: 需要 a-Shell 运行时（转交 zip/unzip/unrar）",
                             en: "7z: requires the a-Shell runtime (forwards to zip/unzip/unrar)")
        }
        let archive = rest.first?.lowercased() ?? ""
        if archive.hasSuffix(".zip") {
            switch sub {
            case "l", "t":
                return await AShellBridge.shared.run("unzip -\(sub) " + rest.map(shellQuote).joined(separator: " "), cwd: cwd)
            case "x", "e":
                var outDir: String?
                var files: [String] = []
                var skipNext = false
                for arg in rest.dropFirst() {
                    if skipNext { skipNext = false; continue }
                    if arg == "-o" { outDir = nil; continue }
                    if arg == "-y" { continue }
                    if arg.hasPrefix("-o") {
                        outDir = String(arg.dropFirst(2))
                        continue
                    }
                    files.append(arg)
                }
                var cmd = "unzip -o " + shellQuote(rest[0])
                if let outDir, !outDir.isEmpty { cmd += " -d " + shellQuote(outDir) }
                if !files.isEmpty { cmd += " " + files.map(shellQuote).joined(separator: " ") }
                return await AShellBridge.shared.run(cmd, cwd: cwd)
            case "a", "u":
                guard rest.count >= 2 else {
                    return L10n.pick(zh: "7z a: 用法 7z a archive.zip <files...>",
                                     en: "7z a: Usage: 7z a archive.zip <files...>")
                }
                let files = rest.dropFirst().map(shellQuote).joined(separator: " ")
                return await AShellBridge.shared.run("zip -r " + shellQuote(rest[0]) + " " + files, cwd: cwd)
            default:
                return L10n.pick(zh: "7z: 不支持的子命令 \(sub)", en: "7z: unsupported subcommand \(sub)")
            }
        }
        if archive.hasSuffix(".rar") {
            if sub == "l" {
                return await AShellBridge.shared.run("unrar l " + rest.map(shellQuote).joined(separator: " "), cwd: cwd)
            }
            if sub == "x" || sub == "e" || sub == "t" {
                let target = sub == "t" ? "t" : "x"
                return await AShellBridge.shared.run("unrar \(target) -o+ " + rest.map(shellQuote).joined(separator: " "), cwd: cwd)
            }
            return L10n.pick(zh: "7z: .rar 仅支持 l/x/e/t（转交 unrar）",
                             en: "7z: .rar supports only l/x/e/t (forwarded to unrar)")
        }
        if archive.hasSuffix(".7z") {
            return L10n.pick(
                zh: "7z: 不支持 .7z 编解码（a-Shell 2.4.0 未内置 7-Zip 模块）。请使用 .zip 或 .tar.gz。",
                en: "7z: .7z is not supported (a-Shell 2.4.0 does not bundle 7-Zip modules). Use .zip or .tar.gz instead.")
        }
        return L10n.pick(
            zh: "7z: 仅支持 .zip 与 .rar（a-Shell 未内置 7-Zip；不支持 .7z 编解码）",
            en: "7z: only .zip and .rar are supported (a-Shell does not bundle 7-Zip; .7z is not supported)")
    }

    // MARK: - sshd / rar

    private static func sshd(args: [String]) -> String {
        let sub = args.first?.lowercased() ?? "status"
        let rest = Array(args.dropFirst())
        switch sub {
        case "start":
            _ = AShellBridge.shared.isAvailable
            if PeakSSHServerStart() { return PeakSSHServerStatusText() }
            return L10n.pick(zh: "sshd: 启动失败：\(PeakSSHServerLastError() ?? "unknown")",
                             en: "sshd: failed to start: \(PeakSSHServerLastError() ?? "unknown")")
        case "stop":
            PeakSSHServerStop()
            return L10n.pick(zh: "sshd: 已停止", en: "sshd: stopped")
        case "restart":
            PeakSSHServerStop()
            _ = AShellBridge.shared.isAvailable
            if PeakSSHServerStart() { return PeakSSHServerStatusText() }
            return L10n.pick(zh: "sshd: 重启失败：\(PeakSSHServerLastError() ?? "unknown")",
                             en: "sshd: failed to restart: \(PeakSSHServerLastError() ?? "unknown")")
        case "port":
            guard let value = rest.first.flatMap({ Int($0) }), value >= 1024, value <= 65535 else {
                return L10n.pick(
                    zh: "sshd: 用法 sshd port <1024-65535>（当前 \(PeakSSHServerPort())）",
                    en: "sshd: Usage: sshd port <1024-65535> (current: \(PeakSSHServerPort()))")
            }
            let wasRunning = PeakSSHServerIsRunning()
            if wasRunning { PeakSSHServerStop() }
            PeakSSHServerSetPort(value)
            if wasRunning {
                _ = AShellBridge.shared.isAvailable
                let ok = PeakSSHServerStart()
                return ok
                    ? L10n.pick(zh: "sshd: 端口已改为 \(PeakSSHServerPort())\n\(PeakSSHServerStatusText())",
                                en: "sshd: port changed to \(PeakSSHServerPort())\n\(PeakSSHServerStatusText())")
                    : L10n.pick(zh: "sshd: 端口已保存，但重新启动失败：\(PeakSSHServerLastError() ?? "unknown")",
                                en: "sshd: port saved, but restart failed: \(PeakSSHServerLastError() ?? "unknown")")
            }
            return L10n.pick(zh: "sshd: 端口已设为 \(PeakSSHServerPort())（下次启动生效）",
                             en: "sshd: port set to \(PeakSSHServerPort()) (takes effect on next start)")
        case "url":
            return PeakSSHServerURL()
        case "status", "info":
            return PeakSSHServerStatusText()
        case "help", "-h", "--help":
            return L10n.pick(
                zh: "用法：sshd [status|start|stop|restart|port <n>|url]\n  默认端口 2222；用户 mobile/root/terminal_jailed，默认密码 alpine；同时支持 SFTP（根目录为 App Documents）。",
                en: "Usage: sshd [status|start|stop|restart|port <n>|url]\n  Default port 2222; users mobile/root/terminal_jailed, default password alpine; SFTP is also supported (root is App Documents).")
        case "-v", "-V", "--version":
            return L10n.pick(
                zh: "sshd: Terminal_Jailed 进程内 SSH/SFTP 服务（libssh 4.9.6，OpenSSL 1.1.1w，端口 \(PeakSSHServerPort())）",
                en: "sshd: Terminal_Jailed in-process SSH/SFTP server (libssh 4.9.6, OpenSSL 1.1.1w, port \(PeakSSHServerPort()))")
        default:
            return L10n.pick(
                zh: "sshd: 未知子命令 \(sub)（用法 sshd status|start|stop|restart|port <n>|url）",
                en: "sshd: unknown subcommand \(sub) (usage: sshd status|start|stop|restart|port <n>|url)")
        }
    }

    private static func resolveToolPath(_ path: String, cwd: String, workspace: WorkspaceManager) throws -> String {
        var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "." }
        let home = workspace.selectedRoot?.path ?? workspace.appWorkspacePath
        if value == "~" { value = home }
        else if value.hasPrefix("~/") { value = home + String(value.dropFirst(1)) }
        if !value.hasPrefix("/") { value = (cwd as NSString).appendingPathComponent(value) }
        value = workspace.normalizeAppPath(value)
        let standardized = URL(fileURLWithPath: value).standardizedFileURL.path
        guard workspace.isAllowed(standardized) else { throw WorkspaceError.outsideRoots }
        return standardized
    }

    private static func rar(args: [String], rawLine: String, cwd: String, workspace: WorkspaceManager) async -> String {
        let usage = L10n.pick(
            zh: """
            rar 7.0 (Terminal_Jailed developer)
            用法：
              rar a <archive.rar> <file|dir...>   创建 RAR4 归档（标准存储模式/未压缩，可由 unrar/WinRAR/7-Zip 解压）
              rar l <archive.rar>                 列出内容（转交 unrar l）
              rar t <archive.rar>                 校验归档（转交 unrar t）
              rar x <archive.rar> [files...]      解压（转交 unrar x）
              rar e <archive.rar> [files...]      解压到当前目录（转交 unrar x）
            说明：a-Shell 2.4.0 未内置专有 RAR 压缩算法，rar a 只做无压缩打包；其余子命令由内置 unrar 完成。
            """,
            en: """
            rar 7.0 (Terminal_Jailed developer)
            Usage:
              rar a <archive.rar> <file|dir...>   create a RAR4 archive (standard store mode/uncompressed; extractable by unrar/WinRAR/7-Zip)
              rar l <archive.rar>                 list contents (forwarded to unrar l)
              rar t <archive.rar>                 test archive (forwarded to unrar t)
              rar x <archive.rar> [files...]      extract (forwarded to unrar x)
              rar e <archive.rar> [files...]      extract to current directory (forwarded to unrar x)
            Note: a-Shell 2.4.0 does not include proprietary RAR compression; rar a only stores files uncompressed, and the other subcommands are handled by the built-in unrar.
            """)
        guard let sub = args.first?.lowercased() else { return usage }
        if sub == "-?" || sub == "--help" || sub == "-h" || sub == "help" { return usage }
        if sub == "--version" || sub == "-version" || sub == "-v" {
            return "rar 7.0 (Terminal_Jailed developer) · RAR4 store-mode writer + a-Shell unrar 6.02"
        }
        let rest = Array(args.dropFirst())

        if sub == "a" || sub == "u" || sub == "m" {
            var operands: [String] = []
            var switches: [String] = []
            for arg in rest {
                if operands.isEmpty && arg.hasPrefix("-") { switches.append(arg) } else { operands.append(arg) }
            }
            guard let archive = operands.first else {
                return L10n.pick(zh: "rar a: 缺少归档文件名\n\(usage)", en: "rar a: missing archive name\n\(usage)")
            }
            let files = Array(operands.dropFirst())
            guard !files.isEmpty else {
                return L10n.pick(zh: "rar a: 缺少要添加的文件或目录", en: "rar a: no files or directories specified to add")
            }
            if switches.contains(where: { $0.hasPrefix("-p") }) {
                return L10n.pick(zh: "rar: 暂不支持 -p 加密选项（仅支持存储模式归档）",
                                 en: "rar: -p encryption is not supported (store-mode archives only)")
            }
            do {
                let archivePath = try resolveToolPath(archive, cwd: cwd, workspace: workspace)
                var inputs: [(path: String, name: String)] = []
                for file in files {
                    let resolved = try resolveToolPath(file, cwd: cwd, workspace: workspace)
                    let name: String
                    if resolved == cwd || file == "." || file.hasSuffix("/.") || file == "./" {
                        name = ""
                    } else if resolved.hasPrefix(cwd + "/") {
                        name = String(resolved.dropFirst(cwd.count + 1))
                    } else {
                        name = URL(fileURLWithPath: resolved).lastPathComponent
                    }
                    inputs.append((resolved, name))
                }
                var lines: [String] = []
                try RarStoreWriter.createArchive(at: archivePath, inputs: inputs) { lines.append($0) }
                let display = archivePath.hasPrefix(cwd + "/")
                    ? String(archivePath.dropFirst(cwd.count + 1)) : archive
                lines.append(L10n.pick(
                    zh: "完成：\(display)（RAR4 存储模式 method 0x30，未压缩；可用 unrar x / WinRAR / 7-Zip 解压）",
                    en: "Done: \(display) (RAR4 store mode method 0x30, uncompressed; extract with unrar x / WinRAR / 7-Zip)"))
                return lines.joined(separator: "\n")
            } catch {
                return "rar: \(error.localizedDescription)"
            }
        }

        if sub == "l" || sub == "t" || sub == "x" || sub == "e" {
            guard AShellBridge.shared.isAvailable else {
                return L10n.pick(zh: "rar: 需要 a-Shell 运行时（unrar）",
                                 en: "rar: requires the a-Shell runtime (unrar)")
            }
            var operands: [String] = []
            var switches: [String] = []
            for arg in rest {
                if arg.hasPrefix("-") { switches.append(arg) } else { operands.append(arg) }
            }
            guard let archive = operands.first else {
                return L10n.pick(zh: "rar \(sub): 缺少压缩包", en: "rar \(sub): missing archive")
            }
            let filesArgs = operands.dropFirst().map(shellQuote).joined(separator: " ")
            let archiveArg = shellQuote(archive)
            let keep = switches.filter { $0.hasPrefix("-o") || $0 == "-y" || $0 == "-inul" }.joined(separator: " ")
            let command: String
            switch sub {
            case "l":
                command = ["unrar l", keep, archiveArg, filesArgs].filter { !$0.isEmpty }.joined(separator: " ")
            case "t":
                command = ["unrar t", keep, archiveArg, filesArgs].filter { !$0.isEmpty }.joined(separator: " ")
            default:
                command = ["unrar x -o+", archiveArg, filesArgs].filter { !$0.isEmpty }.joined(separator: " ")
            }
            return await AShellBridge.shared.run(command, cwd: cwd)
        }
        return L10n.pick(zh: "rar: 不支持的子命令 \(sub)\n\(usage)",
                         en: "rar: unsupported subcommand \(sub)\n\(usage)")
    }

    private static func git(_ args: [String], cwd: String) async -> String {
        guard let sub = args.first else {
            return L10n.pick(
                zh: "用法：git <init|status|log|clone|fetch|config|--version> … (Terminal_Jailed developer)",
                en: "Usage: git <init|status|log|clone|fetch|config|--version> ... (Terminal_Jailed developer)")
        }
        if sub == "--version" { return "git version 2.x (Terminal_Jailed developer / gix)" }
        if sub == "--help" || sub == "-h" || sub == "help" {
            return L10n.pick(zh: "用法：git <init|status|log|clone|fetch|config|--version> … (Terminal_Jailed developer)", en: "Usage: git <init|status|log|clone|fetch|config|--version> ... (Terminal_Jailed developer)")
        }
        if AShellBridge.shared.isAvailable {
            let mapped: String
            switch sub {
            case "init": mapped = "init"
            case "status": mapped = "status"
            case "log": mapped = "log"
            case "clone": mapped = "clone"
            case "fetch": mapped = "fetch"
            case "config": mapped = "config"
            default: mapped = sub
            }
            let command = "gix \(mapped) " + args.dropFirst().map(shellQuote).joined(separator: " ")
            let output = await AShellBridge.shared.run(command, cwd: cwd)
            if !output.isEmpty && !output.hasPrefix("无法启动命令") { return output }
        }
        // 无 a-Shell 运行时的最小本地实现。
        let cwdURL = URL(fileURLWithPath: cwd)
        switch sub {
        case "init":
            let gitDir = cwdURL.appendingPathComponent(".git")
            let fm = FileManager.default
            for sub in ["objects", "refs/heads", "refs/tags"] {
                try? fm.createDirectory(at: gitDir.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
            let head = gitDir.appendingPathComponent("HEAD")
            if !fm.fileExists(atPath: head.path) { try? "ref: refs/heads/main\n".write(to: head, atomically: true, encoding: .utf8) }
            return "Initialized empty Git repository in \(gitDir.path)/"
        case "status":
            let gitDir = cwdURL.appendingPathComponent(".git")
            guard FileManager.default.fileExists(atPath: gitDir.path) else { return "fatal: not a git repository" }
            return "On branch main\n\nNo commits yet\n\nnothing to commit (create/copy files and use \"git add\" when ready)"
        default:
            return L10n.pick(
                zh: "git \(sub): 该子命令需要 a-Shell/gitoxide 运行时（Developer 版嵌入 AShellRuntime 后可用 init/status/log/clone/fetch/config 等）。",
                en: "git \(sub): this subcommand requires the a-Shell/gitoxide runtime (init/status/log/clone/fetch/config are available when the Developer edition embeds AShellRuntime).")
        }
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}
