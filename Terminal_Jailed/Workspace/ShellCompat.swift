import Foundation

/// bash / zsh 兼容层：把常见 bash/zsh 语法翻译为 a-Shell POSIX dash 可执行的形式，
/// 在保持 dash 完整 POSIX 管线/重定向/通配符/变量能力的同时尽量兼容 bash/zsh 脚本。
enum ShellCompat {
    static func versionLine(for shell: String) -> String {
        if shell == "zsh" {
            return L10n.pick(
                zh: "zsh 5.9 (aarch64-apple-ios)\nTerminal_Jailed zsh-compat: zsh/bash 语法兼容层运行在 a-Shell POSIX dash 之上",
                en: "zsh 5.9 (aarch64-apple-ios)\nTerminal_Jailed zsh-compat: zsh/bash syntax compatibility layer running on a-Shell POSIX dash")
        }
        return L10n.pick(
            zh: "GNU bash, version 5.2.0(1)-release (aarch64-apple-ios)\nTerminal_Jailed bash-compat: bash 语法兼容层运行在 a-Shell POSIX dash 之上",
            en: "GNU bash, version 5.2.0(1)-release (aarch64-apple-ios)\nTerminal_Jailed bash-compat: bash syntax compatibility layer running on a-Shell POSIX dash")
    }

    static func helpText(for shell: String) -> String {
        L10n.pick(
            zh: """
            用法：\(shell) [-eux] [-c <命令> [参数...]] [脚本 [参数...]]
              -c <命令>    执行命令字符串（自动翻译常见 bash/zsh 语法为 POSIX dash）
              -e/-u/-x     对应 set -e / set -u / set -x
              --version    显示版本
            支持：source、function、[[ ]]、$(< file)、set -o pipefail 忽略、declare/typeset 常见写法、
                  shopt/setopt/complete 等 bash/zsh 专有命令降级为空操作；脚本会导出 BASH_VERSION / ZSH_VERSION。
            说明：GNU bash/zsh 原生二进制未随 a-Shell 提供；不支持 bash 数组/关联数组、extglob、进程替换等高级特性。
            """,
            en: """
            Usage: \(shell) [-eux] [-c <command> [args...]] [script [args...]]
              -c <command>  execute a command string (common bash/zsh syntax is translated to POSIX dash)
              -e/-u/-x      same as set -e / set -u / set -x
              --version     show version information
            Supported: source, function, [[ ]], $(< file), ignored set -o pipefail, common declare/typeset forms, and
              bash/zsh-only commands such as shopt/setopt/complete degrade to no-ops; scripts export BASH_VERSION / ZSH_VERSION.
            Notes: native GNU bash/zsh binaries are not bundled with a-Shell; bash arrays/associative arrays, extglob,
              process substitution and other advanced bash/zsh features are not supported.
            """)
    }

    /// 把脚本翻译为 dash 兼容脚本并注入兼容前导（仅用于 bash/zsh 入口）。
    static func translate(_ script: String, shell: String) -> String {
        var s = script.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")

        // [[ ... ]] -> [ ... ]（支持跨行，先处理简单比较）
        s = replace(s, pattern: #"\[\[([\s\S]*?)\]\]"#) { match, _ in
            let trimmed = match.count >= 4 ? String(match.dropFirst(2).dropLast(2)) : match
            var expr = trimmed.replacingOccurrences(of: "==", with: "=")
            expr = replace(expr, pattern: #"-v\s+([A-Za-z_][A-Za-z0-9_]*)"#) { m, _ in
                if let r = try? NSRegularExpression(pattern: #"-v\s+([A-Za-z_][A-Za-z0-9_]*)"#),
                   let hit = r.firstMatch(in: m, range: NSRange(m.startIndex..., in: m)),
                   hit.numberOfRanges > 1, let range = Range(hit.range(at: 1), in: m) {
                    return "-n \"${\(m[range])+x}\""
                }
                return m
            }
            return "[ " + expr.trimmingCharacters(in: .whitespacesAndNewlines) + " ]"
        }

        // function name {  /  function name() {  ->  name() {
        s = replace(s, pattern: #"(?m)(^|[ \t]*)function[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*(\(\s*\))?[ \t]*\{"#, template: "$1$2() {")

        // source file -> . file
        s = replace(s, pattern: #"(?m)(^|[;&|][ \t]*|\n[ \t]*)source[ \t]+"#, template: "$1. ")

        // $(< file) -> $(cat file)
        s = replace(s, pattern: #"\$\(<[ \t]*"#, template: "$(cat ")

        // set -o pipefail / set -euo pipefail（dash 不支持 pipefail，降级忽略）
        s = replace(s, pattern: #"\bset[ \t]+-o[ \t]+pipefail\b"#, template: ":")
        s = replace(s, pattern: #"\bset[ \t]+-([A-Za-z]+)o[ \t]+pipefail\b"#, template: "set -$1")
        s = replace(s, pattern: #"(?m)^[ \t]*(setopt|shopt)\b[^\n]*$"#, template: ":")

        // declare/typeset 常见写法
        s = replace(s, pattern: #"(?m)\b(declare|typeset)[ \t]+-x[ \t]+"#, template: "export ")
        s = replace(s, pattern: #"(?m)\b(declare|typeset)[ \t]+-r[ \t]+"#, template: "readonly ")
        s = replace(s, pattern: #"(?m)\b(declare|typeset)[ \t]+([A-Za-z_][A-Za-z0-9_]*=)"#, template: "export $2")
        s = replace(s, pattern: #"(?m)\b(declare|typeset)[ \t]+-[a-zA-Z]+[ \t]+"#, template: "")

        // bash `(( expr ))` 独立算术命令 -> `: $(( expr ))`（避免误匹配 $(( ))
        s = replace(s, pattern: #"(?m)(^|[;&|][ \t]*)\(\(([^()\n]+)\)\)"#, template: "$1: $(( $2 ))")

        let prelude = """
        shopt() { return 0; }
        setopt() { return 0; }
        complete() { return 0; }
        compgen() { return 1; }
        disown() { return 0; }
        enable() { return 0; }
        bind() { return 0; }
        autoload() { return 0; }
        declare() { return 0; }
        typeset() { return 0; }
        """
        let versionVar = shell == "zsh" ? "ZSH_VERSION" : "BASH_VERSION"
        let versionValue = shell == "zsh" ? "5.9-terminal_jailed" : "5.2.0(1)-terminal_jailed"
        return "\(prelude)\n\(versionVar)='\(versionValue)'; export \(versionVar)\n" + s + "\n"
    }

    // MARK: - Regex helpers

    private static func replace(_ source: String,
                                pattern: String,
                                options: NSRegularExpression.Options = [],
                                template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return source }
        let range = NSRange(source.startIndex..., in: source)
        return regex.stringByReplacingMatches(in: source, options: [], range: range, withTemplate: template)
    }

    private static func regexReplacement(_ source: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let range = NSRange(source.startIndex..., in: source)
        return regex.stringByReplacingMatches(in: source, options: [], range: range, withTemplate: template)
    }

    private static func replace(_ source: String,
                                pattern: String,
                                options: NSRegularExpression.Options = [],
                                _ transform: (String, String) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return source }
        let ns = source as NSString
        let matches = regex.matches(in: source, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return source }
        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let whole = ns.substring(with: match.range)
            let group1 = match.numberOfRanges > 1 ? ns.substring(with: match.range(at: 1)) : ""
            output += transform(whole, group1)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { output += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)) }
        return output
    }
}
