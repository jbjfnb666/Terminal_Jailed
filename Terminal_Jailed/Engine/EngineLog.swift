import Foundation
import Observation

@Observable
final class EngineLog {
    static let shared = EngineLog()

    private(set) var lines: [String] = []
    private let limit = 240
    private static let formatterLock = NSLock()

    func add(_ message: String) {
        Self.formatterLock.lock()
        let stamp = Self.formatter.string(from: Date())
        Self.formatterLock.unlock()
        let line = "[\(stamp)] \(message)"
        NSLog("%@", line)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lines.append(line)
            if self.lines.count > self.limit {
                self.lines.removeFirst(self.lines.count - self.limit)
            }
        }
    }

    func clear() {
        DispatchQueue.main.async { [weak self] in
            self?.lines.removeAll()
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}
