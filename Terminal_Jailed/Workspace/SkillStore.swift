import Foundation
import Observation

struct Skill: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let content: String
    var enabled: Bool
    let path: String
}

@MainActor
@Observable
final class SkillStore {
    private(set) var skills: [Skill] = []
    private let enabledKey = "terminal_jailed.skills.enabled"
    private var enabledIDs: Set<String>

    init() {
        enabledIDs = Set(UserDefaults.standard.stringArray(forKey: enabledKey) ?? [])
        load()
    }

    var directory: URL {
        ModelStore.documentsDirectory.appendingPathComponent("Skills", isDirectory: true)
    }

    var enabledSkills: [Skill] {
        skills.filter { $0.enabled }
    }

    func load() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = (try? fm.contentsOfDirectory(at: directory,
                                                 includingPropertiesForKeys: [.contentModificationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        skills = files
            .filter { $0.pathExtension.lowercased() == "md" }
            .compactMap { url -> Skill? in
                guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let parsed = Self.parse(raw, fallbackName: url.deletingPathExtension().lastPathComponent)
                let id = url.lastPathComponent
                return Skill(id: id,
                             name: parsed.name,
                             description: parsed.description,
                             content: parsed.content,
                             enabled: enabledIDs.contains(id),
                             path: url.path)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func toggle(_ skill: Skill) {
        if enabledIDs.contains(skill.id) {
            enabledIDs.remove(skill.id)
        } else {
            enabledIDs.insert(skill.id)
        }
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
        load()
    }

    func importSkill(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var destination = directory.appendingPathComponent(url.lastPathComponent)
            var suffix = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                let base = url.deletingPathExtension().lastPathComponent
                destination = directory.appendingPathComponent("\(base)-\(suffix).md")
                suffix += 1
            }
            try FileManager.default.copyItem(at: url, to: destination)
            load()
            if let skill = skills.first(where: { $0.path == destination.path }) {
                if !enabledIDs.contains(skill.id) { toggle(skill) }
            }
        } catch {
            NSLog("Skill import failed: %@", error.localizedDescription)
        }
    }

    func remove(_ skill: Skill) {
        try? FileManager.default.removeItem(atPath: skill.path)
        enabledIDs.remove(skill.id)
        UserDefaults.standard.set(Array(enabledIDs), forKey: enabledKey)
        load()
    }

    func skill(named name: String) -> Skill? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return skills.first {
            $0.name.lowercased() == needle ||
            $0.id.lowercased() == needle ||
            $0.id.lowercased().replacingOccurrences(of: ".md", with: "") == needle ||
            $0.name.lowercased().contains(needle)
        }
    }

    func systemPromptFragment(maxChars: Int = 8_000) -> String {
        let enabled = enabledSkills
        guard !enabled.isEmpty else { return "" }
        var out = "\n\n[已加载的 Skills]\n"
        for skill in enabled {
            let block = "\n## \(skill.name)\n\(skill.content)\n"
            if out.count + block.count > maxChars {
                out += "\n（其余 Skill 因长度限制未注入；可用 load_skill 工具按需加载）"
                break
            }
            out += block
        }
        return out
    }

    // MARK: - Frontmatter

    private static func parse(_ raw: String, fallbackName: String) -> (name: String, description: String, content: String) {
        var name = fallbackName
        var description = ""
        var content = raw
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("---") {
            let afterFirst = raw.dropFirst(3)
            if let endRange = afterFirst.range(of: "\n---") {
                let front = String(afterFirst[..<endRange.lowerBound])
                content = String(afterFirst[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                for line in front.split(separator: "\n") {
                    let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = parts[1].trimmingCharacters(in: .whitespaces)
                    if key == "name" { name = value }
                    if key == "description" { description = value }
                }
            }
        }
        if description.isEmpty {
            description = content
                .split(separator: "\n")
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map(String.init) ?? "本地 Skill"
        }
        return (name, String(description.prefix(240)), content)
    }
}
