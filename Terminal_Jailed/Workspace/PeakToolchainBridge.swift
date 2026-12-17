import Foundation

/// C -> Swift 端侧工具链桥：
/// - SSH / a-Shell dash 脚本内调用 xcodebuild、xcrun、codesign、ldid、zsign、bash、zsh、swiftc 等
/// - TerminalSession 原生路径直接调用同一套实现
@_cdecl("TerminalJailedSystemCommandC")
public func TerminalJailedSystemCommandC(_ line: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    let raw = String(cString: line)
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let first = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)?.lowercased() ?? ""
    if first == "helpall" { return strdup(PeakCommandPaths.helpAllText()) }
    if let out = NativeSystemCommands.run(line: raw) { return strdup(out) }
    return nil
}

@_cdecl("PeakCommandDirsTextC")
public func PeakCommandDirsTextC() -> UnsafeMutablePointer<CChar>? {
    let text = PeakCommandPaths.describeDirectories()
    return strdup(text)
}

@_cdecl("PeakToolchainRunArgv")
public func PeakToolchainRunArgv(_ argc: Int32,
                                 _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                                 _ cwd: UnsafePointer<CChar>,
                                 _ outStatus: UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<CChar>? {
    var args: [String] = []
    if let argv {
        for index in 0..<Int(argc) {
            if let pointer = argv[index] {
                args.append(String(cString: pointer))
            }
        }
    }
    let directory = String(cString: cwd)
    let result = runOnMain(args: args, cwd: directory)
    outStatus.pointee = result.1
    return strdup(result.0)
}

@_cdecl("PeakToolchainRunLine")
public func PeakToolchainRunLine(_ line: UnsafePointer<CChar>,
                                 _ cwd: UnsafePointer<CChar>,
                                 _ outStatus: UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<CChar>? {
    let raw = String(cString: line)
    let directory = String(cString: cwd)
    let tokens = tokenizeCommandLine(raw)
    guard !tokens.isEmpty else {
        outStatus.pointee = 0
        return strdup("")
    }
    let result = runOnMain(args: tokens, cwd: directory)
    outStatus.pointee = result.1
    return strdup(result.0)
}

private func runOnMain(args: [String], cwd: String) -> (String, Int32) {
    let semaphore = DispatchSemaphore(value: 0)
    var output = ""
    var status: Int32 = 0
    PeakIOSRuntimeToolchainEnter()
    Task { @MainActor in
        let result = await PeakToolchainCLI.run(args: args, cwd: cwd)
        output = result.0
        status = result.1
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 290) == .timedOut {
        output = "toolchain: command timed out"
        status = 124
    }
    PeakIOSRuntimeToolchainExit()
    return (output, status)
}

@MainActor
enum PeakToolchainCLI {
    static func run(args: [String], cwd: String) async -> (String, Int32) {
        guard let first = args.first, !first.isEmpty else {
            return ("Terminal_Jailed toolchain: missing command", 2)
        }
        let name = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        let rest = Array(args.dropFirst())
        let joined = rest.joined(separator: " ")
        let lower = joined.lowercased()
        switch name {
        case "xcodebuild":
            let out = await IOSBuildChain.xcodebuild(args: rest, cwd: cwd)
            return (out, heuristicStatus(out))
        case "xcrun":
            let out = await IOSBuildChain.xcrun(args: rest, cwd: cwd, timeout: 280)
            return (out, heuristicStatus(out))
        case "xcode-select":
            return (IOSBuildChain.xcodeSelectCommand(args: rest), 0)
        case "codesign", "ldid", "zsign":
            let out = await IOSSigner.command(name: name, args: rest, cwd: cwd)
            return (out, heuristicStatus(out))
        case "bash", "zsh":
            let out = await DeveloperTools.runCompatShell(shell: name, args: rest, cwd: cwd, workspace: nil, timeout: 280)
            return (out, exitStatusForShellOutput(out))
        case "swift", "swiftc":
            return await IOSBuildChain.swiftCommandWithStatus(name: name, args: rest, cwd: cwd)
        case "actool":
            return ("actool: 未内置 Asset Catalog 编译器；请使用代码或预先准备图标，或在 Mac 上运行完整 Xcode。", 1)
        case "clang", "clang++", "cc", "c++":
            if rest.first == "--ios-sdk" || lower.contains("arm64-apple-ios") || lower.contains("iphoneos") {
                let out = await IOSBuildChain.clangCommand(name: name, args: rest, cwd: cwd, forceIOS: true)
                return (out, heuristicStatus(out))
            }
            let line = ([name] + rest).map { quote($0) }.joined(separator: " ")
            let out = await AShellBridge.shared.run(line, cwd: cwd, timeout: 280)
            return (out, exitStatusForShellOutput(out))
        case "ld", "ld64.lld", "ld.lld", "wasm-ld", "ar", "llvm-ar":
            let line = ([name] + rest).map { quote($0) }.joined(separator: " ")
            let out = await AShellBridge.shared.run(line, cwd: cwd, timeout: 280)
            return (out, exitStatusForShellOutput(out))
        default:
            let line = args.map { quote($0) }.joined(separator: " ")
            let out = await AShellBridge.shared.run(line, cwd: cwd, timeout: 120)
            return (out, exitStatusForShellOutput(out))
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func heuristicStatus(_ out: String) -> Int32 {
        let lower = out.lowercased()
        if lower.hasPrefix("xcodebuild: 编译失败") || lower.hasPrefix("xcodebuild: 链接失败") || lower.contains("错误：") ||
            lower.contains(": error:") || lower.contains("could not") || lower.hasPrefix("codesign: ") && lower.contains("失败") ||
            lower.hasPrefix("ldid: ") && (lower.contains("no such file") || lower.contains("不是") || lower.contains("失败")) ||
            lower.hasPrefix("zsign: ") && lower.contains("失败") ||
            lower.contains("无法解压") || lower.contains("timed out") {
            return 1
        }
        return 0
    }

    private static func exitStatusForShellOutput(_ out: String) -> Int32 {
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        if trimmed.hasPrefix("a-Shell 运行时未嵌入") || trimmed.hasPrefix("cwd 无效") || trimmed.contains("无法启动") || trimmed.contains("命令返回状态") {
            return 1
        }
        return 0
    }
}

private func tokenizeCommandLine(_ line: String) -> [String] {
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
        if char == " " || char == "\t" || char == "\n" {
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
