import Foundation

/// Builds the jailbreak-style mini root environment under Documents/root:
/// - root/usr/bin with symlinks for every executable command
/// - root/bin, root/sbin, root/usr/sbin pointer directories
/// - root/usr/lib, root/usr/include, root/usr/share, root/usr/libexec with dependency links
/// - top-level symlinks to every directory reachable via Hotd0g / worse_query
enum MicroEnvironment {
    static let escapeLinks: [(name: String, path: String)] = [
        ("Applications", "/private/var/mobile/Containers/Data/Application"),
        ("AppGroups", "/private/var/mobile/Containers/Shared/AppGroup"),
        ("ContainersShared", "/private/var/mobile/Containers/Shared"),
        ("Media", "/private/var/mobile/Media"),
        ("MobileLibrary", "/private/var/mobile/Library"),
        ("SystemData", "/private/var/containers/Data/System"),
        ("SystemGroups", "/private/var/containers/Shared/SystemGroup")
    ]

    @discardableResult
    static func ensure() -> String {
        let fm = FileManager.default
        let root = PeakCommandPaths.workspacePath
        let bundle = PeakCommandPaths.bundlePath
        let docs = PeakCommandPaths.documentsPath
        let lib = PeakCommandPaths.libraryPath
        let rootURL = URL(fileURLWithPath: root)
        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dirURL = rootURL
        try? dirURL.setResourceValues(values)

        for dir in ["usr/bin", "usr/lib", "usr/include", "usr/libexec", "usr/share", "etc", "tmp", "var/tmp"] {
            try? fm.createDirectory(atPath: root + "/" + dir, withIntermediateDirectories: true)
        }
        // /var/jb-like bin directories. root/usr/bin is the real directory; the others point to it.
        ensureSymlink(root + "/bin", target: "usr/bin")
        ensureSymlink(root + "/sbin", target: "usr/bin")
        ensureSymlink(root + "/usr/sbin", target: "bin")
        // root/Library mirrors the app's Library (Python/site-packages/headers etc.)
        ensureSymlink(root + "/Library", target: bundle + "/Library")
        ensureSymlink(root + "/AppBundle", target: bundle)

        // 1. All command entries linked into root/usr/bin
        let sources = [
            docs + "/bin",
            lib + "/bin",
            docs + "/.terminal/bin",
            docs + "/perl5/bin",
            bundle + "/bin",
            bundle + "/Library/bin",
            bundle + "/npm/bin",
            bundle + "/node_modules/.bin",
            bundle + "/PkgSeed/Documents/bin"
        ]
        var seen = Set<String>()
        var linked = 0
        for source in sources {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: source, isDirectory: &isDir), isDir.boolValue,
                  let names = try? fm.contentsOfDirectory(atPath: source) else { continue }
            for name in names.sorted() {
                if name.hasPrefix(".") || seen.contains(name) { continue }
                seen.insert(name)
                let src = source + "/" + name
                let link = root + "/usr/bin/" + name
                if setSymlink(link, to: src) { linked += 1 }
            }
        }
        // 2. Libraries / headers / share dependencies
        var seenLibs = Set<String>()
        let libSources = [bundle + "/Library/lib", bundle + "/Frameworks"]
        for source in libSources {
            guard let names = try? fm.contentsOfDirectory(atPath: source) else { continue }
            for name in names.sorted() {
                if name.hasPrefix(".") || seenLibs.contains(name) { continue }
                seenLibs.insert(name)
                _ = setSymlink(root + "/usr/lib/" + name, to: source + "/" + name)
            }
        }
        if let names = try? fm.contentsOfDirectory(atPath: bundle + "/Library/include") {
            for name in names.sorted() where !name.hasPrefix(".") {
                _ = setSymlink(root + "/usr/include/" + name, to: bundle + "/Library/include/" + name)
            }
        }
        if let names = try? fm.contentsOfDirectory(atPath: bundle + "/Library/share") {
            for name in names.sorted() where !name.hasPrefix(".") {
                _ = setSymlink(root + "/usr/share/" + name, to: bundle + "/Library/share/" + name)
            }
        }
        if fm.fileExists(atPath: bundle + "/man") {
            _ = setSymlink(root + "/usr/share/man", to: bundle + "/man")
        }
        if let names = try? fm.contentsOfDirectory(atPath: bundle + "/Library/libexec") {
            for name in names.sorted() where !name.hasPrefix(".") {
                _ = setSymlink(root + "/usr/libexec/" + name, to: bundle + "/Library/libexec/" + name)
            }
        }
        // 3. Escape directory links (Hotd0g + worse_query reachable roots)
        var escapeLinked = 0
        for item in escapeLinks {
            if setSymlink(root + "/" + item.name, to: item.path) {
                escapeLinked += 1
            }
        }
        // 4. Guide
        let guide = guideText(linkedCommands: linked, escapeLinked: escapeLinked)
        let guidePath = root + "/README.txt"
        if ((try? String(contentsOfFile: guidePath, encoding: .utf8)) ?? "") != guide {
            try? guide.write(toFile: guidePath, atomically: true, encoding: .utf8)
        }
        return root
    }

    /// Returns true when link is a symlink (created/updated) pointing to target.
    @discardableResult
    private static func setSymlink(_ link: String, to target: String) -> Bool {
        let fm = FileManager.default
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link) {
            if existing == target { return true }
            try? fm.removeItem(atPath: link)
            let parent = (link as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            return (try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)) != nil
        }
        if fm.fileExists(atPath: link) {
            // Keep user's real files/directories.
            return false
        }
        let parent = (link as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        return (try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)) != nil
    }

    private static func ensureSymlink(_ link: String, target: String) {
        let fm = FileManager.default
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link) {
            if existing == target { return }
            try? fm.removeItem(atPath: link)
        } else if fm.fileExists(atPath: link) {
            // If an empty real directory was pre-created, replace only if empty.
            if let contents = try? fm.contentsOfDirectory(atPath: link), contents.isEmpty {
                try? fm.removeItem(atPath: link)
            } else {
                return
            }
        }
        let parent = (link as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: target)
    }

    static func guideText(linkedCommands: Int, escapeLinked: Int) -> String {
        let root = PeakCommandPaths.workspacePath
        return """
        Terminal_Jailed micro root environment / 微型 root 环境
        ======================================================
        Default root / 默认目录: \(root)

        Layout / 目录结构:
          bin -> usr/bin          sbin -> usr/bin          usr/sbin -> bin
          usr/bin/     \(linkedCommands) command symlinks / 个命令快捷链接（指向 App 内全部可执行命令）
          usr/lib/     libraries & Frameworks links / 依赖库与 Frameworks 快捷链接
          usr/include/ header links / 头文件快捷链接
          usr/share/   shared data & man links / 共享数据与 man 快捷链接
          Library -> app Library (Python etc.) / App 内 Library（Python 等）
          AppBundle -> current app bundle / 当前 App 本体

        Escape directory links / 漏洞可访问目录快捷链接（\(escapeLinked)）:
          Applications -> /private/var/mobile/Containers/Data/Application  (Hotd0g / worse_query)
          AppGroups -> /private/var/mobile/Containers/Shared/AppGroup
          ContainersShared -> /private/var/mobile/Containers/Shared
          Media -> /private/var/mobile/Media
          MobileLibrary -> /private/var/mobile/Library
          SystemData -> /private/var/containers/Data/System  (worse_query)
          SystemGroups -> /private/var/containers/Shared/SystemGroup  (worse_query)

        Type `help` for common commands, `helpall` for every available command. / 输入 help 查看常用命令，输入 helpall 输出全部可用命令。
        """
    }
}
