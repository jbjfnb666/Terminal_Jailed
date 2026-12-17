import Foundation
import Darwin
import MachO

/// 端侧完整 Swift 6.4.2 编译器桥：
/// - PeakSwiftToolchain.dylib 内嵌 Appwright（AGPL-3.0）的 in-process swift-frontend + ld64.lld
///   （由 Appwright.app 的 ToolchainKit 静态链接产物转换而来，Swift 6.4.2 / swiftlang-6.4.2.1.9）
/// - 通过 dlopen + 镜像基址偏移调用 otc_frontend / otc_link / otc_link_can_run_again，
///   不需要 fork/exec 子进程，符合非越狱 iOS 沙盒限制。
/// - 编译资源：内嵌 ResourceDir（clang 内置头 + libclang_rt.ios.a）、Apple 宏插件与
///   in-process plugin server、iPhoneOS 27.0 SDK（含完整 Swift .swiftinterface/.swiftdoc 与 .tbd）。
enum OnDeviceSwift {
    static let versionString = "Swift version 6.4.2 (swift-6.4.2-RELEASE)"
    static let compilerID = "swiftlang-6.4.2.1.9"

    // 相对 PeakSwiftToolchain.dylib Mach-O 镜像基址（__TEXT vmaddr 0x100000000）的固定偏移。
    private static let frontendOffset: UInt = 0x0A30BC4
    private static let linkOffset: UInt = 0x0A30F18
    private static let canRunAgainOffset: UInt = 0x0A31050

    private typealias ToolFn = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<CChar>?) -> Int32
    private typealias CanRunFn = @convention(c) () -> Int32

    private static let loadLock = NSLock()
    // swift-frontend 与 lld 均为进程级单例，不能并发重入：所有编译/链接调用串行执行。
    private static let toolQueue = DispatchQueue(label: "com.terminal_jailed.swift.toolchain")
    private static var loaded = false
    private static var frontendFn: ToolFn?
    private static var linkFn: ToolFn?
    private static var canRunFn: CanRunFn?
    private static var loadErrorText: String?

    static var resourceDir: String { Bundle.main.bundlePath + "/ResourceDir" }
    static var frameworksDir: String { Bundle.main.bundlePath + "/Frameworks" }
    static var pluginServerPath: String { frameworksDir + "/libSwiftInProcPluginServer.dylib" }
    static let sdkVersion = "27.0"

    static var isAvailable: Bool { ensureLoaded() }

    static var lastLoadError: String? {
        _ = ensureLoaded()
        return loadErrorText
    }

    @discardableResult
    private static func ensureLoaded() -> Bool {
        loadLock.lock()
        defer { loadLock.unlock() }
        if loaded { return frontendFn != nil && linkFn != nil }
        loaded = true
        let path = frameworksDir + "/PeakSwiftToolchain.dylib"
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            loadErrorText = "缺少 \(path)"
            return false
        }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "dlopen 失败"
            loadErrorText = "无法加载 Swift 编译器库：\(err)"
            return false
        }
        _ = handle
        var base: UnsafeMutableRawPointer?
        let count = _dyld_image_count()
        for i in 0..<count {
            guard let namePtr = _dyld_get_image_name(i) else { continue }
            let name = String(cString: namePtr)
            if name.hasSuffix("/PeakSwiftToolchain.dylib") || name == "PeakSwiftToolchain.dylib" {
                if let header = _dyld_get_image_header(i) {
                    base = UnsafeMutableRawPointer(mutating: UnsafeRawPointer(header))
                }
                break
            }
        }
        guard let base else {
            loadErrorText = "已加载 Swift 编译器库，但无法定位 Mach-O 镜像基址"
            return false
        }
        // 简单校验 Mach-O magic（0xfeedfacf）避免误指向其它镜像。
        let magic = base.load(as: UInt32.self)
        guard magic == 0xfeedfacf else {
            loadErrorText = "Swift 编译器库镜像头无效"
            return false
        }
        frontendFn = unsafeBitCast(base.advanced(by: Int(frontendOffset)), to: ToolFn.self)
        linkFn = unsafeBitCast(base.advanced(by: Int(linkOffset)), to: ToolFn.self)
        canRunFn = unsafeBitCast(base.advanced(by: Int(canRunAgainOffset)), to: CanRunFn.self)
        loadErrorText = nil
        return true
    }

    private static func invoke(_ fn: ToolFn, args: [String], logPath: String) -> Int32 {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        fm.createFile(atPath: logPath, contents: nil)
        let cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        defer { for p in cStrings { if let p { free(p) } } }
        let pointers: [UnsafePointer<CChar>?] = cStrings.map { p in p.map { UnsafePointer($0) } }
        let rc: Int32 = logPath.withCString { logPtr in
            pointers.withUnsafeBufferPointer { buf in
                fn(Int32(args.count), buf.baseAddress, logPtr)
            }
        }
        return rc
    }

    private static func readLog(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    static func newLogPath(_ tag: String) -> String {
        let caches = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first
            ?? (NSHomeDirectory() + "/Library/Caches")
        let dir = caches + "/Terminal_Jailed/SwiftBuild"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/\(tag)-\(UUID().uuidString.prefix(8)).log"
    }

    static func cleanLog(_ text: String) -> String {
        var result = text
        // 去掉 Appwright/ToolchainKit 内部日志前缀噪声
        result = result.replacingOccurrences(of: "\n[otc] process exiting during a toolchain call\n", with: "\n")
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// 运行 swift-frontend（-frontend 之后的参数；不包含 "swift-frontend -frontend"）。
    static func runFrontend(args: [String], tag: String = "frontend") async -> (Int32, String) {
        guard ensureLoaded(), let fn = frontendFn else {
            return (127, "swiftc: \(loadErrorText ?? "Swift 编译器库未加载")")
        }
        let logPath = newLogPath(tag)
        let rc: Int32 = await withCheckedContinuation { continuation in
            toolQueue.async {
                continuation.resume(returning: invoke(fn, args: args, logPath: logPath))
            }
        }
        return (rc, cleanLog(readLog(logPath)))
    }

    /// 运行内嵌 lld Mach-O 链接器（ld64 风格参数，不含 argv[0]）。
    static func runLink(args: [String], tag: String = "link") async -> (Int32, String) {
        guard ensureLoaded(), let fn = linkFn else {
            return (127, "ld64.lld: \(loadErrorText ?? "Swift 链接器库未加载")")
        }
        let logPath = newLogPath(tag)
        let rc: Int32 = await withCheckedContinuation { continuation in
            toolQueue.async {
                continuation.resume(returning: invoke(fn, args: args, logPath: logPath))
            }
        }
        if rc == 126 {
            return (rc, "ld64.lld: 链接器状态异常，需要重新启动 App 后再试\n" + cleanLog(readLog(logPath)))
        }
        return (rc, cleanLog(readLog(logPath)))
    }

    static func linkCanRunAgain() -> Bool {
        guard ensureLoaded(), let fn = canRunFn else { return false }
        return fn() != 0
    }

    // MARK: - CLI（swift / swiftc）

    private static let valueFlags: Set<String> = [
        "-target", "-sdk", "-resource-dir", "-module-name", "-module-cache-path", "-swift-version",
        "-I", "-F", "-L", "-l", "-framework", "-Xlinker", "-Xcc", "-Xfrontend", "-Xllvm",
        "-D", "-emit-module-path", "-import-objc-header", "-o", "-plugin-path",
        "-in-process-plugin-server-path", "-external-plugin-path", "-load-plugin-library",
        "-enable-upcoming-feature", "-enable-experimental-feature", "-strict-concurrency",
        "-package-name", "-working-directory", "-emit-objc-header-path", "-emit-dependencies-path",
        "-module-alias", "-sanitize", "-debug-prefix-map", "-file-compilation-dir"
    ]

    static func helpText(name: String) -> String {
        L10n.pick(
            zh: """
            \(name) · Terminal_Jailed 端侧 Swift 6.4.2 编译器（真实 swift-frontend + ld64.lld，进程内运行）
            用法：\(name) [选项] <源文件.swift...>
              -o <路径>                 输出可执行文件 / 目标文件
              -c / -emit-object         只编译为目标文件（.o）
              -emit-library             生成动态库（.dylib）
              -emit-module-path <路径>  同时输出 .swiftmodule
              -parse-as-library         顶层无代码（@main / SwiftUI App 需要）
              -target <triple>          默认 arm64-apple-ios27.0
              -sdk <路径>               默认使用内嵌 iPhoneOS 27.0 SDK
              -swift-version <5|6>      默认 5
              -Onone / -O / -Osize / -g 优化与调试选项
              -module-name <名称>       模块名
              -I <目录> / -F <目录> / -L <目录>
              -l<库> / -framework <框架> / -Xlinker <参数>
              -Xcc <参数> / -Xfrontend <参数> / -D <宏>
              -typecheck                只做类型检查
              --version / --help
            说明：编译器与链接器均在 App 进程内运行（不 fork/exec 子进程），可离线编译
            SwiftUI / Foundation / UIKit 等依赖 iPhoneOS 27.0 SDK Swift 接口的 Swift 源码并生成
            arm64 iOS Mach-O 可执行文件或 dylib。`swift` 与 `swiftc` 使用相同编译接口；交互式 REPL
            与直接运行 App 沙盒内的可执行文件不在终端支持范围内。
            """,
            en: """
            \(name) · Terminal_Jailed on-device Swift 6.4.2 compiler (real swift-frontend + ld64.lld, runs in-process)
            Usage: \(name) [options] <source.swift...>
              -o <path>                 output executable / object file
              -c / -emit-object         compile to an object file only (.o)
              -emit-library             emit a dynamic library (.dylib)
              -emit-module-path <path>  also emit a .swiftmodule
              -parse-as-library         no top-level code (@main / SwiftUI App requires this)
              -target <triple>          default arm64-apple-ios27.0
              -sdk <path>               defaults to the embedded iPhoneOS 27.0 SDK
              -swift-version <5|6>      default 5
              -Onone / -O / -Osize / -g optimization and debug options
              -module-name <name>       module name
              -I <dir> / -F <dir> / -L <dir>
              -l<lib> / -framework <framework> / -Xlinker <arg>
              -Xcc <arg> / -Xfrontend <arg> / -D <macro>
              -typecheck                type-check only
              --version / --help
            Note: the compiler and linker both run inside the App process (no fork/exec), and can compile
            SwiftUI / Foundation / UIKit Swift sources against the iPhoneOS 27.0 SDK Swift interfaces offline,
            producing arm64 iOS Mach-O executables or dylibs. `swift` and `swiftc` share the same compiler interface;
            an interactive REPL and directly executing binaries from the App sandbox are not supported in the terminal.
            """)
    }

    static func command(name: String, args: [String], cwd: String) async -> (String, Int32) {
        if args.contains("--version") || args.contains("-version") {
            let sdkNote = (await IOSBuildChain.ensureSDK()).isEmpty ? L10n.pick(zh: "SDK 未就绪", en: "SDK not ready") : "iPhoneOS 27.0 SDK"
            return ("\(versionString)\nTarget: arm64-apple-ios27.0\nToolchain: Terminal_Jailed on-device swift-frontend + ld64.lld (\(compilerID))\nSDK: \(sdkNote)", 0)
        }
        if args.isEmpty || args.contains("--help") || args.contains("-h") {
            return (helpText(name: name), 0)
        }
        if !isAvailable {
            return (L10n.pick(zh: "swiftc: 无法初始化端侧 Swift 编译器：\(lastLoadError ?? "未知错误")", en: "swiftc: unable to initialize the on-device Swift compiler: \(lastLoadError ?? "unknown error")"), 1)
        }
        if let first = args.first, ["build", "run", "test", "package", "repl"].contains(first) {
            return (L10n.pick(zh: "swift \(first): 当前端侧提供 swiftc 编译器与 xcodebuild Swift 构建链；`swift \(first)` 依赖 SwiftPM/子进程执行，不可用。", en: "swift \(first): the on-device toolchain provides the swiftc compiler and the xcodebuild Swift build chain; `swift \(first)` depends on SwiftPM/subprocess execution and is unavailable."), 1)
        }

        let sdkDefault = await IOSBuildChain.ensureSDK()
        guard !sdkDefault.isEmpty else {
            return (L10n.pick(zh: "swiftc: 无法准备内嵌 iPhoneOS 27.0 SDK（缺少 ios27-sdk.zip 或解压失败）", en: "swiftc: unable to prepare the embedded iPhoneOS 27.0 SDK (missing ios27-sdk.zip or extraction failed)"), 1)
        }

        var sources: [String] = []
        var inputObjects: [String] = []
        var output: String?
        var targetTriple = "arm64-apple-ios\(OnDeviceSwift.sdkVersion)"
        var deploymentTarget = OnDeviceSwift.sdkVersion
        var sdk = sdkDefault
        var resourceDir = OnDeviceSwift.resourceDir
        var moduleName: String?
        var swiftVersionMode = "5"
        var optFlags: [String] = []
        var frontendFlags: [String] = []
        var linkFlags: [String] = []
        var moduleCache: String?
        var parseAsLibrary = false
        var emitObjectOnly = false
        var emitLibrary = false
        var emitModuleOnly = false
        var emitModulePath: String?
        var typecheck = false
        var verbose = false
        var importPaths: [String] = []
        var frameworkDirs: [String] = []
        var libraryDirs: [String] = []
        var libraries: [String] = []
        var frameworks: [String] = []
        var bridgeHeader: String?
        var noStdlib = false
        var parseOptions = true

        func resolvePath(_ raw: String) -> String {
            IOSSigner.resolve(raw, cwd: cwd)
        }

        var index = 0
        while index < args.count {
            let arg = args[index]
            if parseOptions, arg == "--" {
                parseOptions = false
                index += 1
                continue
            }
            if parseOptions, arg.hasPrefix("-") && arg != "-" {
                // 带值选项分离参数
                if valueFlags.contains(arg), index + 1 < args.count {
                    let value = args[index + 1]
                    switch arg {
                    case "-o": output = resolvePath(value)
                    case "-target":
                        targetTriple = value
                        if value.contains("simulator") {
                            return (L10n.pick(zh: "swiftc: 端侧 Swift 编译器目标为 arm64-apple-ios（物理设备），不支持模拟器目标 \(value)", en: "swiftc: the on-device Swift compiler targets arm64-apple-ios (physical devices) and does not support simulator target \(value)"), 1)
                        }
                        if let range = value.range(of: "ios", options: .backwards) {
                            let suffix = String(value[range.upperBound...])
                            let version = suffix.split(separator: "-").first.map(String.init) ?? suffix
                            if !version.isEmpty { deploymentTarget = version }
                        }
                    case "-sdk": sdk = resolvePath(value)
                    case "-resource-dir": resourceDir = resolvePath(value)
                    case "-module-name": moduleName = value
                    case "-module-cache-path": moduleCache = resolvePath(value)
                    case "-swift-version": swiftVersionMode = value
                    case "-I": importPaths.append(resolvePath(value))
                    case "-F": frameworkDirs.append(resolvePath(value))
                    case "-L": libraryDirs.append(resolvePath(value))
                    case "-l": libraries.append(value)
                    case "-framework": frameworks.append(value)
                    case "-Xlinker": linkFlags.append(resolveLinkerArg(value, cwd: cwd))
                    case "-Xcc": frontendFlags.append(contentsOf: ["-Xcc", value])
                    case "-Xfrontend": frontendFlags.append(value)
                    case "-Xllvm": frontendFlags.append(contentsOf: ["-Xllvm", value])
                    case "-D":
                        if value.contains("=") { frontendFlags.append(contentsOf: ["-D", value]) }
                        else { frontendFlags.append(contentsOf: ["-D", value]) }
                    case "-emit-module-path": emitModulePath = resolvePath(value)
                    case "-import-objc-header": bridgeHeader = resolvePath(value)
                    case "-plugin-path", "-in-process-plugin-server-path", "-external-plugin-path", "-load-plugin-library":
                        frontendFlags.append(contentsOf: [arg, value])
                    case "-enable-upcoming-feature", "-enable-experimental-feature", "-strict-concurrency",
                         "-package-name", "-emit-objc-header-path", "-emit-dependencies-path", "-module-alias",
                         "-debug-prefix-map", "-file-compilation-dir":
                        frontendFlags.append(contentsOf: [arg, value])
                    case "-working-directory":
                        frontendFlags.append(contentsOf: [arg, resolvePath(value)])
                    case "-sanitize":
                        frontendFlags.append(contentsOf: [arg, value])
                    default: break
                    }
                    index += 2
                    continue
                }
                // 前缀选项
                if arg.hasPrefix("-I") && arg.count > 2 {
                    importPaths.append(resolvePath(String(arg.dropFirst(2)))); index += 1; continue
                }
                if arg.hasPrefix("-F") && arg.count > 2 && !arg.hasPrefix("-framework") {
                    frameworkDirs.append(resolvePath(String(arg.dropFirst(2)))); index += 1; continue
                }
                if arg.hasPrefix("-L") && arg.count > 2 && !arg.hasPrefix("-l") {
                    libraryDirs.append(resolvePath(String(arg.dropFirst(2)))); index += 1; continue
                }
                if arg.hasPrefix("-l") && arg.count > 2 {
                    libraries.append(String(arg.dropFirst(2))); index += 1; continue
                }
                if arg.hasPrefix("-D") && arg.count > 2 {
                    frontendFlags.append(contentsOf: ["-D", String(arg.dropFirst(2))]); index += 1; continue
                }
                if arg.hasPrefix("-Xlinker=") || arg.hasPrefix("-Xfrontend=") || arg.hasPrefix("-Xcc=") {
                    let eq = arg.firstIndex(of: "=")!
                    let flag = String(arg[..<eq])
                    let value = String(arg[arg.index(after: eq)...])
                    if flag == "-Xlinker" { linkFlags.append(resolveLinkerArg(value, cwd: cwd)) }
                    else if flag == "-Xfrontend" { frontendFlags.append(value) }
                    else { frontendFlags.append(contentsOf: ["-Xcc", value]) }
                    index += 1; continue
                }
                switch arg {
                case "-c", "-emit-object": emitObjectOnly = true
                case "-emit-executable": emitObjectOnly = false; emitLibrary = false; emitModuleOnly = false
                case "-emit-library": emitLibrary = true
                case "-emit-module": emitModuleOnly = true
                case "-parse-as-library": parseAsLibrary = true
                case "-typecheck": typecheck = true
                case "-v", "-verbose": verbose = true
                case "--version", "-version": break
                case "-nostdlib": noStdlib = true
                case "-wmo", "-whole-module-optimization": break
                case "-Onone", "-O", "-Osize", "-Ounchecked", "-g", "-gnone", "-gline-tables-only",
                     "-warnings-as-errors", "-suppress-warnings", "-parse-stdlib", "-nostdimport",
                     "-enable-bare-slash-regex", "-disable-availability-checking", "-unchecked",
                     "-application-extension", "-static-executable", "-static-stdlib":
                    if arg == "-nostdimport" { frontendFlags.append(arg) }
                    else if arg == "-parse-stdlib" { frontendFlags.append(arg) }
                    else if arg == "-warnings-as-errors" || arg == "-suppress-warnings" { frontendFlags.append(arg) }
                    else { optFlags.append(arg) }
                default:
                    // 其余未知选项透传给前端，便于使用更细粒度的 Swift 编译参数。
                    frontendFlags.append(arg)
                }
                index += 1
                continue
            }
            // 输入文件
            let path = resolvePath(arg)
            if arg.hasSuffix(".swift") || (FileManager.default.fileExists(atPath: path) && (try? String(contentsOfFile: path, encoding: .utf8)) != nil && arg.hasSuffix(".swift")) {
                sources.append(path)
            } else if arg.hasSuffix(".swift") {
                sources.append(path)
            } else {
                inputObjects.append(path)
            }
            index += 1
        }

        guard !sources.isEmpty else {
            return (L10n.pick(zh: "swiftc: 没有输入 Swift 源文件\n", en: "swiftc: no Swift source files specified\n") + helpText(name: name), 1)
        }
        for source in sources where !FileManager.default.fileExists(atPath: source) {
            return ("swiftc: 找不到源文件 \(source)", 1)
        }
        if !FileManager.default.fileExists(atPath: sdk) {
            return ("swiftc: SDK 路径不存在：\(sdk)", 1)
        }
        if !FileManager.default.fileExists(atPath: resourceDir) {
            return ("swiftc: ResourceDir 不存在：\(resourceDir)", 1)
        }
        if moduleCache == nil {
            let base = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first
                ?? (NSHomeDirectory() + "/Library/Caches")
            moduleCache = base + "/Terminal_Jailed/SwiftModuleCache"
        }
        if let cache = moduleCache {
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
        }

        let sourceBasenames = sources.map { ($0 as NSString).lastPathComponent }
        let hasMainSwift = sourceBasenames.contains("main.swift")
        // 用户显式 -parse-as-library 时始终保留；否则检测 @main/@UIApplicationMain/@NSApplicationMain 自动启用。
        var autoParseAsLibrary = parseAsLibrary
        if !parseAsLibrary {
            for source in sources {
                if let text = try? String(contentsOfFile: source, encoding: .utf8),
                   text.contains("@main") || text.contains("@UIApplicationMain") || text.contains("@NSApplicationMain") {
                    autoParseAsLibrary = true
                    break
                }
            }
        }

        let derivedModule: String = {
            if let moduleName { return sanitizeModuleName(moduleName) }
            if hasMainSwift { return "main" }
            if let output {
                let base = ((output as NSString).lastPathComponent as NSString).deletingPathExtension
                if !base.isEmpty { return sanitizeModuleName(base) }
            }
            let base = ((sources[0] as NSString).lastPathComponent as NSString).deletingPathExtension
            return sanitizeModuleName(base.isEmpty ? "main" : base)
        }()

        let singlePrimaryFile = sources.count == 1 && !hasMainSwift && !autoParseAsLibrary && !emitModuleOnly
        let frontendAction: String = {
            if typecheck { return "-typecheck" }
            if emitModuleOnly { return "-emit-module" }
            return "-c"
        }()

        // 输出路径推导
        let baseDir = cwd
        let firstBase = ((sources[0] as NSString).lastPathComponent as NSString).deletingPathExtension
        let defaultObjectName = (hasMainSwift ? "main" : (firstBase.isEmpty ? "main" : firstBase)) + ".o"
        let objectPath: String? = {
            if typecheck { return nil }
            if emitModuleOnly { return nil }
            if let output {
                if emitObjectOnly { return output }
                // 链接模式下需要中间目标文件；放在缓存目录
                let stem = ((output as NSString).lastPathComponent as NSString).deletingPathExtension
                let cache = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first
                    ?? (NSHomeDirectory() + "/Library/Caches")
                let dir = cache + "/Terminal_Jailed/SwiftBuild/Objects"
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                return dir + "/\(sanitizeModuleName(stem.isEmpty ? derivedModule : stem))-\(UUID().uuidString.prefix(8)).o"
            }
            return (baseDir as NSString).appendingPathComponent(defaultObjectName)
        }()

        var fargs: [String] = [frontendAction]
        if singlePrimaryFile {
            fargs += ["-primary-file", sources[0]]
        } else {
            fargs += sources
        }
        fargs += ["-target", targetTriple, "-sdk", sdk, "-resource-dir", resourceDir,
                  "-module-name", derivedModule, "-module-cache-path", moduleCache ?? "",
                  "-diagnostic-style", "llvm", "-no-color-diagnostics", "-enable-cross-import-overlays"]
        if !typecheck && !emitModuleOnly { fargs += ["-swift-version", swiftVersionMode] }
        if autoParseAsLibrary { fargs.append("-parse-as-library") }
        fargs += optFlags
        for dir in importPaths { fargs += ["-I", dir] }
        for dir in frameworkDirs { fargs += ["-F", dir] }
        if let bridgeHeader { fargs += ["-import-objc-header", bridgeHeader] }
        if let emitModulePath { fargs += ["-emit-module-path", emitModulePath] }
        if FileManager.default.fileExists(atPath: pluginServerPath) {
            fargs += ["-in-process-plugin-server-path", pluginServerPath, "-plugin-path", frameworksDir]
        }
        fargs += frontendFlags
        if let objectPath {
            fargs += ["-o", objectPath]
        } else if emitModuleOnly, let emitModulePath {
            fargs += ["-o", emitModulePath]
        } else if typecheck {
            // typecheck 不需要 -o
        }
        if verbose {
            return ("swift-frontend -frontend " + fargs.map(shellQuote).joined(separator: " "), 0)
        }

        if !typecheck && !emitModuleOnly, output == nil {
            // 需要确定最终输出路径（可执行文件 / 库 / 单个 .o）
        }

        let frontendResult = await runFrontend(args: fargs, tag: "frontend")
        if frontendResult.0 != 0 || !frontendResult.1.isEmpty {
            // 编译器可能输出警告但成功；仅当非零或日志含 error: 判失败
            let log = frontendResult.1
            let hasError = frontendResult.0 != 0 || log.contains(": error:") || log.contains("error:")
            if frontendResult.0 != 0 || hasError {
                let detail = log.isEmpty ? "swift-frontend 退出码 \(frontendResult.0)" : log
                return (detail, frontendResult.0 != 0 ? frontendResult.0 : 1)
            }
            if !log.isEmpty && (typecheck || emitObjectOnly || emitModuleOnly) {
                return (log, 0)
            }
        } else if typecheck || emitObjectOnly || emitModuleOnly {
            return ("", 0)
        }

        // 仅编译目标文件 / 模块 / 类型检查：无需链接
        if typecheck || emitModuleOnly {
            return (frontendResult.1, 0)
        }
        if emitObjectOnly {
            let warnings = frontendResult.1
            if let objectPath, FileManager.default.fileExists(atPath: objectPath) {
                return (warnings, 0)
            }
            return ((warnings.isEmpty ? "" : warnings + "\n") + "swiftc: 未生成目标文件 \(objectPath ?? "")", 1)
        }

        guard let objectPath, FileManager.default.fileExists(atPath: objectPath) else {
            return ("swiftc: 未生成目标文件", 1)
        }

        // 最终链接输出路径
        let finalOutput: String = {
            if let output { return output }
            let base = ((sources[0] as NSString).lastPathComponent as NSString).deletingPathExtension
            let nameOut = emitLibrary ? "lib\(base.isEmpty ? derivedModule : base).dylib" : (base.isEmpty ? "main" : base)
            return (cwd as NSString).appendingPathComponent(nameOut)
        }()

        var linkArgs: [String] = [
            "-arch", "arm64",
            "-platform_version", "ios", deploymentTarget, sdkVersion,
            "-syslibroot", sdk,
            "-L\(sdk)/usr/lib/swift",
            "-L\(sdk)/usr/lib",
            "-F\(sdk)/System/Library/Frameworks",
            "-F\(sdk)/System/Library/PrivateFrameworks",
            "-rpath", "/usr/lib/swift"
        ]
        if emitLibrary { linkArgs.append("-dylib") }
        linkArgs.append(objectPath)
        linkArgs += inputObjects
        for dir in libraryDirs { linkArgs.append("-L\(dir)") }
        for dir in frameworkDirs { linkArgs.append("-F\(dir)") }
        for lib in libraries { linkArgs.append("-l\(lib)") }
        for fw in frameworks { linkArgs += ["-framework", fw] }
        linkArgs += linkFlags
        if !noStdlib { linkArgs.append("-lSystem") }
        let clangRT = resourceDir + "/libclang_rt.ios.a"
        if FileManager.default.fileExists(atPath: clangRT) { linkArgs.append(clangRT) }
        linkArgs += ["-fixup_chains", "-headerpad_max_install_names", "-adhoc_codesign", "-o", finalOutput]
        if verbose {
            return ("ld64.lld " + linkArgs.map(shellQuote).joined(separator: " "), 0)
        }

        let linkResult = await runLink(args: linkArgs, tag: "link")
        if linkResult.0 != 0 || !FileManager.default.fileExists(atPath: finalOutput) {
            var combined = frontendResult.1
            if !combined.isEmpty { combined += "\n" }
            if !linkResult.1.isEmpty { combined += linkResult.1 + "\n" }
            combined += L10n.pick(zh: "swiftc: 链接失败（ld64.lld 退出码 \(linkResult.0)）", en: "swiftc: link failed (ld64.lld exit code \(linkResult.0))")
            return (combined, linkResult.0 != 0 ? linkResult.0 : 1)
        }
        let perms: Int = emitLibrary ? 0o755 : 0o755
        try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: finalOutput)
        // 清理临时目标文件
        if output != nil { try? FileManager.default.removeItem(atPath: objectPath) }
        var outText = frontendResult.1
        if verbose {
            outText += (outText.isEmpty ? "" : "\n") + "Linked: \(finalOutput)"
        }
        return (outText, 0)
    }

    private static func resolveLinkerArg(_ value: String, cwd: String) -> String {
        if value.hasPrefix("-") || value.hasPrefix("@") || value.contains("=") { return value }
        if value.hasPrefix("/") { return value }
        let candidate = (cwd as NSString).appendingPathComponent(value)
        if FileManager.default.fileExists(atPath: candidate) { return candidate }
        return value
    }

    private static func sanitizeModuleName(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95 {
                out.unicodeScalars.append(scalar)
            } else {
                out.append("_")
            }
        }
        if out.isEmpty { return "main" }
        if let first = out.unicodeScalars.first, first.value >= 48 && first.value <= 57 { out = "_" + out }
        return out
    }

    private static func shellQuote(_ value: String) -> String {
        if value.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - xcodebuild Swift module helpers

    static func compileModule(sources: [String], moduleName: String, sdk: String,
                              deploymentTarget: String, outputObject: String,
                              moduleCache: String, importPaths: [String] = [],
                              verbose: Bool = false) async -> (Bool, String, String?) {
        guard ensureLoaded() else {
            return (false, "swiftc: \(lastLoadError ?? "Swift 编译器库未加载")", nil)
        }
        guard !sources.isEmpty else { return (true, "", nil) }
        try? FileManager.default.createDirectory(atPath: moduleCache, withIntermediateDirectories: true)
        let basenames = sources.map { ($0 as NSString).lastPathComponent }
        let hasMain = basenames.contains("main.swift")
        var useParseAsLibrary = !hasMain
        if !useParseAsLibrary {
            // 有些工程把 SwiftUI App 入口命名为 main.swift 并包含 @main：必须按库模式解析。
            for source in sources {
                if let text = try? String(contentsOfFile: source, encoding: .utf8),
                   text.contains("@main") || text.contains("@UIApplicationMain") || text.contains("@NSApplicationMain") {
                    useParseAsLibrary = true
                    break
                }
            }
        }
        var fargs: [String] = ["-c"] + sources
        fargs += ["-target", "arm64-apple-ios\(deploymentTarget)",
                  "-sdk", sdk,
                  "-resource-dir", resourceDir,
                  "-module-name", sanitizeModuleName(moduleName),
                  "-Onone", "-swift-version", "5",
                  "-module-cache-path", moduleCache,
                  "-diagnostic-style", "llvm", "-no-color-diagnostics",
                  "-enable-cross-import-overlays"]
        if useParseAsLibrary { fargs.append("-parse-as-library") }
        for dir in importPaths { fargs += ["-I", dir] }
        if FileManager.default.fileExists(atPath: pluginServerPath) {
            fargs += ["-in-process-plugin-server-path", pluginServerPath, "-plugin-path", frameworksDir]
        }
        fargs += ["-o", outputObject]
        let result = await runFrontend(args: fargs, tag: "xcodebuild-swift")
        let ok = result.0 == 0 && FileManager.default.fileExists(atPath: outputObject) &&
            !(result.1.contains(": error:") || result.1.contains("error:"))
        if verbose {
            return (ok, result.1, "swift-frontend -frontend " + fargs.map(shellQuote).joined(separator: " "))
        }
        return (ok, result.1, nil)
    }

    static func makeLinkArgs(objects: [String], output: String, sdk: String,
                             deploymentTarget: String, frameworks: [String],
                             frameworkDirs: [String] = [], libraryDirs: [String] = [],
                             libraries: [String] = [], extraLinker: [String] = [],
                             bundleStyle: Bool = false) -> [String] {
        var args: [String] = [
            "-arch", "arm64",
            "-platform_version", "ios", deploymentTarget, sdkVersion,
            "-syslibroot", sdk,
            "-L\(sdk)/usr/lib/swift",
            "-L\(sdk)/usr/lib",
            "-F\(sdk)/System/Library/Frameworks",
            "-F\(sdk)/System/Library/PrivateFrameworks",
            "-rpath", "/usr/lib/swift"
        ]
        if bundleStyle { args.append(contentsOf: ["-rpath", "@executable_path/Frameworks"]) }
        args += objects
        for dir in frameworkDirs { args.append("-F\(dir)") }
        for dir in libraryDirs { args.append("-L\(dir)") }
        for lib in libraries { args.append("-l\(lib)") }
        for fw in frameworks { args += ["-framework", fw] }
        args += extraLinker
        args += ["-lSystem"]
        let clangRT = resourceDir + "/libclang_rt.ios.a"
        if FileManager.default.fileExists(atPath: clangRT) { args.append(clangRT) }
        args += ["-fixup_chains", "-headerpad_max_install_names", "-adhoc_codesign", "-o", output]
        return args
    }
}
