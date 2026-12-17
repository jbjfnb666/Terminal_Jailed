import Foundation
import ObjectiveC

/// 跟随系统语言：简体/繁体中文统一显示简体中文，其他语言统一显示英文。
///
/// 静态 SwiftUI 文案（Text、Button、navigationTitle 等）由 SwiftUI 通过
/// Bundle.localizedString 查找 en.lproj / zh-Hans.lproj / zh-Hant.lproj；
/// `install()` 在英文环境下对这次查找做一次兜底，把没有静态条目的动态
/// 插值文案按“最长短语优先”翻译，因此 `Text("已发现 \(n) 个模型")` 也能
/// 正常显示英文。动态字符串变量（状态、banner、错误等）直接调用 `t()`。
enum L10n {
    /// QA 用：`--lang en` 可在中文系统上强制英文界面；正常启动不生效。
    private static let overrideLanguage: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--lang"), index + 1 < args.count else { return nil }
        let value = args[index + 1].lowercased()
        if value.hasPrefix("zh") { return "zh-Hans" }
        return value.isEmpty ? nil : "en"
    }()

    static let languageCode = overrideLanguage
        ?? Bundle.main.preferredLocalizations.first
        ?? Locale.preferredLanguages.first ?? "en"
    static let isChinese = languageCode.lowercased().hasPrefix("zh")
    static let isEnglish = !isChinese

    private static var installed = false

    private static let englishBundle: Bundle? = {
        guard let path = Bundle.main.path(forResource: "en", ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }()

    private static let englishTable: [String: String] = {
        guard let path = englishBundle?.path(forResource: "Localizable", ofType: "strings"),
              let dict = NSDictionary(contentsOfFile: path) as? [String: String] else {
            return [:]
        }
        return dict
    }()

    /// 所有含中文的英文条目，按长度降序。既包含完整文案，也包含从插值
    /// 文案中拆出的片段；替换时先长后短，避免短词破坏长词。
    private static let phrases: [(String, String)] = englishTable
        .filter {
            let trimmed = $0.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasBoundary = trimmed != $0.key
            return $0.key.containsChinese && !$0.value.isEmpty && $0.key != $0.value
                && (trimmed.count >= 3 || hasBoundary)
        }
        .map { ($0.key, $0.value) }
        .sorted { $0.0.count > $1.0.count }

    /// 一次性把 Bundle.localizedString 接到英文兜底上。
    static func install() {
        guard !installed else { return }
        installed = true
        // 供 ObjC 终端/SFTP/SSH 帮助文本判断当前界面语言（跟随系统或 --lang 覆盖）。
        setenv("TERMINAL_JAILED_UI_LANG", languageCode, 1)
        let original = #selector(Bundle.localizedString(forKey:value:table:))
        let replacement = #selector(Bundle.peak_l10n_localizedString(forKey:value:table:))
        guard let a = class_getInstanceMethod(Bundle.self, original),
              let b = class_getInstanceMethod(Bundle.self, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    /// 终端命令 help / usage 的双语选择：跟随应用语言，英文环境输出完整英文版本。
    static func pick(zh: String, en: String) -> String {
        isEnglish ? en : zh
    }

    static func t(_ key: String) -> String {
        guard isEnglish, !key.isEmpty else { return key }
        if let exact = englishTable[key], !exact.isEmpty { return exact }
        guard key.containsChinese else { return key }

        var result = key
        // 常见“第 N 轮 / 第 N 步”结构，避免逐词翻译成 No. N rounds。
        result = result.replacingOccurrences(
            of: "第 ([0-9]+) 轮", with: "Round $1",
            options: .regularExpression)
        result = result.replacingOccurrences(
            of: "第 ([0-9]+) 步", with: "Step $1",
            options: .regularExpression)
        result = result.replacingOccurrences(
            of: "第 ([0-9]+) 次", with: "Try $1",
            options: .regularExpression)
        result = result.replacingOccurrences(
            of: "第 ([0-9]+) / ([0-9]+) 页", with: "Page $1 / $2",
            options: .regularExpression)
        result = result.replacingOccurrences(
            of: "结果 ([0-9]+) ·", with: "Result $1 ·",
            options: .regularExpression)
        for (source, target) in phrases where result.contains(source) {
            result = result.replacingOccurrences(of: source, with: target)
        }
        return polish(result, original: key)
    }

    static func format(_ key: String, _ args: CVarArg...) -> String {
        String(format: t(key), locale: Locale(identifier: "en_US"), arguments: args)
    }

    private static func polish(_ text: String, original: String) -> String {
        var out = text
        // 中文全角标点转英文，但保留换行与缩进。
        let punctuation: [(String, String)] = [
            ("（", " ("), ("）", ")"),
            ("，", ", "), ("。", "."), ("：", ": "),
            ("；", "; "), ("！", "!"), ("？", "?")
        ]
        for (source, target) in punctuation {
            out = out.replacingOccurrences(of: source, with: target)
        }
        // 折叠标点替换产生的重复空格（不碰行首缩进）。
        while out.contains("  ") {
            out = out.replacingOccurrences(of: "  ", with: " ")
        }
        // 以中文开头的句子，英文首字母大写。
        if let first = original.first, first.isChineseScalar,
           let translatedFirst = out.first, translatedFirst.isLowercase {
            out = String(out.prefix(1)).uppercased() + String(out.dropFirst())
        }
        return out
    }
}

extension Bundle {
    /// 与系统实现交换；英文环境下把查找结果再做一次动态短语翻译。
    @objc func peak_l10n_localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        let result = peak_l10n_localizedString(forKey: key, value: value, table: tableName)
        guard L10n.isEnglish, self === Bundle.main, !result.isEmpty else { return result }
        return L10n.t(result)
    }
}

private extension Character {
    var isChineseScalar: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        return (0x4E00...0x9FFF).contains(scalar.value)
    }
}

extension String {
    var containsChinese: Bool {
        unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    /// 动态 UI 字符串的本地化快捷方式。
    var loc: String { L10n.t(self) }
}
