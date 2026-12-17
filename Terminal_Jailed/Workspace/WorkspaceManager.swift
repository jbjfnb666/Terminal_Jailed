import Foundation
import Observation
import UIKit

enum WorkspaceTier: Int, Codable, CaseIterable, Identifiable {
    case appReadOnly = 0
    case appReadWrite = 1
    case escapeReadOnly = 2
    case escapeFull = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .appReadOnly: return L10n.t("沙盒只读")
        case .appReadWrite: return L10n.t("沙盒读写")
        case .escapeReadOnly: return L10n.t("沙盒逃逸只读")
        case .escapeFull: return L10n.t("沙盒逃逸完整")
        }
    }

    var chatTitle: String {
        switch self {
        case .appReadOnly: return L10n.t("root 只读")
        case .appReadWrite: return L10n.t("root 读写")
        case .escapeReadOnly: return L10n.t("逃逸只读")
        case .escapeFull: return L10n.t("逃逸完整")
        }
    }

    var subtitle: String {
        switch self {
        case .appReadOnly: return L10n.t("只能读取 root 与 App 沙盒（Documents、Library、tmp），不能修改。")
        case .appReadWrite: return L10n.t("在 root 与 App 沙盒内任意创建、修改、删除。")
        case .escapeReadOnly: return L10n.t("通过热狗 / worse_query 读取漏洞支持的目录，不写盘。")
        case .escapeFull: return L10n.t("可读写漏洞支持的目录；操作会真实落盘，请谨慎。")
        }
    }

    var icon: String {
        switch self {
        case .appReadOnly: return "lock.doc"
        case .appReadWrite: return "folder.badge.gearshape"
        case .escapeReadOnly: return "eye"
        case .escapeFull: return "exclamationmark.shield"
        }
    }

    var warning: String {
        if L10n.isEnglish {
            return "\(title) uses public iOS sandbox exploits to access data outside the App container. Use it only on your own device; other Apps' data may be read or modified."
        }
        return "\(title) 会利用公开的 iOS 沙盒漏洞访问 App 容器外的数据。只在你自己的设备上使用；其他 App 的数据可能被读取或修改。"
    }

    var canWrite: Bool {
        self == .appReadWrite || self == .escapeFull
    }

    var isEscape: Bool {
        rawValue >= 2
    }
}

enum WorkspaceEngine: String, Codable {
    case app
    case hotd0g
    case worseQuery

    var label: String {
        switch self {
        case .app: return L10n.t("App")
        case .hotd0g: return L10n.t("Hotd0g")
        case .worseQuery: return L10n.t("worse_query")
        }
    }
}

struct WorkspaceRoot: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let engine: WorkspaceEngine
    var readOnly: Bool
}

struct WorkspaceEntry: Identifiable, Hashable {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modified: Date?

    var id: String { path }

    var sizeText: String {
        isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

enum WorkspaceError: LocalizedError {
    case outsideRoots
    case readOnly
    case grantFailed(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .outsideRoots:
            return L10n.pick(zh: "路径不在当前权限档位允许的根目录内", en: "Path is outside the roots allowed by the current access tier")
        case .readOnly:
            return L10n.pick(zh: "当前档位只读，写入被拒绝", en: "Current tier is read-only; write denied")
        case .grantFailed(let detail):
            return L10n.pick(zh: "沙盒扩展申请失败：\(detail)", en: "Sandbox extension request failed: \(detail)")
        case .io(let detail):
            return L10n.pick(zh: "文件操作失败：\(detail)", en: "File operation failed: \(detail)")
        }
    }
}

@MainActor
@Observable
final class WorkspaceManager {
    static let groupID = "group.com.cert.account.t260930000125.01"
    private static let groupIDs = [
        groupID,
        "group.com.cert.account.t260930000125.04",
        "group.com.cert.account.t260930000125.02",
        "group.com.cert.account.t260930000125.05",
        "group.com.cert.account.t260930000125.03"
    ]
    private let tierKey = "terminal_jailed.workspace.tier"

    var tier: WorkspaceTier {
        didSet {
            UserDefaults.standard.set(tier.rawValue, forKey: tierKey)
            audit("权限档位 → \(tier.title)")
            prepareRoots()
        }
    }

    private(set) var roots: [WorkspaceRoot] = []
    private(set) var auditLines: [String] = []
    private(set) var customWorkspacePath: String?
    private var customWorkspaceURL: URL?
    var selectedRootID: String?
    var hotd0gStatus = L10n.pick(zh: "未连接", en: "Not connected")
    var worseQueryStatus = L10n.pick(zh: "未测试", en: "Not tested")
    var lastError: String?

    private var hotd0gConnected = false
    private var hotd0gTried = false
    private var hotd0gGranted = Set<String>()
    private var hotd0gWriteable = Set<String>()
    private var worseHandles: [String: Int64] = [:]
    /// 按实际路径缓存 worse_query 句柄；SystemGroup 父目录不可授权，必须逐个授权子容器。
    private var worsePathHandles: [String: Int64] = [:]
    private var systemGroupAvailable = false
    private var systemGroupNames: [String]?
    private var systemGroupScanTask: Task<Void, Never>?
    private var engineOverrides: [String: WorkspaceEngine] = [:]
    private var pathOverrides: [String: String] = [:]

    init() {
        if let raw = UserDefaults.standard.object(forKey: tierKey) as? Int,
           let saved = WorkspaceTier(rawValue: raw) {
            tier = saved
        } else {
            // Terminal_Jailed defaults to full sandbox escape access.
            tier = .escapeFull
        }
        createAppWorkspace()
        prepareRoots()
    }

    var appWorkspaceURL: URL {
        let url = ModelStore.documentsDirectory.appendingPathComponent("root", isDirectory: true)
        return url
    }

    var appWorkspacePath: String { appWorkspaceURL.path }

    /// App 本体目录（只读）。用于文件管理器跳转浏览与模型查看内置命令/资源。
    var appBundlePath: String { canonical(Bundle.main.bundlePath) }
    /// root 默认目录（也是微型环境根）。
    var commandLinksPath: String { PeakCommandPaths.commandLinkPath }

    func isAppSandboxPath(_ path: String) -> Bool {
        let home = canonical(NSHomeDirectory())
        let candidate = canonical(path)
        return candidate == home || candidate.hasPrefix(home + "/")
    }

    /// 选择默认目录：App 沙盒内 → 沙盒读写；沙盒外 → 逃逸完整。
    func configureForNewChat(url: URL?) {
        if let previous = customWorkspaceURL {
            previous.stopAccessingSecurityScopedResource()
        }
        customWorkspaceURL = nil
        customWorkspacePath = nil

        if let url {
            _ = url.startAccessingSecurityScopedResource()
            customWorkspaceURL = url
            customWorkspacePath = canonical(url.path)
        }

        if let path = customWorkspacePath {
            let inApp = isAppSandboxPath(path)
            setTier(inApp ? .appReadWrite : .escapeFull)
            if !inApp { prepareEscape() }
        } else {
            setTier(.appReadWrite)
        }

        prepareRoots()
        if let custom = roots.first(where: { $0.id == "custom" }) {
            selectedRootID = custom.id
        } else if let app = roots.first(where: { $0.id == "app" }) {
            selectedRootID = app.id
        }
        audit("默认目录 → \(customWorkspacePath ?? appWorkspacePath)")
    }

    private func makeCustomRoot() -> WorkspaceRoot? {
        guard let path = customWorkspacePath else { return nil }
        let engine: WorkspaceEngine
        if isAppSandboxPath(path) {
            engine = .app
        } else if path.hasPrefix("/private/var/mobile/") || path.hasPrefix("/var/mobile/") {
            engine = .hotd0g
        } else {
            engine = .worseQuery
        }
        return WorkspaceRoot(id: "custom",
                             name: L10n.pick(zh: "自定义目录", en: "Custom Directory"),
                             path: path,
                             engine: engine,
                             readOnly: !tier.canWrite)
    }

    var selectedRoot: WorkspaceRoot? {
        roots.first { $0.id == selectedRootID } ?? roots.first
    }

    var canWrite: Bool { tier.canWrite }

    // MARK: - Setup

    private func createAppWorkspace() {
        try? FileManager.default.createDirectory(at: appWorkspaceURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = appWorkspaceURL
        try? url.setResourceValues(values)
        // 在 root 中建立微型环境命令/依赖/漏洞目录快捷链接。
        PeakCommandPaths.ensureWorkspaceLinks()
    }

    func prepareRoots() {
        let sandboxReadOnly = !tier.canWrite
        if !tier.isEscape {
            let app = WorkspaceRoot(id: "app",
                                    name: "root",
                                    path: appWorkspacePath,
                                    engine: .app,
                                    readOnly: sandboxReadOnly)
            let sandbox = WorkspaceRoot(id: "app-sandbox",
                                        name: L10n.pick(zh: "App 沙盒", en: "App Sandbox"),
                                        path: NSHomeDirectory(),
                                        engine: .app,
                                        readOnly: sandboxReadOnly)
            let bundle = WorkspaceRoot(id: "app-bundle",
                                       name: L10n.pick(zh: "App 本体", en: "App Bundle"),
                                       path: appBundlePath,
                                       engine: .app,
                                       readOnly: true)
            var result: [WorkspaceRoot] = []
            if let custom = makeCustomRoot(), isAppSandboxPath(custom.path) {
                result.append(custom)
            }
            result.append(contentsOf: [app, bundle, sandbox])
            roots = result
            if let custom = roots.first(where: { $0.id == "custom" }) {
                selectedRootID = custom.id
            } else if selectedRootID == nil || !roots.contains(where: { $0.id == selectedRootID }) {
                selectedRootID = app.id
            }
            return
        }

        connectHotd0gIfNeeded()

        var result: [WorkspaceRoot] = []
        result.append(WorkspaceRoot(id: "app",
                                    name: "root",
                                    path: appWorkspacePath,
                                    engine: .app,
                                    readOnly: sandboxReadOnly))
        result.append(WorkspaceRoot(id: "app-bundle",
                                    name: L10n.pick(zh: "App 本体", en: "App Bundle"),
                                    path: appBundlePath,
                                    engine: .app,
                                    readOnly: true))
        result.append(WorkspaceRoot(id: "app-sandbox",
                                    name: L10n.pick(zh: "App 沙盒", en: "App Sandbox"),
                                    path: NSHomeDirectory(),
                                    engine: .app,
                                    readOnly: sandboxReadOnly))

        if let custom = makeCustomRoot() {
            result.insert(custom, at: 0)
        }

        if hotd0gConnected {
            let readOnly = tier == .escapeReadOnly
            let hotRoots: [(String, String)] = [
                ("hot-containers", "/private/var/mobile/Containers/Data"),
                ("hot-shared", "/private/var/mobile/Containers/Shared"),
                ("hot-media", "/private/var/mobile/Media"),
                ("hot-library", "/private/var/mobile/Library")
            ]
            for (id, path) in hotRoots {
                result.append(WorkspaceRoot(id: id,
                                            name: id == "hot-containers" ? L10n.pick(zh: "应用容器 · Hotd0g", en: "App Containers · Hotd0g") :
                                                  id == "hot-shared" ? L10n.pick(zh: "共享容器 · Hotd0g", en: "Shared Containers · Hotd0g") :
                                                  id == "hot-media" ? L10n.pick(zh: "媒体 · Hotd0g", en: "Media · Hotd0g") : "Library · Hotd0g",
                                            path: path,
                                            engine: .hotd0g,
                                            readOnly: readOnly))
            }
        } else {
            let readOnly = tier == .escapeReadOnly
            let fallback: [(String, String, String)] = [
                ("wq-apps", L10n.pick(zh: "应用容器 · worse_query 回退", en: "App Containers · worse_query fallback"), "/var/mobile/Containers/Data/Application"),
                ("wq-shared", L10n.pick(zh: "共享容器 · worse_query 回退", en: "Shared Containers · worse_query fallback"), "/var/mobile/Containers/Shared/AppGroup"),
                ("wq-media", L10n.pick(zh: "媒体 · worse_query 回退", en: "Media · worse_query fallback"), "/var/mobile/Media"),
                ("wq-library", L10n.pick(zh: "Library · worse_query 回退", en: "Library · worse_query fallback"), "/var/mobile/Library")
            ]
            for (id, name, path) in fallback {
                result.append(WorkspaceRoot(id: id, name: name, path: path, engine: .worseQuery, readOnly: readOnly))
            }
        }

        if worseHandles["wq-system"] != nil {
            result.append(WorkspaceRoot(id: "wq-system",
                                        name: L10n.pick(zh: "系统数据 · worse_query", en: "System Data · worse_query"),
                                        path: "/var/containers/Data/System",
                                        engine: .worseQuery,
                                        readOnly: tier == .escapeReadOnly))
        }
        if systemGroupAvailable {
            result.append(WorkspaceRoot(id: "wq-systemgroup",
                                        name: L10n.pick(zh: "系统组 · worse_query", en: "System Groups · worse_query"),
                                        path: "/var/containers/Shared/SystemGroup",
                                        engine: .worseQuery,
                                        readOnly: tier == .escapeReadOnly))
        }

        roots = result
        if let custom = roots.first(where: { $0.id == "custom" }) {
            selectedRootID = custom.id
        } else if selectedRootID == nil || !roots.contains(where: { $0.id == selectedRootID }) {
            selectedRootID = roots.first?.id
        }
    }

    var worseQueryAvailable: Bool {
        worseQueryStatus.hasPrefix("可用")
    }

    /// 内置文件管理器使用：同时提供 App 和逃逸根目录，不改变当前对话的档位。
    func browserRoots() -> [WorkspaceRoot] {
        // 首次打开文件管理器时不在这里同步做 worse_query 全量授权预检（会卡住主线程）；
        // 具体路径在用户点按时通过 ensureAccess 按需授权。
        connectHotd0gIfNeeded()

        var result: [WorkspaceRoot] = []
        if let custom = makeCustomRoot() {
            result.append(custom)
        }
        result.append(WorkspaceRoot(id: "app",
                                    name: "root",
                                    path: appWorkspacePath,
                                    engine: .app,
                                    readOnly: false))
        result.append(WorkspaceRoot(id: "app-bundle",
                                    name: L10n.pick(zh: "App 本体", en: "App Bundle"),
                                    path: appBundlePath,
                                    engine: .app,
                                    readOnly: true))
        result.append(WorkspaceRoot(id: "app-sandbox",
                                    name: L10n.pick(zh: "App 沙盒", en: "App Sandbox"),
                                    path: NSHomeDirectory(),
                                    engine: .app,
                                    readOnly: false))

        if hotd0gConnected {
            let hotRoots: [(String, String)] = [
                ("hot-containers", "/private/var/mobile/Containers/Data"),
                ("hot-shared", "/private/var/mobile/Containers/Shared"),
                ("hot-media", "/private/var/mobile/Media"),
                ("hot-library", "/private/var/mobile/Library")
            ]
            for (id, path) in hotRoots {
                result.append(WorkspaceRoot(id: id,
                                            name: id == "hot-containers" ? L10n.pick(zh: "应用容器", en: "App Containers") :
                                                  id == "hot-shared" ? L10n.pick(zh: "共享容器", en: "Shared Containers") :
                                                  id == "hot-media" ? L10n.pick(zh: "媒体", en: "Media") : "Library",
                                            path: path,
                                            engine: .hotd0g,
                                            readOnly: false))
            }
        } else {
            let fallback: [(String, String, String)] = [
                ("wq-apps", L10n.pick(zh: "应用容器 · 回退", en: "App Containers · fallback"), "/var/mobile/Containers/Data/Application"),
                ("wq-shared", L10n.pick(zh: "共享容器 · 回退", en: "Shared Containers · fallback"), "/var/mobile/Containers/Shared/AppGroup"),
                ("wq-media", L10n.pick(zh: "媒体 · 回退", en: "Media · fallback"), "/var/mobile/Media"),
                ("wq-library", L10n.pick(zh: "Library · 回退", en: "Library · fallback"), "/var/mobile/Library")
            ]
            for (id, name, path) in fallback {
                result.append(WorkspaceRoot(id: id, name: name, path: path, engine: .worseQuery, readOnly: false))
            }
        }

        if worseHandles["wq-system"] != nil {
            result.append(WorkspaceRoot(id: "wq-system",
                                        name: L10n.pick(zh: "系统数据", en: "System Data"),
                                        path: "/var/containers/Data/System",
                                        engine: .worseQuery,
                                        readOnly: false))
        }
        if systemGroupAvailable {
            result.append(WorkspaceRoot(id: "wq-systemgroup",
                                        name: L10n.pick(zh: "系统组", en: "System Groups"),
                                        path: "/var/containers/Shared/SystemGroup",
                                        engine: .worseQuery,
                                        readOnly: false))
        }
        return result
    }

    /// Force a fresh Hotd0g connection probe (used by the Exploits panel).
    func reconnectHotd0g() {
        hotd0gTried = false
        hotd0gConnected = false
        connectHotd0gIfNeeded()
        prepareRoots()
    }

    func connectHotd0gIfNeeded() {
        guard !hotd0gTried else { return }
        hotd0gTried = true
        let result = hd_connect() as? [String: Any] ?? [:]
        hotd0gConnected = (result["ok"] as? Bool) ?? false
        if hotd0gConnected {
            let control = result["control"] as? String ?? L10n.pick(zh: "已连接", en: "Connected")
            hotd0gStatus = L10n.pick(zh: "已连接 · ", en: "Connected · ") + control
            audit("Hotd0g XPC 连接成功：\(control)")
        } else {
            let error = result["error"] as? String ?? L10n.pick(zh: "连接失败", en: "Connection failed")
            hotd0gStatus = L10n.pick(zh: "不可用 · ", en: "Unavailable · ") + error
            audit("Hotd0g 连接失败：\(error)")
        }
    }

    func testWorseQuery() {
        let groups = availableWorseGroups
        guard !groups.isEmpty else {
            worseQueryStatus = L10n.pick(zh: "App Group 不可用", en: "App Group unavailable")
            audit("worse_query：App Group \(Self.groupID) 不可用")
            return
        }

        worseHandles.removeAll()
        worsePathHandles.removeAll()
        systemGroupNames = nil
        systemGroupAvailable = false
        var systemData = false

        // /var/containers/Data/System 可以直接授权父目录。
        if let handle = grantWorsePath("/private/var/containers/Data/System",
                                       groups: groups,
                                       rootID: "wq-system") {
            systemData = true
            audit("worse_query 系统数据 handle=\(handle)")
        }

        // SystemGroup 父目录会被内核拒绝（-6），必须授权具体子容器。
        let knownGroup = "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache"
        if let handle = grantWorsePath(knownGroup, groups: groups, rootID: nil) {
            systemGroupAvailable = true
            audit("worse_query 系统组子容器 handle=\(handle)")
        }

        startSystemGroupScan()

        switch (systemData, systemGroupAvailable) {
        case (true, true):
            worseQueryStatus = L10n.pick(zh: "可用 · 系统数据 + 系统组", en: "Available · System Data + System Groups")
        case (true, false):
            worseQueryStatus = L10n.pick(zh: "可用 · 系统数据", en: "Available · System Data")
        case (false, true):
            worseQueryStatus = L10n.pick(zh: "可用 · 系统组（子容器）", en: "Available · System Groups (subcontainers)")
        case (false, false):
            worseQueryStatus = L10n.pick(zh: "不可用（目标路径不存在或内核拒绝）", en: "Unavailable (path missing or kernel denied)")
            audit("worse_query 预检失败")
        }
    }

    private var availableWorseGroups: [String] {
        Self.groupIDs.filter {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    }

    /// SystemGroup 的父目录无法获得扩展；按实际子路径授权并缓存句柄。
    @discardableResult
    private func grantWorsePath(_ path: String,
                                groups: [String],
                                rootID: String?) -> Int64? {
        if let cached = cachedWorseHandle(for: path) { return cached }

        var variants: [String] = [path]
        let canon = canonical(path)
        if canon != path { variants.append(canon) }
        if path.hasPrefix("/private/var/") {
            variants.append(String(path.dropFirst("/private".count)))
        }

        for variant in variants {
            for alt in [false, true] {
                for group in groups {
                    let handle = worse_query(variant, group, alt, false)
                    if handle > 0 {
                        worsePathHandles[canonical(variant)] = handle
                        if let rootID, canonical(variant) == canonical(path) {
                            worseHandles[rootID] = handle
                        }
                        return handle
                    }
                }
            }
        }
        return nil
    }

    private func cachedWorseHandle(for path: String) -> Int64? {
        let target = canonical(path)
        let keys = worsePathHandles.keys
            .filter { target == $0 || target.hasPrefix($0 + "/") }
            .sorted { $0.count > $1.count }
        for key in keys {
            if let handle = worsePathHandles[key], handle > 0 { return handle }
        }
        return nil
    }

    private func isSystemGroupParent(_ path: String) -> Bool {
        canonical(path) == "/private/var/containers/Shared/SystemGroup"
    }

    private func discoverSystemGroupChildren(groups: [String]) -> [String] {
        if let cached = systemGroupNames { return cached }
        startSystemGroupScan()
        return ["systemgroup.com.apple.mobilegestaltcache"]
    }

    /// pathleak 需要遍历 inode，放到后台线程，避免进入逃逸档位时卡住主线程。
    private func startSystemGroupScan() {
        guard systemGroupScanTask == nil, systemGroupNames == nil else { return }
        let parent = "/private/var/containers/Shared/SystemGroup"
        let cap = pathleakCap()
        systemGroupScanTask = Task { [weak self] in
            let leaked = await Task.detached(priority: .utility) {
                pathleak(parent, cap) ?? []
            }.value
            guard !Task.isCancelled, let self else { return }
            var names = Set<String>()
            for path in leaked {
                let name = (path as NSString).lastPathComponent
                if !name.isEmpty { names.insert(name) }
            }
            names.insert("systemgroup.com.apple.mobilegestaltcache")
            self.systemGroupNames = names.sorted()
            self.systemGroupScanTask = nil
            guard !names.isEmpty else { return }
            self.systemGroupAvailable = true
            self.audit("worse_query 系统组子目录 \(names.count) 项")
            if self.tier.isEscape { self.prepareRoots() }
        }
    }

    private func systemGroupEntries() -> [WorkspaceEntry] {
        let parent = "/private/var/containers/Shared/SystemGroup"
        return discoverSystemGroupChildren(groups: availableWorseGroups).map { name in
            WorkspaceEntry(name: name,
                           path: parent + "/" + name,
                           isDirectory: true,
                           size: 0,
                           modified: nil)
        }
    }

    private func pathleakCap() -> UInt64 {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("terminal_jailed-wq-inode-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: path, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: path) }
        var cap: UInt64 = 600_000
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let inode = attributes[.systemFileNumber] as? NSNumber {
            cap = max(cap, inode.uint64Value)
        }
        return min(cap, 2_000_000)
    }

    func prepareEscape() {
        guard tier.isEscape else { prepareRoots(); return }
        connectHotd0gIfNeeded()
        testWorseQuery()
        prepareRoots()
    }

    // MARK: - Roots / paths

    func grant(path: String) throws -> String {
        let (root, engine, actual) = try ensureAccess(path)
        audit("手动授权 \(path) → \(root.name) via \(engine.label)")
        return "已授权 \(actual)（\(root.name)，\(engine.label)）"
    }

    func setTier(_ newTier: WorkspaceTier) {
        guard newTier != tier else { return }
        tier = newTier
        if newTier.isEscape {
            prepareEscape()
        } else {
            prepareRoots()
        }
    }

    func root(for path: String) -> WorkspaceRoot? {
        let candidate = canonical(path)
        return roots
            .filter { isInside(candidate, root: $0.path) }
            .sorted { $0.path.count > $1.path.count }
            .first
    }

    func isAllowed(_ path: String) -> Bool {
        root(for: normalizeAppPath(path)) != nil
    }

    /// App 档位下，历史对话/旧安装里的 App 容器 UUID 会被自动映射到当前容器。
    /// 这样模型复用旧路径时不会误报“不在允许范围内”；逃逸档位保持原路径，
    /// 以便 Hotd0g / worse_query 访问其他 App 容器。
    func normalizeAppPath(_ path: String) -> String {
        guard !tier.isEscape else { return path }
        let candidate = canonical(path)
        let marker = "/Containers/Data/Application/"
        guard let range = candidate.range(of: marker) else { return path }
        let rest = candidate[range.upperBound...]
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, first.count == 36 else { return path }
        let suffix = parts.count > 1 ? "/" + parts[1] : ""
        return NSHomeDirectory() + suffix
    }

    private func canonical(_ path: String) -> String {
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        if p.hasPrefix("/var/mobile/") { p = "/private" + p }
        if p.hasPrefix("/var/containers/") { p = "/private" + p }
        return p
    }

    private func isInside(_ path: String, root: String) -> Bool {
        let r = canonical(root)
        let p = canonical(path)
        return p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    private func actualPath(_ path: String, root: WorkspaceRoot) -> String {
        if let override = pathOverrides[root.id] {
            let base = canonical(root.path)
            let p = canonical(path)
            if p == base { return override }
            if p.hasPrefix(base + "/") {
                return override + String(p.dropFirst(base.count))
            }
        }
        return path
    }

    // MARK: - Access

    private func ensureAccess(_ path: String) throws -> (WorkspaceRoot, WorkspaceEngine, String) {
        let normalized = normalizeAppPath(path)
        guard let root = root(for: normalized) else { throw WorkspaceError.outsideRoots }
        if root.engine == .app {
            return (root, .app, normalized)
        }
        if root.engine == .hotd0g {
            if hotd0gGranted.contains(root.id) {
                return (root, engineOverrides[root.id] ?? .hotd0g, actualPath(path, root: root))
            }
            let result: [String: Any]
            if root.path.contains("/Library") {
                result = hd_fid_grant(root.path) as? [String: Any] ?? [:]
            } else {
                result = hd_photos_grant(root.path) as? [String: Any] ?? [:]
            }
            if (result["ok"] as? Bool) == true {
                hotd0gGranted.insert(root.id)
                let writable = (hd_status(root.path) as? [String: Any])?["writable"] as? Bool ?? false
                if writable { hotd0gWriteable.insert(root.id) }
                audit("Hotd0g 授权 \(root.name)：writable=\(writable)")
                return (root, .hotd0g, path)
            }
            let error = result["error"] as? String ?? result["detail"] as? String ?? "未返回 ok"
            audit("Hotd0g 授权失败 \(root.name)：\(error)，尝试 worse_query")
            let fallbackPath = root.path.replacingOccurrences(of: "/private/var/", with: "/var/")
            if let handle = grantWorsePath(fallbackPath,
                                           groups: availableWorseGroups,
                                           rootID: root.id) {
                engineOverrides[root.id] = .worseQuery
                pathOverrides[root.id] = fallbackPath
                audit("worse_query 回退授权 \(fallbackPath) handle=\(handle)")
                return (root, .worseQuery, actualPath(path, root: root))
            }
            throw WorkspaceError.grantFailed("\(error)；worse_query 无法授权 \(fallbackPath)")
        }
        if let handle = cachedWorseHandle(for: normalized) {
            _ = handle
            return (root, .worseQuery, normalized)
        }
        if isSystemGroupParent(normalized) {
            throw WorkspaceError.grantFailed("系统组父目录不可直接授权，请进入子容器")
        }
        if let handle = grantWorsePath(normalized,
                                       groups: availableWorseGroups,
                                       rootID: root.id == "wq-system" ? root.id : nil) {
            audit("worse_query 授权 \(normalized) handle=\(handle)")
            return (root, .worseQuery, normalized)
        }
        // 系统数据父目录的句柄可以覆盖其子路径；SystemGroup 必须逐个子容器授权。
        if root.id != "wq-systemgroup",
           let handle = worseHandles[root.id], handle > 0 {
            _ = handle
            return (root, .worseQuery, actualPath(path, root: root))
        }
        throw WorkspaceError.grantFailed("worse_query 无法授权 \(normalized)")
    }

    // MARK: - File operations

    func list(_ path: String) throws -> [WorkspaceEntry] {
        let normalized = normalizeAppPath(path)
        if tier.isEscape && isSystemGroupParent(normalized) {
            return systemGroupEntries()
        }
        let (root, engine, actual) = try ensureAccess(path)
        if engine == .hotd0g, let result = hd_list(actual) as? [String: Any],
           let entries = result["entries"] as? [[String: Any]] {
            return entries.compactMap { item in
                guard let name = item["name"] as? String,
                      let full = item["path"] as? String else { return nil }
                return WorkspaceEntry(name: name,
                                      path: full,
                                      isDirectory: (item["isDir"] as? Bool) ?? false,
                                      size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                                      modified: nil)
            }
        }
        if engine == .hotd0g, let result = hd_list(actual) as? [String: Any],
           let ok = result["ok"] as? Bool, !ok {
            throw WorkspaceError.io("Hotd0g list errno=\(result["errnoValue"] ?? "?")")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: actual)
        return names.compactMap { name in
            let full = (actual as NSString).appendingPathComponent(name)
            let attrs = try? FileManager.default.attributesOfItem(atPath: full)
            let type = attrs?[.type] as? FileAttributeType
            var isDir = type == .typeDirectory
            if type == .typeSymbolicLink {
                var targetIsDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: full, isDirectory: &targetIsDir) {
                    isDir = targetIsDir.boolValue
                }
            }
            return WorkspaceEntry(name: name,
                                  path: full,
                                  isDirectory: isDir,
                                  size: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                                  modified: attrs?[.modificationDate] as? Date)
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// App 沙盒内的文件可直接交给 WebKit / QuickLook / AVPlayer 的本地 URL；其他引擎返回 nil。
    func directURL(for path: String) -> URL? {
        guard let access = try? ensureAccess(path) else { return nil }
        let (root, _, actual) = access
        guard root.engine == .app else { return nil }
        return URL(fileURLWithPath: actual)
    }

    func read(_ path: String, maxBytes: Int = 2_000_000) throws -> Data {
        let (root, engine, actual) = try ensureAccess(path)
        if engine == .hotd0g, let result = hd_read(actual, 0, UInt64(maxBytes)) as? [String: Any] {
            if (result["ok"] as? Bool) == true, let data = result["data"] as? Data {
                audit("读取 \(path) \(data.count)B（Hotd0g）")
                return data
            }
            throw WorkspaceError.io("Hotd0g read errno=\(result["errnoValue"] ?? "?")")
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: actual))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes) ?? Data()
        audit("读取 \(path) \(data.count)B（\(engine.label)）")
        _ = root
        return data
    }

    /// 禁止通过快捷链接或 App 本体根目录写入只读的 App 包。
    private func ensureWritableRoot(_ root: WorkspaceRoot, actual: String, engine: WorkspaceEngine) throws {
        if root.readOnly { throw WorkspaceError.readOnly }
        let resolved = URL(fileURLWithPath: actual).resolvingSymlinksInPath().path
        let bundle = appBundlePath
        if resolved == bundle || resolved.hasPrefix(bundle + "/") {
            throw WorkspaceError.readOnly
        }
        _ = engine
    }

    func write(_ path: String, data: Data) throws {
        guard tier.canWrite else { throw WorkspaceError.readOnly }
        let (root, engine, actual) = try ensureAccess(path)
        try ensureWritableRoot(root, actual: actual, engine: engine)
        if engine == .hotd0g {
            if hotd0gConnected && !hotd0gWriteable.contains(root.id) {
                // The extension may still allow writes; try once.
            }
            let result = hd_write(actual, data, false) as? [String: Any] ?? [:]
            guard (result["ok"] as? Bool) == true else {
                throw WorkspaceError.io("Hotd0g write errno=\(result["errnoValue"] ?? "?")")
            }
            hotd0gWriteable.insert(root.id)
        } else {
            let url = URL(fileURLWithPath: actual)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        audit("写入 \(path) \(data.count)B（\(engine.label)）")
    }

    func mkdir(_ path: String) throws {
        guard tier.canWrite else { throw WorkspaceError.readOnly }
        let (root, engine, actual) = try ensureAccess(path)
        try ensureWritableRoot(root, actual: actual, engine: engine)
        if engine == .hotd0g {
            let result = hd_mkdir(actual) as? [String: Any] ?? [:]
            guard (result["ok"] as? Bool) == true else {
                throw WorkspaceError.io("Hotd0g mkdir errno=\(result["errnoValue"] ?? "?")")
            }
        } else {
            try FileManager.default.createDirectory(atPath: actual, withIntermediateDirectories: true)
        }
        audit("创建目录 \(path)（\(engine.label)）")
        _ = root
    }

    func remove(_ path: String) throws {
        guard tier.canWrite else { throw WorkspaceError.readOnly }
        let (root, engine, actual) = try ensureAccess(path)
        // 允许删除 root 内指向 App 本体的快捷链接本身，但不能删除链接目标。
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: actual) {
            _ = dest
        } else {
            try ensureWritableRoot(root, actual: actual, engine: engine)
        }
        if engine == .hotd0g {
            let result = hd_remove(actual) as? [String: Any] ?? [:]
            guard (result["ok"] as? Bool) == true else {
                throw WorkspaceError.io("Hotd0g remove errno=\(result["errnoValue"] ?? "?")")
            }
        } else {
            try FileManager.default.removeItem(atPath: actual)
        }
        audit("删除 \(path)（\(engine.label)）")
        _ = root
    }

    func search(_ rootPath: String, query: String, limit: Int = 200) throws -> [WorkspaceEntry] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }
        guard let root = root(for: rootPath) else { throw WorkspaceError.outsideRoots }
        var results: [WorkspaceEntry] = []
        let (_, engine, actualRoot) = try ensureAccess(rootPath)
        if engine == .hotd0g {
            // Walk using hd_list to stay inside the granted extension.
            var queue = [actualRoot]
            while let dir = queue.first, results.count < limit {
                queue.removeFirst()
                let entries = (try? list(dir)) ?? []
                for entry in entries {
                    if entry.name.lowercased().contains(needle) { results.append(entry) }
                    if entry.isDirectory { queue.append(entry.path) }
                    if results.count >= limit { break }
                }
            }
            audit("搜索 \(query) → \(results.count) 项（Hotd0g）")
            return results
        }
        let enumerator = FileManager.default.enumerator(atPath: actualRoot)
        while let relative = enumerator?.nextObject() as? String {
            if results.count >= limit { break }
            let full = (actualRoot as NSString).appendingPathComponent(relative)
            if (relative as NSString).lastPathComponent.lowercased().contains(needle) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: full)
                let isDir = (attrs?[.type] as? FileAttributeType) == .typeDirectory
                results.append(WorkspaceEntry(name: (relative as NSString).lastPathComponent,
                                              path: full,
                                              isDirectory: isDir,
                                              size: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                                              modified: attrs?[.modificationDate] as? Date))
            }
        }
        audit("搜索 \(query) → \(results.count) 项（\(engine.label)）")
        return results
    }

    func stat(_ path: String) -> [String: Any]? {
        guard let access = try? ensureAccess(path) else { return nil }
        let (_, engine, actual) = access
        if engine == .hotd0g {
            return hd_status(actual) as? [String: Any]
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: actual) else { return nil }
        return Dictionary(uniqueKeysWithValues: attrs.map { ($0.key.rawValue, $0.value) })
    }

    // MARK: - Audit

    func audit(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        auditLines.insert(line, at: 0)
        if auditLines.count > 200 { auditLines.removeLast(auditLines.count - 200) }
        NSLog("WORKSPACE %@", line)
    }

    func clearAudit() { auditLines.removeAll() }

    var engineSummary: String {
        var parts: [String] = []
        parts.append("Hotd0g: \(hotd0gStatus)")
        parts.append("worse_query: \(worseQueryStatus)")
        return parts.joined(separator: " · ")
    }
}
