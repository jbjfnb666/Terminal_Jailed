import Foundation

/// 端侧 iOS App 编译构建链：
/// - 内嵌 iPhoneOS 27.0 SDK（bundle 内 ios27-sdk.zip，首次使用自动解压到 Application Support）
/// - clang / clang++ (LLVM 22) 交叉编译 arm64-apple-ios27.0 的 C / Objective-C / Objective-C++
/// - ld64.lld 链接 Mach-O，IOSSigner 注入 ad-hoc 签名与 entitlements
/// - 生成 Info.plist、.app bundle、资源拷贝、基础 xcodeproj / iosbuild.json 解析
/// 说明：非越狱 iOS 沙盒内无法运行 Apple 的 Swift 编译器（Apple 未提供 iOS 版 swiftc），
/// Swift 文件可编辑/分析但完整 Swift 编译需在 Mac 上使用 Xcode；其余 C/ObjC/链接/签名/IPA 全流程本机完成。
@MainActor
enum IOSBuildChain {
    static let sdkVersion = "27.0"

    // MARK: - SDK

    static func sdkDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Terminal_Jailed/Toolchain/iPhoneOS27.0.sdk", isDirectory: true)
    }

    static let sdkExtractionVersion = "ios27.0-symlink-tbd-arm64-v2"

    static func sdkReadyPath() -> String? {
        let sdk = sdkDirectory()
        let marker = sdk.appendingPathComponent("SDKSettings.json")
        let version = sdk.appendingPathComponent(".terminal_jailed_sdk_version")
        guard FileManager.default.fileExists(atPath: marker.path),
              let current = try? String(contentsOf: version, encoding: .utf8),
              current.trimmingCharacters(in: .whitespacesAndNewlines) == sdkExtractionVersion else { return nil }
        return sdk.path
    }

    static func ensureSDK() async -> String {
        if let ready = sdkReadyPath() { return ready }
        let fm = FileManager.default
        let support = sdkDirectory().deletingLastPathComponent()
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? NSHomeDirectory()
        let candidates = [
            Bundle.main.bundlePath + "/ios27-sdk.zip",
            docs + "/.toolchain/ios27-sdk.zip",
            docs + "/ios27-sdk.zip"
        ]
        guard let zip = candidates.first(where: { fm.fileExists(atPath: $0) }) else { return "" }
        let target = sdkDirectory()
        let result: String = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try fm.createDirectory(at: support, withIntermediateDirectories: true)
                    let data = try Data(contentsOf: URL(fileURLWithPath: zip))
                    let archive = try ZipArchive(data: data)
                    for entry in archive.entries {
                        let name = entry.name.replacingOccurrences(of: "\\", with: "/")
                        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("../") else { continue }
                        let dest = support.appendingPathComponent(name)
                        var isDir: ObjCBool = false
                        let exists = fm.fileExists(atPath: dest.path, isDirectory: &isDir)
                        if entry.isDirectory {
                            if exists && !isDir.boolValue {
                                try? fm.removeItem(atPath: dest.path)
                            }
                            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                        } else if entry.isSymlink {
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            if exists || (try? fm.destinationOfSymbolicLink(atPath: dest.path)) != nil {
                                try? fm.removeItem(atPath: dest.path)
                            }
                            let content = try archive.extract(entry)
                            let linkTarget = String(decoding: content, as: UTF8.self)
                            try fm.createSymbolicLink(atPath: dest.path, withDestinationPath: linkTarget)
                        } else {
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            if exists && isDir.boolValue {
                                try? fm.removeItem(atPath: dest.path)
                            }
                            if (try? fm.destinationOfSymbolicLink(atPath: dest.path)) != nil {
                                try? fm.removeItem(atPath: dest.path)
                            }
                            let content = try archive.extract(entry)
                            try content.write(to: dest, options: .atomic)
                        }
                    }
                    let marker = target.appendingPathComponent("SDKSettings.json")
                    if fm.fileExists(atPath: marker.path) {
                        try? sdkExtractionVersion.write(to: target.appendingPathComponent(".terminal_jailed_sdk_version"),
                                                       atomically: true, encoding: .utf8)
                        continuation.resume(returning: target.path)
                    } else {
                        continuation.resume(returning: "")
                    }
                } catch {
                    continuation.resume(returning: "")
                }
            }
        }
        return result
    }

    // MARK: - Quoting / bridge helpers

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    struct CommandResult {
        let output: String
        let status: Int32
        var ok: Bool { status == 0 }
    }

    /// 通过 a-Shell 并发 dash 池执行构建命令（写锁独占、临时清除 wasm clang override）。
    static func runCommand(_ command: String, cwd: String, timeout: TimeInterval = 180) async -> CommandResult {
        let marker = "__PEAK_RC__="
        let wrapped = "dash -c " + quote("( \(command) ) 2>&1; printf '\\n\(marker)%s\\n' $?")
        let raw = await AShellBridge.shared.run(wrapped, cwd: cwd, timeout: timeout,
                                                exclusive: true, wasmClangDisabled: true)
        var status: Int32 = 1
        var lines = raw.components(separatedBy: "\n")
        for index in lines.indices.reversed() {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(marker) {
                status = Int32(line.dropFirst(marker.count)) ?? 1
                lines.remove(at: index)
                break
            }
        }
        return CommandResult(output: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                             status: status)
    }

    // MARK: - xcrun / xcode-select / tool wrappers

    static func xcrun(args: [String], cwd: String, timeout: TimeInterval? = nil) async -> String {
        if args.isEmpty || args.contains("--help") || args.contains("-h") {
            return xcrunHelp
        }
        if args.contains("--version") && args.count == 1 {
            return "xcrun version 70 (Terminal_Jailed on-device: iOS 27.0 SDK + clang/LLVM 22 + ld64.lld + codesign/ldid/zsign + devicectl)"
        }
        // 解析 --sdk/-sdk <name>
        var sdkName = "iphoneos"
        var rest: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if (arg == "--sdk" || arg == "-sdk" || arg == "--toolchain"), i + 1 < args.count {
                if arg != "--toolchain" { sdkName = args[i + 1] }
                i += 2
                continue
            }
            rest.append(arg)
            i += 1
        }
        if rest.isEmpty { return xcrunHelp }
        let first = rest[0]
        if first == "--show-sdk-path" {
            let sdk = await ensureSDK()
            return sdk.isEmpty ? L10n.pick(zh: "xcrun: error: 无法解压内嵌 iOS 27.0 SDK（bundle 中缺少 ios27-sdk.zip）", en: "xcrun: error: unable to extract the embedded iOS 27.0 SDK (ios27-sdk.zip missing from the bundle)") : sdk
        }
        if first == "--show-sdk-version" { return sdkVersion }
        if first == "--show-sdk-build-version" { return "27A266a" }
        if first == "--show-sdk-platform-path" { return (await ensureSDK()).isEmpty ? "" : "/Terminal_Jailed/iPhoneOS.platform" }
        if first == "--find" || first == "-f" {
            guard rest.count > 1 else { return L10n.pick(zh: "xcrun: error: --find 需要工具名", en: "xcrun: error: --find requires a tool name") }
            let tool = rest[1]
            return findTool(tool)
        }
        if first == "xcodebuild" {
            return await xcodebuild(args: Array(rest.dropFirst()), cwd: cwd)
        }
        if first == "devicectl" {
            return await DeveloperTools.xcrunCompat(args: rest, cwd: cwd, timeout: timeout)
        }
        if first == "simctl" {
            return L10n.pick(zh: "xcrun simctl: 本机是物理 iOS 设备，没有 iOS Simulator。请使用 `xcrun devicectl` 子集或本机 iOS 构建链（xcodebuild/clang/ld64.lld）。", en: "xcrun simctl: this is a physical iOS device with no iOS Simulator. Use the `xcrun devicectl` subset or the on-device iOS build chain (xcodebuild/clang/ld64.lld).")
        }
        if ["codesign", "ldid", "zsign"].contains(first) {
            return await IOSSigner.command(name: first, args: Array(rest.dropFirst()), cwd: cwd)
        }
        if first == "swiftc" || first == "swift" {
            return await swiftCommand(name: first, args: Array(rest.dropFirst()), cwd: cwd)
        }
        if first == "clang" || first == "clang++" || first == "cc" || first == "c++" {
            return await clangCommand(name: first, args: Array(rest.dropFirst()), cwd: cwd, forceIOS: false)
        }
        if first == "actool" || first == "ibtool" || first == "momc" || first == "metal" {
            return L10n.pick(zh: "\(first): Terminal_Jailed 端侧工具链提供 clang/ld64.lld/codesign/ldid/zsign；\(first)（Interface Builder / Asset Catalog / Metal 编译器）未随 a-Shell 提供，可用代码创建界面/图标或在 Mac 上运行完整 Xcode。", en: "\(first): the Terminal_Jailed on-device toolchain provides clang/ld64.lld/codesign/ldid/zsign; \(first) (Interface Builder / Asset Catalog / Metal compiler) is not bundled with a-Shell — create UI/icons in code or run full Xcode on a Mac.")
        }
        if first == "xcode-select" {
            return xcodeSelectHelp
        }
        return findTool(first)
    }

    static func findTool(_ tool: String) -> String {
        let bundle = Bundle.main.bundlePath
        let aShellTools: Set<String> = ["clang", "clang++", "wasm-ld", "llvm-ar", "lld", "ar", "ld", "ld64.lld", "ld.lld", "swift", "swiftc"]
        let native: Set<String> = ["codesign", "ldid", "zsign", "xcodebuild", "xcrun", "actool", "xcode-select", "otool", "nm", "strings", "lipo", "size", "file", "class-dump", "plistutil", "debugserver", "lldb"]
        if native.contains(tool) { return "\(bundle)/bin/\(tool)" + L10n.pick(zh: "（Terminal_Jailed 内置命令）", en: " (Terminal_Jailed built-in command)") }
        if aShellTools.contains(tool) { return "\(bundle)/bin/\(tool)" + L10n.pick(zh: "（a-Shell 运行时）", en: " (a-Shell runtime)") }
        return "xcrun: error: unable to find utility \"\(tool)\" (Terminal_Jailed on-device toolchain)"
    }

    static func xcodeSelectCommand(args: [String]) -> String {
        if args.contains("--version") || args.contains("-version") { return "xcode-select version 2409 (Terminal_Jailed on-device toolchain)" }
        if args.contains("--print-path") || args.contains("-p") {
            let sdk = sdkReadyPath()
            return sdk ?? (NSHomeDirectory() + "/Library/Application Support/Terminal_Jailed/Toolchain")
        }
        return xcodeSelectHelp
    }

    static func swiftCommandWithStatus(name: String, args: [String], cwd: String) async -> (String, Int32) {
        await OnDeviceSwift.command(name: name, args: args, cwd: cwd)
    }

    static func swiftCommand(name: String, args: [String], cwd: String) async -> String {
        let result = await OnDeviceSwift.command(name: name, args: args, cwd: cwd)
        return result.0
    }

    static func clangCommand(name: String, args: [String], cwd: String, forceIOS: Bool) async -> String {
        var clangArgs = args
        var ios = forceIOS
        if clangArgs.first == "--ios-sdk" {
            clangArgs.removeFirst()
            ios = true
        }
        let joined = clangArgs.joined(separator: " ")
        if joined.contains("arm64-apple-ios") || joined.contains("iphoneos") || joined.contains("iPhoneOS") {
            ios = true
        }
        if clangArgs.contains("--version") && !ios {
            return await AShellBridge.shared.run(name + " " + clangArgs.map(quote).joined(separator: " "), cwd: cwd, timeout: 30)
        }
        guard ios else {
            // 维持 a-Shell 默认 wasm32-wasip1 编译行为
            return await AShellBridge.shared.run(rawClangLine(name, clangArgs), cwd: cwd, timeout: 120)
        }
        _ = clangArgs
        // 显式 iOS 构建：补齐 SDK / target 参数后交给 xcrun 同款执行路径
        let sdk = await ensureSDK()
        guard !sdk.isEmpty else { return "clang: 无法准备内嵌 iOS 27.0 SDK" }
        var finalArgs = clangArgs
        if !joined.contains("-target") && !joined.contains("--target") {
            finalArgs.insert(contentsOf: ["-target", "arm64-apple-ios\(sdkVersion)"], at: 0)
        }
        if !joined.contains("-isysroot") {
            finalArgs.insert(contentsOf: ["-isysroot", sdk], at: 0)
        }
        let line = "clang " + finalArgs.map(quote).joined(separator: " ")
        let result = await runCommand(line, cwd: cwd, timeout: 180)
        return result.output.isEmpty ? (result.ok ? "" : L10n.pick(zh: "clang: 编译失败 (status \(result.status))", en: "clang: compilation failed (status \(result.status))")) : result.output
    }

    private static func rawClangLine(_ name: String, _ args: [String]) -> String {
        ([name] + args).map(quote).joined(separator: " ")
    }

    // MARK: - xcodebuild

    struct BuildSpec {
        var projectDir: String
        var productName: String
        var bundleID: String
        var deploymentTarget: String = "27.0"
        var sources: [String] = []
        var swiftSources: [String] = []
        var resources: [String] = []
        var frameworks: Set<String> = []
        var includeDirs: [String] = []
        var infoPlist: String?
        var entitlements: String?
        var configuration: String = "Debug"
        var derivedData: String
        var verbose: Bool = false
    }

    static func xcodebuild(args: [String], cwd: String) async -> String {
        if args.contains("-version") || args.contains("--version") || args.contains("-v") {
            return "Xcode 27.0\nBuild version 27A266a (Terminal_Jailed on-device toolchain: clang 22 + Swift 6.4.2 + iPhoneOS 27.0 SDK + ld64.lld + ldid/zsign/codesign)"
        }
        if args.contains("-showsdks") {
            let sdk = await ensureSDK()
            let state = sdk.isEmpty ? L10n.pick(zh: "SDK 尚未解压（bundle 缺少 ios27-sdk.zip）", en: "SDK not extracted yet (ios27-sdk.zip missing from bundle)") : "iPhoneOS27.0.sdk"
            return """
            iOS 27.0 -sdk iphoneos27.0
                SDK: \(sdk.isEmpty ? "未就绪" : sdk)
                Status: \(state)
                Compiler: clang/LLVM 22 (arm64-apple-ios27.0) + Swift 6.4.2 (in-process swift-frontend)
                Linker: ld64.lld (内嵌 Swift 工具链 lld) + codesign/ldid/zsign (ad-hoc)
                Swift Runtime: Swift 6.4.2 标准库接口 + iPhoneOS 27.0 SDK .swiftinterface + 宏插件
            """
        }
        if args.contains("-list") {
            return listProjects(args: args, cwd: cwd)
        }
        if args.contains("-showBuildSettings") {
            let spec = parseSpec(args: args, cwd: cwd)
            return """
                PRODUCT_NAME = \(spec.productName)
                PRODUCT_BUNDLE_IDENTIFIER = \(spec.bundleID)
                IPHONEOS_DEPLOYMENT_TARGET = \(spec.deploymentTarget)
                SDKROOT = iphoneos27.0
                CONFIGURATION = \(spec.configuration)
                BUILT_PRODUCTS_DIR = \(spec.derivedData)/Build/Products/\(spec.configuration)-iphoneos
                WRAPPER_NAME = \(spec.productName).app
                SWIFT_VERSION = 5.0 (on-device Swift 6.4.2 compiler)
            """
        }
        if args.contains("-help") || args.contains("--help") {
            return xcodebuildHelp
        }
        let hasAction = args.contains("build") || args.contains("clean") || args.contains("test") || args.contains("archive") || args.contains("install")
        if !hasAction {
            return L10n.pick(zh: "xcodebuild: 缺少 action（build/clean/archive/test）。", en: "xcodebuild: missing action (build/clean/archive/test). ") + xcodebuildHelp
        }
        if args.contains("clean") && !args.contains("build") {
            let spec = parseSpec(args: args, cwd: cwd)
            try? FileManager.default.removeItem(atPath: spec.derivedData + "/Build")
            return "** CLEAN SUCCEEDED **"
        }
        return await performBuild(args: args, cwd: cwd)
    }

    private static func listProjects(args: [String], cwd: String) -> String {
        let projectDir: String
        if let project = value(after: "-project", in: args) {
            let path = IOSSigner.resolve(project, cwd: cwd)
            projectDir = (path as NSString).deletingLastPathComponent
        } else {
            projectDir = cwd
        }
        let name = (((projectDir as NSString).lastPathComponent) as NSString).deletingPathExtension
        var lines = ["Information about project \"\(name)\":", "    Targets:", "        \(name)", "", "    Build Configurations:", "        Debug", "        Release"]
        return lines.joined(separator: "\n")
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        let value = args[index + 1]
        return value.hasPrefix("-") ? nil : value
    }

    static func parseSpec(args: [String], cwd: String) -> BuildSpec {
        let projectDir: String
        if let project = value(after: "-project", in: args) {
            let path = IOSSigner.resolve(project, cwd: cwd)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                projectDir = path
            } else {
                projectDir = (path as NSString).deletingLastPathComponent
            }
        } else if let workspace = value(after: "-workspace", in: args) {
            projectDir = (IOSSigner.resolve(workspace, cwd: cwd) as NSString).deletingLastPathComponent
        } else {
            projectDir = cwd
        }
        let configuration = value(after: "-configuration", in: args) ?? "Debug"
        let derived = value(after: "-derivedDataPath", in: args).map { IOSSigner.resolve($0, cwd: cwd) } ?? ((cwd as NSString).appendingPathComponent("build"))
        let scheme = value(after: "-scheme", in: args) ?? value(after: "-target", in: args)
        var spec = BuildSpec(projectDir: projectDir,
                             productName: scheme ?? (((cwd as NSString).lastPathComponent as NSString).deletingPathExtension),
                             bundleID: "com.terminal_jailed.app",
                             configuration: configuration,
                             derivedData: derived)
        spec.verbose = !args.contains("-quiet")

        // iosbuild.json 优先
        let jsonPath = (projectDir as NSString).appendingPathComponent("iosbuild.json")
        if let data = FileManager.default.contents(atPath: jsonPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let v = obj["name"] as? String { spec.productName = v }
            if let v = obj["bundleID"] as? String ?? obj["bundleIdentifier"] as? String { spec.bundleID = v }
            if let v = obj["deploymentTarget"] as? String { spec.deploymentTarget = v }
            if let v = obj["configuration"] as? String { spec.configuration = v }
            if let v = obj["infoPlist"] as? String { spec.infoPlist = IOSSigner.resolve(v, cwd: projectDir) }
            if let v = obj["entitlements"] as? String { spec.entitlements = IOSSigner.resolve(v, cwd: projectDir) }
            if let arr = obj["sources"] as? [String] {
                let resolved = arr.map { IOSSigner.resolve($0, cwd: projectDir) }
                spec.sources = resolved.filter { ($0 as NSString).pathExtension.lowercased() != "swift" }
                spec.swiftSources = resolved.filter { ($0 as NSString).pathExtension.lowercased() == "swift" }
            }
            if let arr = obj["resources"] as? [String] { spec.resources = arr.map { IOSSigner.resolve($0, cwd: projectDir) } }
            if let arr = obj["frameworks"] as? [String] { spec.frameworks.formUnion(arr) }
            if let arr = obj["includeDirs"] as? [String] { spec.includeDirs = arr.map { IOSSigner.resolve($0, cwd: projectDir) } }
        }
        // project.pbxproj 启发式解析
        let pbxDir = findPbxprojRoot(projectDir)
        if let pbxDir {
            let pbxPath = (pbxDir as NSString).appendingPathComponent("project.pbxproj")
            if let text = try? String(contentsOfFile: pbxPath, encoding: .utf8) {
                if let v = firstRegex(text, #"PRODUCT_BUNDLE_IDENTIFIER\s*=\s*"?([^";]+)"?;"#), !v.contains("$(") {
                    spec.bundleID = v.trimmingCharacters(in: .whitespaces)
                }
                if let v = firstRegex(text, #"INFOPLIST_FILE\s*=\s*"?([^";]+)"?;"#), !v.contains("$(") {
                    spec.infoPlist = IOSSigner.resolve(v.trimmingCharacters(in: .whitespaces), cwd: projectDir)
                }
                if let v = firstRegex(text, #"IPHONEOS_DEPLOYMENT_TARGET\s*=\s*"?([0-9.]+)"?;"#) {
                    spec.deploymentTarget = v
                }
                if let v = firstRegex(text, #"PRODUCT_NAME\s*=\s*"?([^";]+)"?;"#), !v.contains("$("), value(after: "-scheme", in: args) == nil {
                    spec.productName = v.trimmingCharacters(in: .whitespaces)
                }
                for fw in allRegex(text, #"([A-Za-z0-9_]+)\.framework"#) where !["System", "Library"].contains(fw) {
                    spec.frameworks.insert(fw)
                }
            }
        }
        spec.bundleID = sanitizeBundleID(spec.bundleID)
        // 自动收集源文件 / 头文件目录 / 资源
        if spec.sources.isEmpty {
            spec.sources = collectFiles(root: projectDir, extensions: ["c", "m", "mm", "cc", "cpp", "cxx"])
        }
        if spec.swiftSources.isEmpty {
            spec.swiftSources = collectFiles(root: projectDir, extensions: ["swift"])
        }
        if spec.resources.isEmpty {
            for name in ["Resources", "Assets", "www"] {
                let dir = (projectDir as NSString).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: dir) { spec.resources.append(dir) }
            }
            for file in ["Info.plist", "LaunchScreen.storyboard"] {
                let path = (projectDir as NSString).appendingPathComponent(file)
                if file != "Info.plist", FileManager.default.fileExists(atPath: path) { spec.resources.append(path) }
            }
        }
        let headers = (projectDir as NSString).appendingPathComponent("Headers")
        if FileManager.default.fileExists(atPath: headers) { spec.includeDirs.append(headers) }
        // 根据 #import <Kit/...> 自动补充链接框架
        for source in spec.sources {
            if let text = try? String(contentsOfFile: source, encoding: .utf8) {
                for kit in allRegex(text, #"(?m)#(?:import|include)\s*<([A-Za-z0-9_]+)/"#) {
                    spec.frameworks.insert(kit)
                }
            }
        }
        spec.frameworks.formUnion(["Foundation", "UIKit"])
        return spec
    }

    private static func findPbxprojRoot(_ dir: String) -> String? {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: dir) {
            for item in items where item.hasSuffix(".xcodeproj") {
                if fm.fileExists(atPath: (dir as NSString).appendingPathComponent(item + "/project.pbxproj")) { return dir }
            }
        }
        return nil
    }

    private static func sanitizeBundleID(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = "com.terminal_jailed.app" }
        value = value.replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: "com.terminal_jailed.app")
        value = value.replacingOccurrences(of: "$(PRODUCT_NAME:rfc1034identifier)", with: "app")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        value = String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return value.contains(".") ? value : "com.terminal_jailed.\(value)"
    }

    private static func collectFiles(root: String, extensions: Set<String>) -> [String] {
        let fm = FileManager.default
        let skipDirs: Set<String> = ["build", "build_check", "DerivedData", ".build", ".git", "Pods", "Carthage", "node_modules", ".terminal", ".baristore"]
        guard let en = fm.enumerator(atPath: root) else { return [] }
        var result: [String] = []
        for case let rel as String in en {
            let name = (rel as NSString).lastPathComponent
            let full = (root as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if skipDirs.contains(name) || name.hasPrefix(".") || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcassets") || name.hasSuffix(".framework") {
                    en.skipDescendants()
                }
                continue
            }
            if extensions.contains((full as NSString).pathExtension.lowercased()) {
                result.append(full)
            }
        }
        return result.sorted()
    }

    private static func firstRegex(_ text: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func allRegex(_ text: String, _ pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for m in matches where m.numberOfRanges > 1 {
            let v = ns.substring(with: m.range(at: 1))
            if seen.insert(v).inserted { result.append(v) }
        }
        return result
    }

    private static func expandResources(_ paths: [String]) -> [String] {
        let fm = FileManager.default
        var files: [String] = []
        for path in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                files.append(path)
                continue
            }
            // 资源目录：内容平铺拷入 .app（跳过源码/DerivedData）
            if let en = fm.enumerator(atPath: path) {
                for case let rel as String in en {
                    let full = (path as NSString).appendingPathComponent(rel)
                    var d: ObjCBool = false
                    if fm.fileExists(atPath: full, isDirectory: &d), !d.boolValue { files.append(full) }
                }
            }
        }
        return files
    }

    private static func performBuild(args: [String], cwd: String) async -> String {
        var spec = parseSpec(args: args, cwd: cwd)
        let sdk = await ensureSDK()
        guard !sdk.isEmpty else {
            return L10n.pick(zh: "xcodebuild: 无法准备 iOS 27.0 SDK（bundle 中缺少 ios27-sdk.zip 或解压失败）", en: "xcodebuild: unable to prepare the iOS 27.0 SDK (ios27-sdk.zip missing from the bundle or extraction failed)")
        }
        var log: [String] = []
        if spec.verbose { log.append("==> iOS 27.0 SDK: \(sdk)") }
        guard !spec.sources.isEmpty || !spec.swiftSources.isEmpty else {
            return L10n.pick(zh: "xcodebuild: 没有找到可编译的 Swift / C / Objective-C / Objective-C++ 源文件。", en: "xcodebuild: no compilable Swift / C / Objective-C / Objective-C++ source files found.")
        }
        if !spec.swiftSources.isEmpty {
            if spec.verbose { log.append("==> Swift 6.4.2 on-device compiler: \(spec.swiftSources.count) 个 Swift 源文件") }
            if !OnDeviceSwift.isAvailable {
                return L10n.pick(zh: "xcodebuild: 无法初始化端侧 Swift 编译器：\(OnDeviceSwift.lastLoadError ?? "未知错误")", en: "xcodebuild: unable to initialize the on-device Swift compiler: \(OnDeviceSwift.lastLoadError ?? "unknown error")")
            }
        }
        let configuration = spec.configuration
        let productsDir = spec.derivedData + "/Build/Products/\(configuration)-iphoneos"
        let intermediates = spec.derivedData + "/Build/Intermediates.noindex/\(spec.productName).build/\(configuration)-iphoneos"
        let appPath = (productsDir as NSString).appendingPathComponent(spec.productName + ".app")
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: intermediates, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: appPath, withIntermediateDirectories: true)
        } catch {
            return L10n.pick(zh: "xcodebuild: 无法创建构建目录：\(error.localizedDescription)", en: "xcodebuild: unable to create build directory: \(error.localizedDescription)")
        }
        // 1) 编译每个源文件
        var objects: [String] = []
        let moduleCache = intermediates + "/ModuleCache"
        try? fm.createDirectory(atPath: moduleCache, withIntermediateDirectories: true)
        for (index, source) in spec.sources.enumerated() {
            let ext = (source as NSString).pathExtension.lowercased()
            let base = (source as NSString).lastPathComponent
            let obj = (intermediates as NSString).appendingPathComponent("\(index)-\(base).o")
            let compiler: String
            switch ext {
            case "mm", "cpp", "cc", "cxx": compiler = "clang++"
            default: compiler = "clang"
            }
            // 使用传统头文件搜索（不启用 Clang modules）：a-Shell 内置 clang 22 与 iOS 27 SDK
            // 的 modulemap 特性标记不兼容，纯 C/ObjC 编译无需 modules 且更稳定更快。
            var parts = [compiler,
                         "-target", "arm64-apple-ios\(spec.deploymentTarget)",
                         "-isysroot", sdk,
                         "-O0", "-g0",
                         "-DDEBUG=1"]
            if ext == "m" || ext == "mm" { parts.append("-fobjc-arc") }
            if ext == "cpp" || ext == "cc" || ext == "cxx" || ext == "mm" { parts.append("-std=gnu++17") }
            parts.append("-I\(spec.projectDir)")
            for dir in spec.includeDirs { parts.append("-I\(dir)") }
            parts.append(contentsOf: ["-c", source, "-o", obj])
            let result = await runCommand(parts.map(quote).joined(separator: " "), cwd: spec.projectDir, timeout: 180)
            if !result.ok {
                let detail = result.output.isEmpty ? "status \(result.status)" : result.output
                return L10n.pick(zh: "xcodebuild: 编译失败 \(source)\n\(detail)", en: "xcodebuild: compilation failed \(source)\n\(detail)")
            }
            if !result.output.isEmpty && spec.verbose { log.append(result.output) }
            objects.append(obj)
        }
        // 1b) Swift 6.4.2：整模块前端编译（进程内 swift-frontend）
        if !spec.swiftSources.isEmpty {
            let swiftObj = (intermediates as NSString).appendingPathComponent("Swift.o")
            let swiftCache = intermediates + "/SwiftModuleCache"
            let swiftResult = await OnDeviceSwift.compileModule(
                sources: spec.swiftSources,
                moduleName: spec.productName,
                sdk: sdk,
                deploymentTarget: spec.deploymentTarget,
                outputObject: swiftObj,
                moduleCache: swiftCache,
                importPaths: [spec.projectDir] + spec.includeDirs,
                verbose: spec.verbose)
            if let cmd = swiftResult.2, spec.verbose { log.append(cmd) }
            if !swiftResult.0 {
                let detail = swiftResult.1.isEmpty ? L10n.pick(zh: "swift-frontend 失败", en: "swift-frontend failed") : swiftResult.1
                return L10n.pick(zh: "xcodebuild: 编译失败 Swift\n\(detail)", en: "xcodebuild: Swift compilation failed\n\(detail)")
            }
            if !swiftResult.1.isEmpty && spec.verbose { log.append(swiftResult.1) }
            objects.append(swiftObj)
        }
        // 2) 生成/拷贝 Info.plist
        let appInfo = (appPath as NSString).appendingPathComponent("Info.plist")
        if let infoSource = spec.infoPlist, fm.fileExists(atPath: infoSource) {
            try? fm.removeItem(atPath: appInfo)
            try? fm.copyItem(atPath: infoSource, toPath: appInfo)
        } else {
            let plist: [String: Any] = [
                "CFBundleDevelopmentRegion": "en",
                "CFBundleExecutable": spec.productName,
                "CFBundleIdentifier": spec.bundleID,
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": spec.productName,
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "MinimumOSVersion": spec.deploymentTarget,
                "LSRequiresIPHONEOperatingSystem": true,
                "UIDeviceFamily": [1],
                "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
                "UILaunchScreen": [String: Any](),
                "CFBundleSupportedPlatforms": ["iPhoneOS"]
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: URL(fileURLWithPath: appInfo))
            }
        }
        // 3) 拷贝资源
        for resource in expandResources(spec.resources) {
            let name = (resource as NSString).lastPathComponent
            if name == "Info.plist" { continue }
            let dest = (appPath as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: dest) { try? fm.removeItem(atPath: dest) }
            try? fm.copyItem(atPath: resource, toPath: dest)
        }
        // 4) 链接
        let executable = (appPath as NSString).appendingPathComponent(spec.productName)
        if !spec.swiftSources.isEmpty {
            let linkArgs = OnDeviceSwift.makeLinkArgs(
                objects: objects,
                output: executable,
                sdk: sdk,
                deploymentTarget: spec.deploymentTarget,
                frameworks: spec.frameworks.sorted(),
                frameworkDirs: [],
                libraryDirs: [],
                libraries: [],
                extraLinker: [],
                bundleStyle: true)
            if spec.verbose {
                log.append("ld64.lld(Swift) " + linkArgs.map(quote).joined(separator: " "))
            }
            let linkResult = await OnDeviceSwift.runLink(args: linkArgs, tag: "xcodebuild-link")
            if linkResult.0 != 0 || !fm.fileExists(atPath: executable) {
                let detail = linkResult.1.isEmpty ? "status \(linkResult.0)" : linkResult.1
                return L10n.pick(zh: "xcodebuild: 链接失败\n\(detail)", en: "xcodebuild: link failed\n\(detail)")
            }
            if spec.verbose && !linkResult.1.isEmpty { log.append(linkResult.1) }
        } else {
            var link: [String] = ["ld64.lld",
                                  "-arch", "arm64",
                                  "-platform_version", "ios", spec.deploymentTarget, sdkVersion,
                                  "-syslibroot", sdk,
                                  "-o", executable]
            link.append(contentsOf: objects)
            link.append(contentsOf: ["-L\(sdk)/usr/lib", "-L\(sdk)/usr/lib/swift", "-F\(sdk)/System/Library/Frameworks"])
            for fw in spec.frameworks.sorted() {
                link.append(contentsOf: ["-framework", fw])
            }
            link.append(contentsOf: ["-lSystem", "-adhoc_codesign"])
            let linkResult = await runCommand(link.map(quote).joined(separator: " "), cwd: spec.projectDir, timeout: 180)
            if !linkResult.ok || !fm.fileExists(atPath: executable) {
                let detail = linkResult.output.isEmpty ? "status \(linkResult.status)" : linkResult.output
                return "xcodebuild: 链接失败\n\(detail)"
            }
            if spec.verbose {
                for line in linkResult.output.split(separator: "\n") {
                    if line.contains("warning:") || line.contains("error:") { log.append(String(line)) }
                }
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        // 5) 签名
        var options = IOSSigner.SignOptions(identifier: spec.bundleID)
        if let entPath = spec.entitlements, let data = fm.contents(atPath: entPath) {
            options.entitlements = IOSSigner.normalizeEntitlements(data)
        }
        options.preserveEntitlements = options.entitlements == nil
        do {
            let signed = try IOSSigner.signAppBundle(at: appPath, options: options)
            if spec.verbose { log.append(signed) }
        } catch {
            log.append(L10n.pick(zh: "warning: ad-hoc 签名失败：\(error.localizedDescription)", en: "warning: ad-hoc signing failed: \(error.localizedDescription)"))
        }
        // 可选 archive 输出
        if args.contains("archive") || args.contains("-archivePath") || args.contains("-exportArchive") {
            log.append("Archive: \(appPath)")
        }
        log.append("")
        log.append("** BUILD SUCCEEDED **")
        log.append("Product: \(appPath)")
        log.append("Executable: \(executable) (\(((try? fm.attributesOfItem(atPath: executable))?[.size] as? NSNumber)?.intValue ?? 0) bytes, arm64, ad-hoc signed)")
        log.append("Bundle ID: \(spec.bundleID) · MinimumOS \(spec.deploymentTarget) · SDK iOS \(sdkVersion)")
        return log.joined(separator: "\n")
    }

    static var xcrunHelp: String {
        L10n.pick(
            zh: """
            xcrun version 70 (Terminal_Jailed on-device toolchain)
            用法：xcrun [-sdk iphoneos] <tool> [args...] | xcrun --show-sdk-path | xcrun --find <tool> | xcrun --version
              xcrun xcodebuild ...                 本机 iOS 构建链（clang + iOS 27.0 SDK + ld64.lld + codesign）
              xcrun clang/clang++/swiftc/swift ...
              xcrun codesign/ldid/zsign ...
              xcrun --show-sdk-path                输出已解压的 iPhoneOS27.0.sdk 路径
              xcrun devicectl ...                  本机配对/回环 VPN 的 Xcode devicectl 风格调试命令
            """,
            en: """
            xcrun version 70 (Terminal_Jailed on-device toolchain)
            Usage: xcrun [-sdk iphoneos] <tool> [args...] | xcrun --show-sdk-path | xcrun --find <tool> | xcrun --version
              xcrun xcodebuild ...                 on-device iOS build chain (clang + iOS 27.0 SDK + ld64.lld + codesign)
              xcrun clang/clang++/swiftc/swift ...
              xcrun codesign/ldid/zsign ...
              xcrun --show-sdk-path                print the path of the extracted iPhoneOS27.0.sdk
              xcrun devicectl ...                  Xcode devicectl-style debugging commands for on-device pairing/loopback VPN
            """)
    }

    static var xcodeSelectHelp: String {
        L10n.pick(
            zh: """
            用法：xcode-select --print-path | --version
            说明：Terminal_Jailed 端侧工具链路径为 Library/Application Support/Terminal_Jailed/Toolchain（含 iPhoneOS27.0.sdk）。
            """,
            en: """
            Usage: xcode-select --print-path | --version
            Note: the Terminal_Jailed on-device toolchain path is Library/Application Support/Terminal_Jailed/Toolchain (with iPhoneOS27.0.sdk).
            """)
    }

    static var xcodebuildHelp: String {
        L10n.pick(
            zh: """
            用法：xcodebuild [-project X.xcodeproj] [-scheme NAME] [-configuration Debug|Release] [-sdk iphoneos]
                            [-derivedDataPath path] [-quiet] build | clean | archive
                  xcodebuild -version | -showsdks | -list | -showBuildSettings
            端侧支持：
              • Swift 6.4.2 真实编译器（进程内 swift-frontend + ld64.lld，支持 SwiftUI / Foundation / UIKit / 宏）
              • C / Objective-C / Objective-C++ 源文件自动发现与编译（clang 22，目标 arm64-apple-ios27.0）
              • 内嵌 iPhoneOS 27.0 SDK（自动解压到 Application Support，含完整 Swift .swiftinterface/.swiftdoc 与 .tbd）
              • 内嵌 ResourceDir（clang 内置头、libclang_rt.ios.a）与 Apple 宏插件（Observation / SwiftUI / Foundation 等）
              • ld64.lld 链接、Foundation/UIKit/SwiftUI 自动框架与 Swift 运行时 autolink
              • 生成/拷贝 Info.plist、资源拷贝、.app bundle、ad-hoc 签名（codesign -s - 等价）
              • 支持 iosbuild.json（name/bundleID/sources/resources/frameworks/infoPlist/entitlements）与 project.pbxproj 常见字段
            限制：
              • actool/ibtool/Storyboard/Asset Catalog 编译器未内置（请用代码创建 UI 或预先准备资源）
              • 端侧仅支持 arm64-apple-ios 物理设备目标；不支持模拟器切片与交互式 LLDB 调试会话
            """,
            en: """
            Usage: xcodebuild [-project X.xcodeproj] [-scheme NAME] [-configuration Debug|Release] [-sdk iphoneos]
                            [-derivedDataPath path] [-quiet] build | clean | archive
                  xcodebuild -version | -showsdks | -list | -showBuildSettings
            On-device support:
              • Real Swift 6.4.2 compiler (in-process swift-frontend + ld64.lld; supports SwiftUI / Foundation / UIKit / macros)
              • Automatic discovery and compilation of C / Objective-C / Objective-C++ sources (clang 22, target arm64-apple-ios27.0)
              • Embedded iPhoneOS 27.0 SDK (auto-extracted to Application Support, with full Swift .swiftinterface/.swiftdoc and .tbd files)
              • Embedded ResourceDir (clang built-in headers, libclang_rt.ios.a) and Apple macro plugins (Observation / SwiftUI / Foundation, etc.)
              • ld64.lld linking, automatic Foundation/UIKit/SwiftUI frameworks and Swift runtime autolink
              • Generates/copies Info.plist, copies resources, produces the .app bundle, ad-hoc signing (equivalent to codesign -s -)
              • Supports iosbuild.json (name/bundleID/sources/resources/frameworks/infoPlist/entitlements) and common project.pbxproj fields
            Limitations:
              • actool/ibtool/Storyboard/Asset Catalog compilers are not built in (create UI in code or prepare resources in advance)
              • Only arm64-apple-ios physical device targets are supported; simulator slices and interactive LLDB debugging sessions are not supported
            """)
    }
}
