import Foundation

/// Minimal documents-directory helper used by the terminal/workspace components.
enum ModelStore {
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func prepare() {
        try? FileManager.default.createDirectory(at: documentsDirectory.appendingPathComponent("Workspace", isDirectory: true),
                                                 withIntermediateDirectories: true)
    }

    static func freeDiskBytes() -> Int64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}
