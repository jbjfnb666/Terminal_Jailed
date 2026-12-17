import SwiftUI
import UIKit
import SQLite3
import AVKit
import WebKit
import QuickLook

enum FileViewerKind: String, CaseIterable, Identifiable {
    case text, hex, image, plist, sqlite, zip, web, media, quickLook

    var id: String { rawValue }

    var title: String {
        switch self {
        case .text: return L10n.pick(zh: "文本", en: "Text")
        case .hex: return L10n.pick(zh: "十六进制", en: "Hex")
        case .image: return L10n.pick(zh: "图片", en: "Image")
        case .plist: return "Plist"
        case .sqlite: return "SQLite"
        case .zip: return "ZIP"
        case .web: return L10n.pick(zh: "网页", en: "Web")
        case .media: return L10n.pick(zh: "媒体", en: "Media")
        case .quickLook: return L10n.pick(zh: "快速查看", en: "Quick Look")
        }
    }

    var icon: String {
        switch self {
        case .text: return "doc.text"
        case .hex: return "number"
        case .image: return "photo"
        case .plist: return "list.bullet.rectangle"
        case .sqlite: return "cylinder.split.1x2"
        case .zip: return "archivebox"
        case .web: return "globe"
        case .media: return "play.rectangle"
        case .quickLook: return "eye"
        }
    }

    static func recommended(for name: String) -> FileViewerKind {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "ico"].contains(ext) { return .image }
        if ext == "plist" { return .plist }
        if ["sqlite", "sqlite3", "db", "db3"].contains(ext) { return .sqlite }
        if ["zip", "ipa", "jar", "apk", "xpi", "epub"].contains(ext) { return .zip }
        if ["html", "htm", "xhtml", "svg"].contains(ext) { return .web }
        if ["mp3", "mp4", "mov", "m4a", "m4v", "wav", "aac", "flac", "avi", "mkv", "aiff", "caf"].contains(ext) { return .media }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "pages", "numbers", "key", "webarchive"].contains(ext) { return .quickLook }
        if ["txt", "md", "markdown", "swift", "c", "h", "m", "mm", "cpp", "hpp", "py", "js", "ts", "tsx", "jsx", "json", "xml", "yml", "yaml", "toml", "ini", "conf", "cfg", "sh", "bash", "zsh", "dash", "css", "scss", "sql", "log", "csv", "tsv", "strings", "entitlements", "m3u", "m3u8", "gitignore", "license", "readme"].contains(ext) { return .text }
        return .hex
    }
}

struct FileManagerView: View {
    @Environment(AppState.self) private var app

    @State private var currentPath = ""
    @State private var entries: [WorkspaceEntry] = []
    @State private var errorText: String?
    @State private var query = ""
    @State private var showHidden = false
    @State private var prompt: PromptKind?
    @State private var promptText = ""
    @State private var previewEntry: WorkspaceEntry?
    @State private var previewViewer: FileViewerKind = .text
    @State private var deleteTarget: WorkspaceEntry?
    @State private var renameTarget: WorkspaceEntry?
    @State private var pendingTier: WorkspaceTier?
    @State private var showTierConfirm = false
    @State private var didAppear = false

    private enum PromptKind: Identifiable {
        case newFolder, newFile, rename
        var id: String { "\(self)" }
        var title: String {
            switch self {
            case .newFolder: return L10n.pick(zh: "新建文件夹", en: "New Folder")
            case .newFile: return L10n.pick(zh: "新建文件", en: "New File")
            case .rename: return L10n.pick(zh: "重命名", en: "Rename")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            rootBar
            searchBar
            Divider().overlay(Theme.hairline)
            content
        }
        .background(Theme.bg.ignoresSafeArea())
        .onAppear {
            if !didAppear {
                didAppear = true
                currentPath = app.workspace.appWorkspacePath
                reload()
            }
        }
        .onChange(of: app.workspace.tier) { _, _ in
            if !app.workspace.isAllowed(currentPath) {
                currentPath = app.workspace.appWorkspacePath
            }
            reload()
        }
        .sheet(item: $previewEntry) { entry in
            FileEntryPreview(entry: entry, initialViewer: previewViewer)
                .environment(app)
        }
        .alert(prompt?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
            TextField(L10n.pick(zh: "名称", en: "Name"), text: $promptText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(L10n.pick(zh: "确定", en: "OK")) { commitPrompt() }
            Button(L10n.pick(zh: "取消", en: "Cancel"), role: .cancel) { prompt = nil; renameTarget = nil }
        }
        .confirmationDialog(L10n.pick(zh: "删除 \(deleteTarget?.name ?? "")？", en: "Delete \(deleteTarget?.name ?? "")?"),
                            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button(L10n.pick(zh: "删除", en: "Delete"), role: .destructive) {
                if let target = deleteTarget {
                    do {
                        try app.workspace.remove(target.path)
                        deleteTarget = nil
                        reload()
                    } catch {
                        errorText = error.localizedDescription
                        deleteTarget = nil
                    }
                }
            }
            Button(L10n.pick(zh: "取消", en: "Cancel"), role: .cancel) { deleteTarget = nil }
        }
        .alert(L10n.pick(zh: "启用沙盒逃逸？", en: "Enable sandbox escape?"),
               isPresented: $showTierConfirm, presenting: pendingTier) { tier in
            Button(L10n.pick(zh: "继续", en: "Continue"), role: .destructive) {
                app.workspace.setTier(tier)
                app.workspace.prepareRoots()
                currentPath = app.workspace.appWorkspacePath
                reload()
            }
            Button(L10n.pick(zh: "取消", en: "Cancel"), role: .cancel) { pendingTier = nil }
        } message: { tier in
            Text(tier.warning)
        }
    }

    // MARK: - Bars

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.pick(zh: "文件管理器", en: "File Manager"))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.textPrimary)
                Text(app.workspace.tier.title + " · " + (app.workspace.canWrite ? L10n.pick(zh: "可写", en: "Read/Write") : L10n.pick(zh: "只读", en: "Read Only")))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(app.workspace.tier.isEscape ? Theme.amber : Theme.mint)
            }
            Spacer()
            Menu {
                ForEach(WorkspaceTier.allCases) { tier in
                    Button {
                        if tier.isEscape {
                            pendingTier = tier
                            showTierConfirm = true
                        } else {
                            app.workspace.setTier(tier)
                            app.workspace.prepareRoots()
                            currentPath = app.workspace.appWorkspacePath
                            reload()
                        }
                    } label: {
                        Label(tier.title, systemImage: tier.icon)
                    }
                }
            } label: {
                Label(app.workspace.tier.chatTitle, systemImage: app.workspace.tier.icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.mint)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Theme.mint.opacity(0.10)))
            }
            Menu {
                Button {
                    promptText = ""
                    prompt = .newFolder
                } label: { Label(L10n.pick(zh: "新建文件夹", en: "New Folder"), systemImage: "folder.badge.plus") }
                Button {
                    promptText = ""
                    prompt = .newFile
                } label: { Label(L10n.pick(zh: "新建文件", en: "New File"), systemImage: "doc.badge.plus") }
                Button {
                    reload()
                } label: { Label(L10n.pick(zh: "刷新", en: "Refresh"), systemImage: "arrow.clockwise") }
                Toggle(isOn: $showHidden) {
                    Label(L10n.pick(zh: "显示隐藏文件", en: "Show Hidden Files"), systemImage: "eye")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.mint)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var rootBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Button {
                    goUp()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(canGoUp ? Theme.textPrimary : Theme.textTertiary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .disabled(!canGoUp)
                Text(currentPath)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("\(displayEntries.count)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    shortcut("root", path: app.workspace.appWorkspacePath, color: Theme.mint)
                    shortcut(L10n.pick(zh: "App 本体", en: "App Bundle"), path: app.workspace.appBundlePath, color: Theme.amber)
                    shortcut(L10n.pick(zh: "App 沙盒", en: "Sandbox"), path: NSHomeDirectory(), color: Theme.mint)
                    shortcut("Documents", path: (NSHomeDirectory() as NSString).appendingPathComponent("Documents"), color: Theme.textSecondary)
                    shortcut("Library", path: (NSHomeDirectory() as NSString).appendingPathComponent("Library"), color: Theme.textSecondary)
                    shortcut("tmp", path: (NSHomeDirectory() as NSString).appendingPathComponent("tmp"), color: Theme.textSecondary)
                    ForEach(MicroEnvironment.escapeLinks, id: \.name) { item in
                        shortcut(item.name, path: item.path, color: Theme.amber)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.bottom, 6)
    }

    private func shortcut(_ title: String, path: String, color: Color) -> some View {
        Button {
            jump(path)
        } label: {
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(color)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(color.opacity(0.10)))
                .overlay(Capsule().stroke(color.opacity(0.22), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var searchBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            TextField(L10n.pick(zh: "过滤当前目录", en: "Filter current folder"), text: $query)
                .font(.system(size: 11))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.hairline, lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let errorText {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.amber)
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                Button(L10n.pick(zh: "重试", en: "Retry")) {
                    reload()
                }
                .buttonStyle(.bordered)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if displayEntries.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(Theme.textTertiary)
                Text(L10n.pick(zh: query.isEmpty ? "空目录" : "没有匹配的文件", en: query.isEmpty ? "Empty folder" : "No matches"))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(displayEntries) { entry in
                        entryRow(entry)
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                            .padding(.leading, 46)
                    }
                }
            }
        }
    }

    private var displayEntries: [WorkspaceEntry] {
        var result = entries.filter { showHidden || !$0.name.hasPrefix(".") }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            result = result.filter { $0.name.localizedCaseInsensitiveContains(needle) }
        }
        result.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return result
    }

    private func isDirectoryEntry(_ entry: WorkspaceEntry) -> Bool {
        entry.isDirectory || escapeTarget(for: entry.path) != nil
    }

    private func entryRow(_ entry: WorkspaceEntry) -> some View {
        let isDir = isDirectoryEntry(entry)
        return Button {
            if isDir {
                currentPath = escapeTarget(for: entry.path) ?? entry.path
                query = ""
                reload()
            } else {
                openEntry(entry, viewer: .recommended(for: entry.name))
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isDir ? "folder.fill" : icon(for: entry.name))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isDir ? Theme.mint : Theme.textTertiary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.system(size: 12.5, weight: isDir ? .semibold : .regular))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(isDir ? L10n.pick(zh: "文件夹", en: "Folder") : entry.sizeText)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                if isDir {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if isDir {
                Button {
                    currentPath = escapeTarget(for: entry.path) ?? entry.path
                    query = ""
                    reload()
                } label: { Label(L10n.pick(zh: "打开", en: "Open"), systemImage: "folder") }
            } else {
                Button {
                    openEntry(entry, viewer: .recommended(for: entry.name))
                } label: { Label(L10n.pick(zh: "打开/编辑", en: "Open / Edit"), systemImage: "eye") }
                Menu {
                    ForEach(FileViewerKind.allCases) { kind in
                        Button {
                            openEntry(entry, viewer: kind)
                        } label: {
                            Label(kind.title, systemImage: kind.icon)
                        }
                    }
                } label: {
                    Label(L10n.pick(zh: "打开方式", en: "Open With"), systemImage: "square.on.square")
                }
            }
            Button {
                UIPasteboard.general.string = entry.path
            } label: { Label(L10n.pick(zh: "复制路径", en: "Copy Path"), systemImage: "doc.on.doc") }
            if !entry.isDirectory && app.workspace.canWrite {
                Button {
                    renameTarget = entry
                    promptText = entry.name
                    prompt = .rename
                } label: { Label(L10n.pick(zh: "重命名", en: "Rename"), systemImage: "pencil") }
            }
            if app.workspace.canWrite {
                Divider()
                Button(role: .destructive) {
                    deleteTarget = entry
                } label: { Label(L10n.pick(zh: "删除", en: "Delete"), systemImage: "trash") }
            }
        }
    }

    private func openEntry(_ entry: WorkspaceEntry, viewer: FileViewerKind) {
        previewViewer = viewer
        previewEntry = entry
    }

    private func icon(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp"].contains(ext) { return "photo.fill" }
        if ["swift", "c", "h", "m", "py", "js", "ts", "sh", "json", "xml", "md", "txt"].contains(ext) { return "doc.text.fill" }
        if ["zip", "tar", "gz", "rar", "7z", "ipa"].contains(ext) { return "archivebox.fill" }
        if ext == "plist" { return "list.bullet.rectangle" }
        if ["sqlite", "db", "sqlite3"].contains(ext) { return "cylinder.split.1x2" }
        return "doc.fill"
    }

    // MARK: - Actions

    private var parentPath: String { (currentPath as NSString).deletingLastPathComponent }

    private var canGoUp: Bool {
        let parent = URL(fileURLWithPath: parentPath).standardizedFileURL.path
        let p = URL(fileURLWithPath: currentPath).standardizedFileURL.path
        guard parent != p else { return false }
        return app.workspace.roots.contains {
            let r = URL(fileURLWithPath: $0.path).standardizedFileURL.path
            return parent == r || parent.hasPrefix(r + "/")
        }
    }

    private func goUp() {
        guard canGoUp else { return }
        currentPath = parentPath
        query = ""
        reload()
    }

    private func jump(_ path: String) {
        do {
            _ = try app.workspace.list(path)
            currentPath = path
            query = ""
            errorText = nil
            reload()
        } catch {
            errorText = L10n.pick(zh: "无法访问 \(path)：\(error.localizedDescription)", en: "Cannot access \(path): \(error.localizedDescription)")
        }
    }

    private func escapeTarget(for path: String) -> String? {
        let root = app.workspace.appWorkspacePath
        guard path.hasPrefix(root + "/") else { return nil }
        let name = String(path.dropFirst(root.count + 1))
        return MicroEnvironment.escapeLinks.first(where: { $0.name == name })?.path
    }

    private func reload() {
        do {
            entries = try app.workspace.list(currentPath)
            errorText = nil
        } catch {
            entries = []
            errorText = error.localizedDescription
        }
    }

    private func commitPrompt() {
        guard let kind = prompt else { return }
        let name = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        prompt = nil
        guard !name.isEmpty else { renameTarget = nil; return }
        do {
            switch kind {
            case .newFolder:
                try app.workspace.mkdir((currentPath as NSString).appendingPathComponent(name))
            case .newFile:
                try app.workspace.write((currentPath as NSString).appendingPathComponent(name), data: Data())
            case .rename:
                guard let target = renameTarget else { return }
                let dest = ((target.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
                let data = try app.workspace.read(target.path, maxBytes: 8_000_000)
                try app.workspace.write(dest, data: data)
                try app.workspace.remove(target.path)
                renameTarget = nil
            }
            reload()
        } catch {
            errorText = error.localizedDescription
            renameTarget = nil
        }
    }
}

// MARK: - Viewer / editor sheet

private struct FileEntryPreview: View {
    let entry: WorkspaceEntry
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var viewer: FileViewerKind
    @State private var data = Data()
    @State private var text = ""
    @State private var plistText = ""
    @State private var zipEntries: [ZipEntry] = []
    @State private var zipArchive: ZipArchive?
    @State private var zipSelectedName: String?
    @State private var zipSelectedText = ""
    @State private var zipError: String?
    @State private var sqliteTables: [String] = []
    @State private var sqliteQuery = ""
    @State private var sqliteResult = ""
    @State private var sqliteError: String?
    @State private var tempURL: URL?
    @State private var loading = true
    @State private var loadError: String?
    @State private var savedNotice: String?
    @State private var truncated = false
    @State private var shareURL: URL?

    init(entry: WorkspaceEntry, initialViewer: FileViewerKind) {
        self.entry = entry
        let resolved = initialViewer == .text || initialViewer == .hex || initialViewer == .image || initialViewer == .plist || initialViewer == .sqlite || initialViewer == .zip || initialViewer == .web || initialViewer == .media || initialViewer == .quickLook ? initialViewer : FileViewerKind.recommended(for: entry.name)
        _viewer = State(initialValue: resolved)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    fileInfoBar
                    viewerPicker
                    if loading {
                        ProgressView().tint(Theme.mint).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let loadError {
                        Text(loadError)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.red)
                            .padding()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        viewerContent
                    }
                }
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.pick(zh: "关闭", en: "Close")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if viewer == .text && app.workspace.canWrite && !truncated {
                            Button(L10n.pick(zh: "保存", en: "Save")) { saveText() }
                                .fontWeight(.semibold)
                        }
                        if let url = shareURL ?? tempURL ?? app.workspace.directURL(for: entry.path) {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                    }
                }
            }
            .task { load() }
            .onChange(of: viewer) { _, newValue in
                if newValue == .sqlite && sqliteTables.isEmpty { prepareSQLite() }
                if newValue == .zip && zipEntries.isEmpty { prepareZip() }
            }
        }
    }

    private var fileInfoBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
                Text("·")
                Text(app.workspace.canWrite ? L10n.pick(zh: "可写", en: "Writable") : L10n.pick(zh: "只读", en: "Read-only"))
                if truncated {
                    Text("· \(L10n.pick(zh: "已截断", en: "Truncated"))").foregroundStyle(Theme.amber)
                }
                if let savedNotice, !savedNotice.isEmpty {
                    Text("· \(savedNotice)").foregroundStyle(Theme.mint)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = entry.path
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(Theme.textTertiary)
            Text(entry.path)
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.04))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private var viewerPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(FileViewerKind.allCases) { kind in
                    let active = viewer == kind
                    Button {
                        viewer = kind
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: kind.icon)
                                .font(.system(size: 10, weight: .semibold))
                            Text(kind.title)
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(active ? Theme.mint : Theme.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(active ? Theme.mint.opacity(0.14) : Color.white.opacity(0.05)))
                        .overlay(Capsule().stroke(active ? Theme.mint.opacity(0.4) : Theme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(Color.white.opacity(0.025))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private var viewerContent: some View {
        switch viewer {
        case .text:
            if let str = String(data: data, encoding: .utf8), !str.contains("\0") {
                TextEditor(text: Binding(get: { text }, set: { text = $0; savedNotice = nil }))
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .background(Color.black.opacity(0.32))
                    .foregroundStyle(Theme.textPrimary)
                    .disabled(!app.workspace.canWrite || truncated)
                    .padding(8)
            } else {
                unavailable(L10n.pick(zh: "该文件不是 UTF-8 文本，请使用十六进制查看器", en: "Not UTF-8 text; use the Hex viewer"))
            }
        case .hex:
            ScrollView {
                Text(hexText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
        case .image:
            if let image = UIImage(data: data) {
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .padding(12)
                }
            } else {
                unavailable(L10n.pick(zh: "无法解码图片", en: "Unable to decode image"))
            }
        case .plist:
            ScrollView {
                Text(plistText.isEmpty ? (String(data: data, encoding: .utf8) ?? "") : plistText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
        case .sqlite:
            sqliteViewer
        case .zip:
            zipViewer
        case .web:
            if let str = String(data: data, encoding: .utf8) {
                WebPreviewView(html: str, baseURL: tempURL?.deletingLastPathComponent())
            } else {
                unavailable(L10n.pick(zh: "无法读取 HTML/SVG 文本", en: "Unable to read HTML/SVG text"))
            }
        case .media:
            if let url = tempURL ?? app.workspace.directURL(for: entry.path) {
                VideoPlayer(player: AVPlayer(url: url))
                    .background(Color.black)
            } else {
                unavailable(L10n.pick(zh: "无法创建临时媒体文件", en: "Unable to create temporary media file"))
            }
        case .quickLook:
            if let url = tempURL ?? app.workspace.directURL(for: entry.path) {
                QuickLookFileView(url: url)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                unavailable(L10n.pick(zh: "无法创建临时预览文件", en: "Unable to create temporary preview file"))
            }
        }
    }

    private func unavailable(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "eye.slash")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.textTertiary)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            Button(L10n.pick(zh: "用十六进制查看", en: "Open in Hex")) { viewer = .hex }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sqliteViewer: some View {
        VStack(spacing: 8) {
            if let sqliteError, !sqliteError.isEmpty {
                Text(sqliteError)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
            }
            if !sqliteTables.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(sqliteTables, id: \.self) { table in
                            Button(table) {
                                sqliteQuery = "SELECT * FROM \"\(table.replacingOccurrences(of: "\"", with: "\"\""))\" LIMIT 100"
                                runSQL(sqliteQuery)
                            }
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.mint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Theme.mint.opacity(0.10)))
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            HStack(spacing: 6) {
                TextField("SELECT * FROM ...", text: $sqliteQuery)
                    .font(.system(size: 11, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
                Button(L10n.pick(zh: "运行", en: "Run")) {
                    runSQL(sqliteQuery)
                }
                .font(.system(size: 11, weight: .semibold))
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 12)
            ScrollView([.horizontal, .vertical]) {
                Text(sqliteResult)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
    }

    private var zipViewer: some View {
        VStack(spacing: 0) {
            if let zipError {
                Text(zipError)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.red)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let selected = zipSelectedName {
                HStack {
                    Text(selected)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button(L10n.pick(zh: "返回列表", en: "Back")) {
                        zipSelectedName = nil
                        zipSelectedText = ""
                    }
                    .font(.system(size: 10, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider().overlay(Theme.hairline)
                ScrollView {
                    Text(zipSelectedText.isEmpty ? L10n.pick(zh: "（空文件或二进制内容）", en: "(empty or binary)") : zipSelectedText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(zipEntries) { item in
                            Button {
                                guard !item.isDirectory, let archive = zipArchive else { return }
                                if let extracted = try? archive.extract(item),
                                   let str = ViewerFileIO.decodeText(extracted) {
                                    zipSelectedName = item.name
                                    zipSelectedText = String(str.prefix(200_000))
                                } else {
                                    zipSelectedName = item.name
                                    zipSelectedText = L10n.pick(zh: "（二进制文件，\(item.sizeText)）", en: "(binary file, \(item.sizeText))")
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(item.isDirectory ? Theme.mint : Theme.textTertiary)
                                        .frame(width: 18)
                                    Text(item.name)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    if !item.isDirectory {
                                        Text(item.sizeText)
                                            .font(.system(size: 8.5, design: .monospaced))
                                            .foregroundStyle(Theme.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Rectangle().fill(Theme.hairline).frame(height: 1)
                                .padding(.leading, 38)
                        }
                    }
                }
            }
        }
    }

    private var hexText: String {
        let bytes = [UInt8](data.prefix(4096))
        var lines: [String] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 16, bytes.count)
            let slice = bytes[offset..<end]
            let hex = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
            let ascii = slice.map { b -> String in
                (32...126).contains(b) ? String(UnicodeScalar(b)) : "."
            }.joined()
            lines.append(String(format: "%08x  ", offset) + hex.padding(toLength: 47, withPad: " ", startingAt: 0) + "  " + ascii)
            offset = end
        }
        if data.count > 4096 {
            lines.append("… (\(data.count - 4096) more bytes)")
        }
        return lines.joined(separator: "\n")
    }

    private func load() {
        loading = true
        defer { loading = false }
        do {
            let maxBytes = 24_000_000
            data = try app.workspace.read(entry.path, maxBytes: maxBytes)
            truncated = data.count >= maxBytes
            text = (String(data: data, encoding: .utf8) ?? "").replacingOccurrences(of: "\0", with: "")
            // temp URL for viewers that need a file URL (media / quicklook / sqlite / web base)
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tj-preview-\(UUID().uuidString)-\(entry.name)")
            if (try? data.write(to: tmp, options: .atomic)) != nil {
                tempURL = tmp
                shareURL = tmp
            }
            if viewer == .plist { preparePlist() }
            if viewer == .sqlite { prepareSQLite() }
            if viewer == .zip { prepareZip() }
            if viewer == .image && UIImage(data: data) == nil && FileViewerKind.recommended(for: entry.name) == .image {
                loadError = L10n.pick(zh: "无法解码图片（文件可能已截断）", en: "Unable to decode image (file may be truncated)")
                viewer = .hex
                loadError = nil
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func preparePlist() {
        if let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            if let json = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: json, encoding: .utf8) {
                plistText = str
                return
            }
            if let xml = try? PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0),
               let str = String(data: xml, encoding: .utf8) {
                plistText = str
                return
            }
        }
        plistText = String(data: data, encoding: .utf8) ?? ""
    }

    private func prepareZip() {
        do {
            let archive = try ZipArchive(data: data)
            zipArchive = archive
            zipEntries = archive.entries
        } catch {
            zipEntries = []
            zipSelectedName = nil
            zipError = L10n.pick(zh: "无法解析 ZIP：\(error.localizedDescription)", en: "Unable to parse ZIP: \(error.localizedDescription)")
        }
    }

    private func prepareSQLite() {
        guard let url = tempURL else {
            sqliteError = L10n.pick(zh: "无法创建临时数据库文件", en: "Unable to create temp database file")
            return
        }
        guard data.count >= 100, data.starts(with: Data("SQLite format 3".utf8)) else {
            sqliteError = L10n.pick(zh: "不是有效的 SQLite 数据库", en: "Not a valid SQLite database")
            return
        }
        sqliteTables = listSQLiteTables(url: url)
        sqliteError = nil
        if let first = sqliteTables.first {
            sqliteQuery = "SELECT * FROM \"\(first.replacingOccurrences(of: "\"", with: "\"\""))\" LIMIT 100"
            runSQL(sqliteQuery)
        } else {
            sqliteQuery = "SELECT name, sql FROM sqlite_master WHERE type IN ('table','view') ORDER BY name"
            runSQL(sqliteQuery)
        }
    }

    private func listSQLiteTables(url: URL) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return [] }
        defer { sqlite3_close(db) }
        var tables: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    tables.append(String(cString: c))
                }
            }
        }
        sqlite3_finalize(stmt)
        return tables
    }

    private func runSQL(_ sql: String) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = tempURL else { return }
        guard !trimmed.isEmpty else { sqliteResult = ""; return }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqliteError = L10n.pick(zh: "无法打开数据库", en: "Unable to open database")
            return
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, trimmed, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqliteError = String(cString: sqlite3_errmsg(db))
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqliteError = nil
        let cols = Int(sqlite3_column_count(stmt))
        var lines: [String] = []
        if cols > 0 {
            var headers: [String] = []
            for i in 0..<cols {
                headers.append(sqlite3_column_name(stmt, Int32(i)).map { String(cString: $0) } ?? "col\(i)")
            }
            lines.append(headers.joined(separator: " | "))
            lines.append(String(repeating: "-", count: min(120, lines[0].count)))
        }
        var rowCount = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            rowCount += 1
            if rowCount > 500 { lines.append("… (超过 500 行，已截断)"); break }
            var values: [String] = []
            for i in 0..<cols {
                switch sqlite3_column_type(stmt, Int32(i)) {
                case SQLITE_NULL: values.append("NULL")
                case SQLITE_INTEGER: values.append(String(sqlite3_column_int64(stmt, Int32(i))))
                case SQLITE_FLOAT: values.append(String(sqlite3_column_double(stmt, Int32(i))))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, Int32(i)))
                    values.append("<BLOB \(n) bytes>")
                default:
                    if let c = sqlite3_column_text(stmt, Int32(i)) {
                        values.append(String(cString: c))
                    } else { values.append("") }
                }
            }
            lines.append(values.joined(separator: " | "))
        }
        if cols == 0 && lines.isEmpty {
            lines.append(L10n.pick(zh: "执行成功", en: "OK"))
        }
        sqliteResult = lines.joined(separator: "\n")
    }

    private func saveText() {
        do {
            try app.workspace.write(entry.path, data: Data(text.utf8))
            data = Data(text.utf8)
            savedNotice = L10n.pick(zh: "已保存", en: "Saved")
        } catch {
            savedNotice = L10n.pick(zh: "保存失败：\(error.localizedDescription)", en: "Save failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Web / QuickLook wrappers

private struct WebPreviewView: UIViewRepresentable {
    let html: String
    let baseURL: URL?

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if let baseURL {
            view.loadHTMLString(html, baseURL: baseURL)
        } else {
            view.loadHTMLString(html, baseURL: nil)
        }
    }
}

private struct QuickLookFileView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            PreviewItem(url: url)
        }
    }

    final class PreviewItem: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        init(url: URL) { self.previewItemURL = url }
    }
}
