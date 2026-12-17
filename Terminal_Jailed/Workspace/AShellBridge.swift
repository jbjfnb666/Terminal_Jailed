import Foundation
import Darwin

/// 单次终端命令的运行控制器：支持流式输出缓冲与用户中断/强制终止。
final class AShellRunControl: @unchecked Sendable {
    private let lock = NSLock()
    private var liveBuffer = ""
    private var everProducedLive = false
    private var interrupted = false
    private var force = false
    private var killHandler: ((Bool) -> Void)?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return interrupted
    }

    var isForceCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return force
    }

    var hasEverProducedLive: Bool {
        lock.lock(); defer { lock.unlock() }
        return everProducedLive
    }

    func appendLive(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        everProducedLive = true
        liveBuffer += text
        if liveBuffer.count > 1_000_000 {
            liveBuffer = String(liveBuffer.suffix(800_000))
        }
        lock.unlock()
    }

    func drainLive() -> String {
        lock.lock(); defer { lock.unlock() }
        let text = liveBuffer
        liveBuffer = ""
        return text
    }

    func setKillHandler(_ handler: @escaping (Bool) -> Void) {
        lock.lock()
        killHandler = handler
        let cancelled = interrupted
        let forceNow = force
        lock.unlock()
        if cancelled { handler(forceNow) }
    }

    func clearKillHandler() {
        lock.lock(); killHandler = nil; lock.unlock()
    }

    func interrupt() {
        lock.lock()
        let already = interrupted
        interrupted = true
        let handler = killHandler
        lock.unlock()
        if !already { handler?(false) }
    }

    func forceKill() {
        lock.lock()
        interrupted = true
        force = true
        let handler = killHandler
        lock.unlock()
        handler?(true)
    }
}

/// 加载内嵌的 a-Shell `ios_system` 运行时，让开发者版终端可以调用 a-Shell 的命令框架。
/// 运行时文件只在 ReleaseDev 构建时由 scripts/build_variants.sh 复制进 App。
final class AShellBridge {
    static let shared = AShellBridge()

    private typealias PopenFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<FILE>?
    private typealias SystemFn = @convention(c) (UnsafePointer<CChar>?) -> Int32
    private typealias InitEnvFn = @convention(c) () -> Void
    private typealias GetStatusFn = @convention(c) () -> Int32
    private typealias KillFn = @convention(c) () -> Int32
    private typealias CurrentPidFn = @convention(c) () -> Int32
    private typealias InterruptPidFn = @convention(c) (Int32) -> Int32
    private typealias KillPidFn = @convention(c) (Int32, Int32) -> Int32
    private typealias KillWorkerFn = @convention(c) (Int32, Int32) -> Int32
    private typealias CommandsFn = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias AddCommandListFn = @convention(c) (NSString?) -> UnsafeMutableRawPointer?

    private var handle: UnsafeMutableRawPointer?
    private var popenFn: PopenFn?
    private var systemFn: SystemFn?
    private var initEnvFn: InitEnvFn?
    private var statusFn: GetStatusFn?
    private var killFn: KillFn?
    private var currentPidFn: CurrentPidFn?
    private var interruptPidFn: InterruptPidFn?
    private var killPidFn: KillPidFn?
    private var killWorkerFn: KillWorkerFn?
    private var addCommandListFn: AddCommandListFn?
    private var initialized = false
    private var loadAttempted = false
    private let loadCondition = NSCondition()
    private var loading = false

    private init() {}

    /// 线程安全的懒加载：首次可在后台线程 dlopen ios_system，不阻塞启动主线程。
    var isAvailable: Bool {
        loadCondition.lock()
        while loading { loadCondition.wait() }
        if loadAttempted {
            let ok = initialized && popenFn != nil
            loadCondition.unlock()
            return ok
        }
        loadAttempted = true
        loading = true
        loadCondition.unlock()

        loadIfNeededBody()

        loadCondition.lock()
        loading = false
        loadCondition.broadcast()
        let ok = initialized && popenFn != nil
        loadCondition.unlock()
        return ok
    }

    private func loadIfNeededBody() {

        let candidates = [
            Bundle.main.bundlePath + "/Frameworks/ios_system.framework/ios_system",
            (Bundle.main.privateFrameworksPath ?? Bundle.main.bundlePath + "/Frameworks") + "/ios_system.framework/ios_system",
            Bundle.main.bundlePath + "/AShellRuntime/Frameworks/ios_system.framework/ios_system"
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            if let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) {
                self.handle = handle
                break
            } else if let error = dlerror() {
                NSLog("AShellBridge dlopen failed: %s", error)
            }
        }
        guard let handle else { return }

        popenFn = unsafeBitCast(dlsym(handle, "ios_popen"), to: PopenFn.self)
        systemFn = unsafeBitCast(dlsym(handle, "ios_system"), to: SystemFn.self)
        initEnvFn = unsafeBitCast(dlsym(handle, "initializeEnvironment"), to: InitEnvFn.self)
        statusFn = unsafeBitCast(dlsym(handle, "ios_getCommandStatus"), to: GetStatusFn.self)
        if let killSymbol = dlsym(handle, "ios_kill") {
            killFn = unsafeBitCast(killSymbol, to: KillFn.self)
        }
        if let symbol = dlsym(handle, "ios_currentPid") {
            currentPidFn = unsafeBitCast(symbol, to: CurrentPidFn.self)
        }
        if let symbol = dlsym(handle, "ios_interruptpid") {
            interruptPidFn = unsafeBitCast(symbol, to: InterruptPidFn.self)
        }
        if let symbol = dlsym(handle, "ios_killpid") {
            killPidFn = unsafeBitCast(symbol, to: KillPidFn.self)
        }
        if let symbol = dlsym(handle, "ios_kill_worker") {
            killWorkerFn = unsafeBitCast(symbol, to: KillWorkerFn.self)
        }
        addCommandListFn = unsafeBitCast(dlsym(handle, "addCommandList"), to: AddCommandListFn.self)

        // a-Shell 默认在主线程执行命令时同步等待子线程结束；ios_popen 需要先返回管道读端。
        // 若保持同步 join，超过管道缓冲区（约 64 KB）的输出会死锁。
        if let symbol = dlsym(handle, "joinMainThread") {
            symbol.assumingMemoryBound(to: UInt8.self).pointee = 0
        }
        // a-Shell 2.4.0 只随包提供 Python.framework 与 pythonA.framework 两个解释器槽，
        // 默认值 6 会在第 3 个 python3 命令时尝试加载不存在的 pythonB.framework 并返回状态 2。
        // Light 版移除 pythonA 槽后自动退回单槽。
        if let symbol = dlsym(handle, "numPythonInterpreters") {
            let hasSecondSlot = FileManager.default.fileExists(
                atPath: Bundle.main.bundlePath + "/Frameworks/pythonA.framework/pythonA")
            symbol.assumingMemoryBound(to: Int32.self).pointee = hasSecondSlot ? 2 : 1
        }
        guard popenFn != nil else { return }
        configureEnvironment()
        initialized = true
    }

    private func configureEnvironment() {
        let bundle = Bundle.main.bundlePath
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory()
        let library = NSSearchPathForDirectoriesInDomains(.libraryDirectory, .userDomainMask, true).first ?? NSHomeDirectory() + "/Library"
        let fm = FileManager.default

        func path(_ name: String) -> String { bundle + "/" + name }
        func containerPath(_ name: String) -> String { docs + "/" + name }

        // 先让 ios_system 初始化自己的 PATH/APPDIR；随后覆写 a-Shell 需要的资源目录。
        initEnvFn?()

        func set(_ key: String, _ value: String) { setenv(key, value, 1) }

        set("APPNAME", "a-Shell")
        set("APPVERSION", "2.4.0")
        set("APPBUILDNUMBER", "1")
        set("APPDIR", bundle)
        set("HOME", NSHomeDirectory())
        set("SHELL", path("bin/sh"))
        set("TERM", "xterm-256color")
        set("TERM_PROGRAM", "Terminal_Jailed")
        set("COLORTERM", "truecolor")
        set("PAGER", "less")
        set("TZ", TimeZone.current.identifier)
        if fm.fileExists(atPath: path("vim")) { set("VIMRUNTIME", path("vim")) }
        if fm.fileExists(atPath: path("cacert.pem")) { set("SSL_CERT_FILE", path("cacert.pem")) }
        if fm.fileExists(atPath: path("usr/share/magic.mgc")) { set("MAGIC", path("usr/share/magic.mgc")) }
        if fm.fileExists(atPath: path("terminfo")) { set("TERMINFO", path("terminfo") + "/") }
        if fm.fileExists(atPath: path("man")) { set("MANPATH", path("man") + ":" + library + "/man") }
        if fm.fileExists(atPath: path("ImageMagick-7")) {
            set("MAGICK_HOME", path("ImageMagick-7"))
            set("MAGICK_CONFIGURE_PATH", path("ImageMagick-7/config"))
        }
        if fm.fileExists(atPath: path("Library")) { set("PYTHONHOME", path("Library")) }
        if fm.fileExists(atPath: path("proj")) {
            set("PROJ_LIB", path("proj"))
            set("PROJ_DATA", path("proj"))
        }
        if fm.fileExists(atPath: path("Perl")) {
            set("PERL5LIB", containerPath("perl5/lib/perl5") + ":" + path("Perl"))
        }
        set("PERL_LOCAL_LIB_ROOT", containerPath("perl5"))
        set("PERL_CPANM_HOME", containerPath(".cpanm"))
        set("PERL_MM_OPT", "'INSTALL_BASE=" + containerPath("perl5") + "'")
        set("PERL_MB_OPT", "--install_base \"" + containerPath("perl5") + "\"")
        set("PIP_CONFIG_FILE", containerPath(".config/pip/pip.conf"))
        set("PIP_NO_BUILD_ISOLATION", "false")
        set("AWS_SHARED_CREDENTIALS_FILE", containerPath(".aws/credentials"))
        set("AWS_CONFIG_FILE", containerPath(".aws/config"))
        set("NLTK_DATA", containerPath("nltk_data"))
        set("XDG_CACHE_HOME", library + "/Caches")
        set("XDG_CONFIG_HOME", library + "/Preferences")
        set("SSH_HOME", docs)
        set("CURL_HOME", docs)
        set("PATH_LOCALE", docs)
        if fm.fileExists(atPath: path("usr/share/mk")) { set("MAKESYSPATH", path("usr/share/mk")) }
        set("DYLD_FRAMEWORK_PATH", bundle + "/Frameworks")
        set("DYLD_LIBRARY_PATH", bundle + "/Frameworks:" + bundle + "/usr/lib")
        set("PYTHONPYCACHEPREFIX", library + "/__pycache__")
        set("PYTHONUSERBASE", library)
        set("PYTHON_HISTORY", docs + "/.python_history")
        set("PYZMQ_BACKEND", "cffi")
        set("NODE_PATH", library + "/node_modules")
        set("NPM_CONFIG_PREFIX", library)
        set("BLINK_OVERLAYS", library + "/blinkroot:")

        // LLVM/Clang wasm 工具链：App 内置 sysroot 离线可用；clang 的资源头文件搜索路径固定为
        // ~/Library/usr/lib/clang/22，因此需要在容器 Library 中创建指向内置 sysroot 的链接。
        // 容器 Library/usr 保持真实可写目录（原生 pkg install f2c/llvm 等需要写入
        // ~/Library/usr/include 与 ~/Library/usr/lib），只把 lib/clang/22 链接到内置资源。
        let bundledSysroot = path("Library/usr")
        let containerUsr = library + "/usr"
        if fm.fileExists(atPath: bundledSysroot + "/lib/clang/22/include/float.h") {
            set("SYSROOT", bundledSysroot)
            // 旧版本把整个容器 Library/usr 链接到只读 App 包，迁移为真实目录。
            if (try? fm.destinationOfSymbolicLink(atPath: containerUsr)) != nil {
                try? fm.removeItem(atPath: containerUsr)
            }
            let containerClang = containerUsr + "/lib/clang"
            if (try? fm.destinationOfSymbolicLink(atPath: containerClang)) != nil {
                try? fm.removeItem(atPath: containerClang)
            }
            try? fm.createDirectory(atPath: containerClang, withIntermediateDirectories: true)
            let container22 = containerClang + "/22"
            let target22 = bundledSysroot + "/lib/clang/22"
            if let dest = try? fm.destinationOfSymbolicLink(atPath: container22) {
                // App 更新后 bundle UUID 会变化：旧符号链接可能指向已删除的旧 bundle。
                // destinationOfSymbolicLink 能识别悬空链接，确保始终指向当前 App 的 sysroot。
                if dest != target22 {
                    try? fm.removeItem(atPath: container22)
                    try? fm.createSymbolicLink(atPath: container22, withDestinationPath: target22)
                }
            } else if !fm.fileExists(atPath: container22) {
                try? fm.createSymbolicLink(atPath: container22, withDestinationPath: target22)
            }
        } else {
            set("SYSROOT", library + "/usr")
        }

        // 原生 a-Shell pkg 安装目录与预装软件包种子（~/Documents/bin、.pkg、~/Library/texlive 等）。
        materializeBundledPackages(bundle: bundle, docs: docs, library: library)
        let docsTmp = NSHomeDirectory() + "/tmp"
        for dir in [docsTmp, docs + "/tmp", docs + "/bin", docs + "/.pkg", library + "/man", library + "/bin",
                    docs + "/.terminal/bin"] {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        if #available(iOS 18.0, *) {
            set("CCC_OVERRIDE_OPTIONS", "#^--target=wasm32-wasip1 ^-fwasm-exceptions ^-mllvm=-wasm-use-legacy-eh=false +-lunwind")
        } else {
            set("CCC_OVERRIDE_OPTIONS", "#^--target=wasm32-wasip1 ^-fwasm-exceptions ^-mllvm=-wasm-use-legacy-eh=true +-lunwind")
        }

        // a-Shell 的 LLVM 与补充命令位于独立字典里，需要按需合并。
        let dictionaries = ["llvmDictionary.plist", "extraCommandsDictionary.plist",
                            "texCommandsDictionary.plist", "luatexCommandsDictionary.plist"]
        for dict in dictionaries {
            let file = path(dict)
            if fm.fileExists(atPath: file) {
                _ = addCommandListFn?(file as NSString)
            }
        }

        let prefixBin = docs + "/.terminal/bin"
        // 保持原生 a-Shell 查找顺序：~/Documents/bin、~/Library/bin 优先于 App bundle 内置命令，
        // 这样 pkg 安装的新命令与版本可以覆盖内置占位命令（如 jupyter）。
        // PATH 统一使用 PeakCommandPaths，同时覆盖 ~/Documents/perl5/bin、npm/node_modules 等目录。
        let existing = String(cString: getenv("PATH"))
        var ordered = PeakCommandPaths.pathDirectories()
        // 保持原生优先级：~/Documents/bin、~/Library/bin、~/.terminal/bin 位于内置命令与系统 PATH 之前。
        let priority = [containerPath("bin"), library + "/bin", prefixBin]
        for (offset, dir) in priority.enumerated() where !ordered.contains(dir) {
            ordered.insert(dir, at: min(offset, ordered.count))
        }
        for part in existing.split(separator: ":") {
            let value = String(part)
            if !value.isEmpty && !ordered.contains(value) { ordered.append(value) }
        }
        set("PATH", ordered.joined(separator: ":"))
        // 暴露全部命令目录与 AppBundle 快捷链接，供 env / which / 模型工具读取。
        for (key, value) in PeakCommandPaths.environmentMetadata() {
            set(key, value)
        }
    }

    private func ensureSeedSymlink(target: String, link: String) -> Bool {
        let fm = FileManager.default
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link) {
            if dest == target { return true }
            try? fm.removeItem(atPath: link)
        } else if fm.fileExists(atPath: link) {
            // 保留用户已有真实文件/目录。
            return false
        }
        let parent = (link as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        return (try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)) != nil
    }

    /// 把 PkgSeed/<Documents|Library> 镜像到容器；保留真实目录可写，叶子文件用符号链接
    /// 指向只读 App 包，避免首次启动复制数 GB TeX Live 数据。
    private func seedMergeDirectory(seed: String, target: String, depth: Int, symlinkTopLevelDirs: Bool, fm: FileManager) {
        try? fm.createDirectory(atPath: target, withIntermediateDirectories: true)
        guard let items = try? fm.contentsOfDirectory(atPath: seed) else { return }
        for name in items.sorted() {
            let src = (seed as NSString).appendingPathComponent(name)
            let dst = (target as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if depth <= 0 || symlinkTopLevelDirs {
                    _ = ensureSeedSymlink(target: src, link: dst)
                } else {
                    if let dest = try? fm.destinationOfSymbolicLink(atPath: dst) {
                        if dest == src { continue }
                        // 若是旧种子链接则替换；否则保留用户链接。
                        if dest.contains("/PkgSeed/") {
                            try? fm.removeItem(atPath: dst)
                        } else {
                            continue
                        }
                    }
                    seedMergeDirectory(seed: src, target: dst, depth: depth - 1,
                                       symlinkTopLevelDirs: false, fm: fm)
                }
            } else {
                _ = ensureSeedSymlink(target: src, link: dst)
            }
        }
    }

    /// 把单个种子条目链接到容器：文件与目录都可以直接整项链接。
    /// 目录冲突时仅在确认是旧版种子生成的目录（replaceDir）才替换，保留用户新增文件。
    private func ensureSeedItemSymlink(target: String, link: String, isDirectory: Bool,
                                       replaceDir: Bool, fm: FileManager) -> Bool {
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link) {
            if dest == target { return true }
            try? fm.removeItem(atPath: link)
        } else {
            var dstIsDir: ObjCBool = false
            if fm.fileExists(atPath: link, isDirectory: &dstIsDir) {
                if dstIsDir.boolValue {
                    guard isDirectory, replaceDir else { return false }
                    try? fm.removeItem(atPath: link)
                } else {
                    return false
                }
            }
        }
        let parent = (link as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        return (try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)) != nil
    }

    /// 可写目录（如 ~/Library/usr/include）：目录本身保持真实可写，直接子项整项链接。
    /// 旧版本把 include 下的 wasm32-* 等上万个文件逐个做成叶子链接，首次启动耗时约 10 秒；
    /// 改为目录级链接后只需约 160 个链接。
    private func materializeWritableDirWithLinkedChildren(seed: String, target: String,
                                                          replaceSeedDirs: Bool, fm: FileManager) {
        if let dest = try? fm.destinationOfSymbolicLink(atPath: target) {
            if dest.contains("/PkgSeed/") { try? fm.removeItem(atPath: target) }
        }
        try? fm.createDirectory(atPath: target, withIntermediateDirectories: true)
        guard let items = try? fm.contentsOfDirectory(atPath: seed) else { return }
        for name in items.sorted() {
            let src = (seed as NSString).appendingPathComponent(name)
            let dst = (target as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
            _ = ensureSeedItemSymlink(target: src, link: dst, isDirectory: isDir.boolValue,
                                      replaceDir: replaceSeedDirs, fm: fm)
        }
    }

    /// ~/Library/usr：include/share/lib 顶层保持真实可写目录，层级下的只读数据树整体链接。
    /// lib/clang 保持真实目录，便于额外挂载 lib/clang/22 -> 当前 App 内置 LLVM 22 sysroot；
    /// 种子里的 14.0.0 / 18 历史 sysroot 则整体链接。
    private func materializeUsrSeed(seed: String, target: String, replaceSeedDirs: Bool, fm: FileManager) {
        if let dest = try? fm.destinationOfSymbolicLink(atPath: target) {
            if dest.contains("/PkgSeed/") { try? fm.removeItem(atPath: target) }
        }
        try? fm.createDirectory(atPath: target, withIntermediateDirectories: true)
        guard let items = try? fm.contentsOfDirectory(atPath: seed) else { return }
        for name in items.sorted() {
            let src = (seed as NSString).appendingPathComponent(name)
            let dst = (target as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                _ = ensureSeedSymlink(target: src, link: dst)
                continue
            }
            switch name {
            case "include", "share":
                materializeWritableDirWithLinkedChildren(seed: src, target: dst,
                                                          replaceSeedDirs: replaceSeedDirs, fm: fm)
            case "lib":
                if let dest = try? fm.destinationOfSymbolicLink(atPath: dst) {
                    if dest.contains("/PkgSeed/") { try? fm.removeItem(atPath: dst) }
                }
                try? fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
                guard let libItems = try? fm.contentsOfDirectory(atPath: src) else { continue }
                for item in libItems.sorted() {
                    let s = (src as NSString).appendingPathComponent(item)
                    let d = (dst as NSString).appendingPathComponent(item)
                    var itemIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: s, isDirectory: &itemIsDir) else { continue }
                    if item == "clang" {
                        if let dest = try? fm.destinationOfSymbolicLink(atPath: d) {
                            if dest.contains("/PkgSeed/") { try? fm.removeItem(atPath: d) }
                        }
                        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
                        if let clangItems = try? fm.contentsOfDirectory(atPath: s) {
                            for cname in clangItems.sorted() {
                                // 跳过 22：由 configureEnvironment 指向 App 内置 sysroot。
                                if cname == "22" { continue }
                                let cs = (s as NSString).appendingPathComponent(cname)
                                let cd = (d as NSString).appendingPathComponent(cname)
                                var cIsDir: ObjCBool = false
                                guard fm.fileExists(atPath: cs, isDirectory: &cIsDir) else { continue }
                                _ = ensureSeedItemSymlink(target: cs, link: cd,
                                                          isDirectory: cIsDir.boolValue,
                                                          replaceDir: replaceSeedDirs, fm: fm)
                            }
                        }
                    } else {
                        _ = ensureSeedItemSymlink(target: s, link: d,
                                                  isDirectory: itemIsDir.boolValue,
                                                  replaceDir: replaceSeedDirs, fm: fm)
                    }
                }
            default:
                _ = ensureSeedSymlink(target: src, link: dst)
            }
        }
    }

    private func materializeBundledPackages(bundle: String, docs: String, library: String) {
        let fm = FileManager.default
        let seed = bundle + "/PkgSeed"
        guard fm.fileExists(atPath: seed) else { return }
        // 包含 App bundle 路径：App 更新后 bundle UUID 改变时自动刷新容器里的符号链接。
        let seedVersion = "2026-12-15.3|" + bundle
        let marker = docs + "/.terminal_jailed_pkgseed"
        let previous = (try? String(contentsOfFile: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if previous == seedVersion {
            return
        }
        let replaceSeedDirs = previous.hasPrefix("2026-")
        for i in 1...8 {
            try? fm.createDirectory(atPath: library + "/man/man\(i)", withIntermediateDirectories: true)
        }
        let seedDocs = seed + "/Documents"
        if let items = try? fm.contentsOfDirectory(atPath: seedDocs) {
            for name in items {
                let src = (seedDocs as NSString).appendingPathComponent(name)
                let dst = (docs as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
                if name == "bin" || name == ".pkg" {
                    seedMergeDirectory(seed: src, target: dst, depth: 0, symlinkTopLevelDirs: false, fm: fm)
                } else {
                    _ = ensureSeedSymlink(target: src, link: dst)
                }
            }
        }
        let seedLib = seed + "/Library"
        if let items = try? fm.contentsOfDirectory(atPath: seedLib) {
            for name in items {
                let src = (seedLib as NSString).appendingPathComponent(name)
                let dst = (library as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
                if !isDir.boolValue {
                    _ = ensureSeedSymlink(target: src, link: dst)
                    continue
                }
                switch name {
                case "usr":
                    materializeUsrSeed(seed: src, target: dst, replaceSeedDirs: replaceSeedDirs, fm: fm)
                case "man", "etc", "lib":
                    seedMergeDirectory(seed: src, target: dst, depth: 12, symlinkTopLevelDirs: false, fm: fm)
                case "bin":
                    seedMergeDirectory(seed: src, target: dst, depth: 1, symlinkTopLevelDirs: false, fm: fm)
                case "texlive", "node_modules", "share":
                    seedMergeDirectory(seed: src, target: dst, depth: 0, symlinkTopLevelDirs: true, fm: fm)
                default:
                    _ = ensureSeedSymlink(target: src, link: dst)
                }
            }
        }
        try? seedVersion.write(toFile: marker, atomically: true, encoding: .utf8)
    }

    /// 把 a-Shell 命令输出整理成终端可显示的纯文本：去掉 ANSI/VT 控制序列，统一换行。
    nonisolated private static func cleanOutput(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var result = String.UnicodeScalarView()
        result.reserveCapacity(text.unicodeScalars.count)
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let value = scalars[i].value
            if value == 0x1B {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i]
                if next == "[" {
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if (0x40...0x7E).contains(v) { break }
                    }
                } else if next == "]" {
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        if v == 0x07 { i += 1; break }
                        if v == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "\\" { i += 2; break }
                        i += 1
                    }
                } else if next == "(" || next == ")" || next == "#" || next == "%" {
                    i = min(i + 2, scalars.count)
                } else {
                    i += 1
                }
                continue
            }
            if value == 0x0D {
                if i + 1 < scalars.count, scalars[i + 1] == "\n" { i += 1 }
                result.append("\n")
                i += 1
                continue
            }
            if value == 0x08 {
                if !result.isEmpty { result.removeLast() }
                i += 1
                continue
            }
            if value == 0x00 {
                i += 1
                continue
            }
            result.append(scalars[i])
            i += 1
        }
        return String(result)
    }

    /// 执行一条命令并收集 stdout/stderr；cwd 是 Terminal_Jailed 当前终端目录。
    /// - 使用读写锁：普通命令共享读锁，最多 28 个 dash/sh/python/编译等命令同时运行；
    ///   内置 SSH 或包含 cd/pushd/popd 的命令使用写锁独占，避免进程级 cwd 互相干扰。
    /// - 以 poll + 非阻塞 read 读取输出；默认不设置超时（timeout 为 nil 或 <= 0 表示无限等待），
    ///   仅在显式指定 timeout 或 control.interrupt()/forceKill() 时终止命令。
    /// - control 不为 nil 时把输出实时推入 live 缓冲，供全屏终端流式显示。
    func run(_ command: String, cwd: String, timeout: TimeInterval? = nil,
             exclusive: Bool = false, wasmClangDisabled: Bool = false,
             control: AShellRunControl? = nil) async -> String {
        _ = isAvailable
        guard initialized, let popenFn else {
            return "a-Shell 运行时未嵌入（仅 Developer 版本包含）"
        }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // 收集 stderr（a-Shell 的 ios_system 支持 `2>&1` 重定向到管道）。
        // 已带重定向的命令保持原样，避免打乱其输出文件参数。
        let shellCommand = (trimmed.contains(">") || trimmed.contains("2>")) ? trimmed : trimmed + " 2>&1"
        let popen = popenFn
        let status = statusFn
        let limit: TimeInterval? = {
            guard let timeout, timeout.isFinite, timeout > 0 else { return nil }
            return timeout
        }()
        let byteCap = 4_000_000

        let exclusiveCwd = exclusive || AShellCoordinator.shared.needsExclusiveCwd(command: trimmed)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let skipRuntimeLock = PeakIOSRuntimeToolchainActive() != 0
                if !skipRuntimeLock {
                    if exclusiveCwd {
                        PeakIOSRuntimeLock()
                    } else {
                        PeakIOSRuntimeReaderLock()
                    }
                }
                let shouldChdir = AShellCoordinator.shared.acquire(cwd: cwd)
                let savedOverride = getenv("CCC_OVERRIDE_OPTIONS").map { String(cString: $0) }
                if wasmClangDisabled {
                    setenv("CCC_OVERRIDE_OPTIONS", "", 1)
                }
                defer {
                    control?.clearKillHandler()
                    if wasmClangDisabled {
                        if let savedOverride {
                            setenv("CCC_OVERRIDE_OPTIONS", savedOverride, 1)
                        } else {
                            unsetenv("CCC_OVERRIDE_OPTIONS")
                        }
                    }
                    AShellCoordinator.shared.release()
                    if !skipRuntimeLock {
                        if exclusiveCwd {
                            PeakIOSRuntimeUnlock()
                        } else {
                            PeakIOSRuntimeReaderUnlock()
                        }
                    }
                }
                if shouldChdir || exclusiveCwd {
                    cwd.withCString { _ = chdir($0) }
                }
                setenv("PWD", cwd, 1)

                guard let file = shellCommand.withCString({ cmd in
                    "r".withCString { mode in popen(cmd, mode) }
                }) else {
                    let code = status?() ?? 0
                    let message = code != 0 ? "命令返回状态 \(code)（无法启动：\(trimmed)）" : "无法启动命令：\(trimmed)"
                    control?.appendLive(message)
                    continuation.resume(returning: message)
                    return
                }

                let fd = fileno(file)
                let flags = fcntl(fd, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                }

                let currentPid = self.currentPidFn
                let interruptPid = self.interruptPidFn
                let killPid = self.killPidFn
                let killWorker = self.killWorkerFn
                let legacyKill = self.killFn
                let candidatePid = currentPid?() ?? 0

                func terminateCommand(force: Bool) {
                    var details: [String] = []
                    if candidatePid >= 0 {
                        if force {
                            if let killPid {
                                let rc = killPid(candidatePid, 9)
                                details.append("killpid(9)=\(rc)")
                            }
                            if let killWorker {
                                let rc = killWorker(candidatePid, 9)
                                details.append("worker(9)=\(rc)")
                            }
                            if let interruptPid {
                                let rc = interruptPid(candidatePid)
                                details.append("interrupt=\(rc)")
                            }
                            if let killPid {
                                let rc = killPid(candidatePid, 15)
                                details.append("killpid(15)=\(rc)")
                            }
                        } else {
                            if let interruptPid {
                                let rc = interruptPid(candidatePid)
                                details.append("interrupt=\(rc)")
                            }
                            if let killPid {
                                let rc = killPid(candidatePid, 2)
                                details.append("killpid(2)=\(rc)")
                            }
                            if let killWorker {
                                let rc = killWorker(candidatePid, 2)
                                details.append("worker(2)=\(rc)")
                            }
                        }
                    }
                    let fallback = legacyKill?() ?? -1
                    details.append("ios_kill=\(fallback)")
                    NSLog("AShellBridge %@ pid=%d %@", force ? "forceKill" : "interrupt", candidatePid, details.joined(separator: " "))
                }

                control?.setKillHandler { force in
                    terminateCommand(force: force)
                }

                let started = Date()
                let deadline: Date? = limit.map { started.addingTimeInterval($0) }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                var eof = false
                var timedOut = false
                var truncated = false
                var killed = false
                var cancelledByUser = false
                var forceCancelledByUser = false
                var cancelHandled = false
                var cancelDeadline: Date?
                var lastCleanEmitted = ""
                var lastStreamPush = Date.distantPast

                func stableUTF8String(_ data: Data) -> String {
                    if data.isEmpty { return "" }
                    if let direct = String(data: data, encoding: .utf8) { return direct }
                    let maxTrim = min(3, data.count)
                    if maxTrim > 0 {
                        for trim in 1...maxTrim {
                            let end = data.count - trim
                            if end > 0, let text = String(data: data.subdata(in: 0..<end), encoding: .utf8) {
                                return text
                            }
                        }
                    }
                    return String(decoding: data, as: UTF8.self)
                }

                func flushLive(force: Bool) {
                    guard let control else { return }
                    let now = Date()
                    if !force && now.timeIntervalSince(lastStreamPush) < 0.05 { return }
                    lastStreamPush = now
                    let clean = AShellBridge.cleanOutput(stableUTF8String(data))
                    if clean == lastCleanEmitted { return }
                    if clean.hasPrefix(lastCleanEmitted) {
                        let delta = String(clean.dropFirst(lastCleanEmitted.count))
                        if !delta.isEmpty {
                            control.appendLive(delta)
                            lastCleanEmitted = clean
                        }
                    } else {
                        let oldChars = Array(lastCleanEmitted)
                        let newChars = Array(clean)
                        var common = 0
                        while common < oldChars.count, common < newChars.count, oldChars[common] == newChars[common] {
                            common += 1
                        }
                        if newChars.count > common {
                            control.appendLive(String(newChars[common...]))
                        }
                        lastCleanEmitted = clean
                    }
                }

                func killCommand() {
                    guard !killed else { return }
                    killed = true
                    terminateCommand(force: true)
                }

                /// 非阻塞排空当前可读数据；返回 true 表示 EOF。
                func drain() -> Bool {
                    while true {
                        let count = buffer.withUnsafeMutableBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return read(fd, base, raw.count)
                        }
                        if count > 0 {
                            if data.count < byteCap {
                                let room = byteCap - data.count
                                data.append(buffer, count: min(count, room))
                            }
                            if data.count >= byteCap {
                                truncated = true
                                return false
                            }
                            if count < buffer.count { return false }
                            continue
                        } else if count == 0 {
                            return true
                        } else {
                            if errno == EAGAIN || errno == EWOULDBLOCK { return false }
                            if errno == EINTR { continue }
                            return false
                        }
                    }
                }

                while true {
                    if let control, control.isCancelled, !cancelHandled {
                        cancelHandled = true
                        cancelledByUser = true
                        forceCancelledByUser = control.isForceCancelled
                        killed = true
                        cancelDeadline = Date().addingTimeInterval(forceCancelledByUser ? 0.3 : 0.9)
                    }
                    if let cancelDeadline, Date() >= cancelDeadline {
                        break
                    }
                    if drain() {
                        eof = true
                        break
                    }
                    flushLive(force: false)
                    if truncated {
                        killCommand()
                        break
                    }
                    let now = Date()
                    if let deadline, now >= deadline {
                        timedOut = true
                        killCommand()
                        break
                    }
                    var wait: TimeInterval = 0.08
                    if let deadline {
                        wait = min(0.08, max(0.005, deadline.timeIntervalSince(now)))
                    }
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&pfd, 1, Int32(max(1, wait * 1000)))
                    if ready > 0 {
                        let events = Int16(pfd.revents)
                        if (events & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                            if drain() {
                                eof = true
                                break
                            }
                            if (events & Int16(POLLHUP)) != 0 {
                                eof = true
                                break
                            }
                        }
                    }
                }

                // 超时/超量/用户终止后给运行时短暂清理线程并关闭管道写端。
                if !eof && killed {
                    let grace: TimeInterval = cancelledByUser ? (forceCancelledByUser ? 0.2 : 0.3) : 1.0
                    let graceDeadline = Date().addingTimeInterval(grace)
                    while Date() < graceDeadline {
                        if drain() {
                            eof = true
                            break
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        _ = poll(&pfd, 1, 50)
                    }
                }

                flushLive(force: true)
                if eof {
                    fclose(file)
                }
                // 若线程仍未退出，故意保留该 fd 不关闭：避免写端 SIGPIPE 或 fd 被复用导致进程崩溃。

                let code = status?() ?? 0
                let cleanText = AShellBridge.cleanOutput(String(decoding: data, as: UTF8.self))
                var notice = ""
                if truncated {
                    if !cleanText.isEmpty, !cleanText.hasSuffix("\n") { notice += "\n" }
                    notice += "⚠️ 输出超过 4 MB，已终止命令：\(trimmed)\n"
                } else if timedOut {
                    if !cleanText.isEmpty, !cleanText.hasSuffix("\n") { notice += "\n" }
                    let seconds = String(format: "%.0f", limit ?? 0)
                    if L10n.isEnglish {
                        notice += "⏱ Command timed out after \(seconds)s and was terminated: \(trimmed)\n"
                        notice += "Tip: terminal has no timeout by default; set the terminal tool `timeout` parameter or prefix the command with `timeout <seconds> <command>` (any positive seconds)."
                    } else {
                        notice += "⏱ 命令执行超时（\(seconds) 秒），已终止：\(trimmed)\n"
                        notice += "提示：终端默认不设置超时；可用 terminal 工具的 timeout 参数，或在命令前加 `timeout <秒数> <命令>`（秒数不限）。"
                    }
                } else if cancelledByUser {
                    if !cleanText.isEmpty, !cleanText.hasSuffix("\n") { notice += "\n" }
                    if forceCancelledByUser {
                        notice += L10n.isEnglish
                            ? "⏹ Force terminated: \(trimmed)\n"
                            : "⏹ 已强制终止：\(trimmed)\n"
                    } else {
                        notice += L10n.isEnglish
                            ? "^C Interrupted: \(trimmed)\n"
                            : "^C 已中断：\(trimmed)\n"
                    }
                } else if cleanText.isEmpty && code != 0 {
                    notice = "命令返回状态 \(code)"
                }
                if let control, !notice.isEmpty {
                    control.appendLive(notice)
                }
                continuation.resume(returning: cleanText + notice)
            }
        }
    }
}

/// a-Shell 运行时并发协调器：
/// - 同一 cwd 下最多同时运行 28 个命令（底层 ios_system 已扩展到 32 个 dash 槽位）；
/// - 不同 cwd 的命令自动排队等待，切换 cwd 时不会互相篡改进程目录；
/// - 含 cd/pushd/popd 的命令走写锁独占。
final class AShellCoordinator {
    static let shared = AShellCoordinator()

    private let condition = NSCondition()
    private var activeCwd = ""
    private var activeCount = 0
    private let maxConcurrent = 28

    private init() {}

    func needsExclusiveCwd(command: String) -> Bool {
        let pattern = "(^|[\\s;&|(){}])[[:space:]]*(cd|pushd|popd)([\\s;&|(){}]|$)"
        if command.range(of: pattern, options: .regularExpression) != nil { return true }
        if command.contains("source ") || command.contains(". ") && command.hasPrefix(". ") { return true }
        return false
    }

    /// 返回是否需要切换进程 cwd。调用前必须已持有 ios_system 读锁或写锁。
    func acquire(cwd: String) -> Bool {
        let canonical = URL(fileURLWithPath: cwd).standardizedFileURL.path
        condition.lock()
        while true {
            if activeCount == 0 {
                activeCwd = canonical
                activeCount = 1
                condition.unlock()
                return true
            }
            if activeCwd == canonical && activeCount < maxConcurrent {
                activeCount += 1
                condition.unlock()
                return false
            }
            condition.wait()
        }
    }

    func release() {
        condition.lock()
        activeCount = max(0, activeCount - 1)
        if activeCount == 0 { activeCwd = "" }
        condition.broadcast()
        condition.unlock()
    }
}
