import Foundation
import SwiftUI
import Observation
import UIKit

enum AppTab: String, CaseIterable, Identifiable {
    case terminal
    case files
    case ssh
    case exploits

    var id: String { rawValue }

    var title: String {
        switch self {
        case .terminal: return L10n.pick(zh: "终端", en: "Terminal")
        case .files: return L10n.pick(zh: "文件", en: "Files")
        case .ssh: return "SSH"
        case .exploits: return L10n.pick(zh: "漏洞", en: "Exploits")
        }
    }

    var icon: String {
        switch self {
        case .terminal: return "terminal"
        case .files: return "folder"
        case .ssh: return "network"
        case .exploits: return "exclamationmark.shield"
        }
    }
}

@MainActor
final class TerminalWindow: Identifiable {
    let id = UUID()
    let session: TerminalSession
    let createdAt = Date()

    init(session: TerminalSession) {
        self.session = session
    }
}

@MainActor
@Observable
final class AppState {
    let workspace = WorkspaceManager()
    let skills = SkillStore()

    var selectedTab: AppTab = .terminal
    private(set) var windows: [TerminalWindow] = []
    var activeWindowID: UUID?
    var banner: String?

    // SSH server state
    var sshRunning = false
    var sshStarting = false
    var sshStatus = ""
    var sshURL = ""
    var sshError = ""
    var sshPort: Int = 2222
    var sshPassword: String = UserDefaults.standard.string(forKey: "TerminalJailedSSHPassword") ?? "alpine"

    // Exploit state
    var exploitChecking = false
    var exploitLastChecked: Date?

    init() {
        L10n.install()
        ModelStore.prepare()
        createWindow()
        // 自动化测试/截图可用启动环境变量指定初始标签页，例如 TERMINAL_JAILED_TAB=ssh
        if let requested = ProcessInfo.processInfo.environment["TERMINAL_JAILED_TAB"]?.lowercased(),
           let tab = AppTab.allCases.first(where: { $0.rawValue.lowercased() == requested }) {
            selectedTab = tab
        }
        refreshSSH()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self else { return }
            self.startSSHIfNeeded()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            self.runExploitChecks()
        }
    }

    var activeWindow: TerminalWindow? {
        if let id = activeWindowID, let win = windows.first(where: { $0.id == id }) { return win }
        return windows.first
    }

    var activeSession: TerminalSession? { activeWindow?.session }

    @discardableResult
    func createWindow() -> TerminalWindow {
        let session = TerminalSession(workspace: workspace, skills: skills)
        session.syncWorkingDirectory()
        let window = TerminalWindow(session: session)
        windows.append(window)
        activeWindowID = window.id
        selectedTab = .terminal
        Task { @MainActor in
            await session.runStartup()
        }
        return window
    }

    func closeWindow(_ id: UUID) {
        guard let index = windows.firstIndex(where: { $0.id == id }) else { return }
        let win = windows[index]
        if win.session.busy { win.session.interruptCurrent() }
        windows.remove(at: index)
        if windows.isEmpty {
            createWindow()
        } else if activeWindowID == id {
            let nextIndex = min(index, windows.count - 1)
            activeWindowID = windows[nextIndex].id
        }
    }

    func selectWindow(_ id: UUID) {
        activeWindowID = id
    }

    func windowNumber(_ id: UUID) -> Int {
        (windows.firstIndex(where: { $0.id == id }) ?? 0) + 1
    }

    // MARK: - SSH server

    func refreshSSH() {
        sshRunning = PeakSSHServerIsRunning()
        sshPort = Int(PeakSSHServerPort())
        sshURL = PeakSSHServerURL()
        sshStatus = PeakSSHServerStatusText()
        if sshRunning { sshError = "" }
    }

    func startSSHIfNeeded() {
        refreshSSH()
        if !sshRunning && !sshStarting {
            startSSH()
        }
    }

    func startSSH(port: Int? = nil) {
        guard !sshStarting else { return }
        if let port, port > 0 {
            PeakSSHServerSetPort(port)
            sshPort = port
        }
        sshStarting = true
        sshError = ""
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = AShellBridge.shared.isAvailable
            let ok = PeakSSHServerStart()
            let url = PeakSSHServerURL()
            let err = PeakSSHServerLastError() ?? ""
            let status = PeakSSHServerStatusText()
            let currentPort = Int(PeakSSHServerPort())
            DispatchQueue.main.async {
                guard let self else { return }
                self.sshStarting = false
                self.sshRunning = ok && PeakSSHServerIsRunning()
                self.sshURL = url
                self.sshError = ok ? "" : err
                self.sshStatus = status
                self.sshPort = currentPort
                MicroEnvironment.ensure()
                EngineLog.shared.add("SSH \(self.sshRunning ? "started" : "failed") · \(url)\(self.sshError.isEmpty ? "" : " · \(self.sshError)")")
            }
        }
    }

    func stopSSH() {
        PeakSSHServerStop()
        sshRunning = false
        sshError = ""
        refreshSSH()
        EngineLog.shared.add("SSH stopped")
    }

    func restartSSH(port: Int? = nil) {
        guard !sshStarting else { return }
        PeakSSHServerStop()
        sshRunning = false
        startSSH(port: port)
    }

    func setSSHPassword(_ password: String) {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sshPassword = trimmed
        UserDefaults.standard.set(trimmed, forKey: "TerminalJailedSSHPassword")
    }

    // MARK: - Exploits (Hotd0g + worse_query)

    func runExploitChecks() {
        exploitChecking = true
        workspace.reconnectHotd0g()
        workspace.testWorseQuery()
        workspace.prepareRoots()
        exploitChecking = false
        exploitLastChecked = Date()
        writeExploitStatus()
    }

    private func writeExploitStatus() {
        let path = ModelStore.documentsDirectory.appendingPathComponent("exploit_status.txt")
        let text = """
        updated=\(ISO8601DateFormatter().string(from: Date()))
        tier=\(workspace.tier.title)
        hotd0g=\(workspace.hotd0gStatus)
        worse_query=\(workspace.worseQueryStatus)
        summary=\(workspace.engineSummary)
        roots=\(workspace.roots.map { "\($0.name) [\($0.engine.label)] \($0.path) ro=\($0.readOnly)" }.joined(separator: " | "))
        """
        try? text.write(to: path, atomically: true, encoding: .utf8)
    }
}
