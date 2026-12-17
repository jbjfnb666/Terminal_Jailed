import Foundation
import SwiftUI
import UIKit
import UserNotifications
import Observation

extension Notification.Name {
    static let peakDebugPairingFinished = Notification.Name("Terminal_Jailed.debugPairingFinished")
}

/// 本机调试桥：驱动内嵌 BariStore Python 模块完成本机配对、回环 VPN 检测，
/// 以及 Xcode devicectl 风格的本机调试命令（调用设备 RSD 服务）。
@MainActor
@Observable
final class DebugBridge {
    static let shared = DebugBridge()

    // MARK: 配对状态
    var isPairing = false
    var pairState = "idle"          // idle / starting / announcing / connected / code / wrong / paired / failed / cancelled
    var pairCode = ""
    var pairTries = 0
    var pairError = ""
    var pairPeer = ""
    var pairLocalNetworkOK = true
    var pairWaitHint = ""

    // MARK: 配对记录
    var paired = false
    var peerName = ""
    var peerModel = ""
    var peerUDID = ""
    var pairingFile = ""
    var exportFile = ""
    var loadingPairInfo = false

    // MARK: VPN / 连接状态
    var statusLoading = false
    var wifiJoined = false
    var wifiText = ""
    var vpnText = ""
    var loopbackOK = false
    var routeText = ""
    var lastStatusAt: Date?
    var actionMessage: String?

    private var pairPollTask: Task<Void, Never>?
    private var pairRunTask: Task<Void, Never>?
    private var notifiedCode = ""
    private var cancelRequested = false

    var docsPath: String { ModelStore.documentsDirectory.path }
    var bariHome: String { docsPath + "/.baristore" }
    var statusPath: String { bariHome + "/peak-pair-status.json" }
    var cancelPath: String { bariHome + "/peak-pair-cancel" }
    var scriptPath: String { Bundle.main.bundlePath + "/peak_bari.py" }
    var publicPairingFile: String { docsPath + "/BariStore/pairing.plist" }

    private init() {}

    private func ensureDirs() {
        try? FileManager.default.createDirectory(atPath: bariHome, withIntermediateDirectories: true)
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func pythonCommand(_ args: [String]) -> String {
        (["python3", Self.shellQuote(scriptPath)] + args.map(Self.shellQuote)).joined(separator: " ")
    }

    func runPython(_ args: [String], timeout: TimeInterval = 60) async -> String {
        #if TERMINAL_JAILED_DEVELOPER
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            return "调试脚本缺失：peak_bari.py 未打包进 App"
        }
        guard AShellBridge.shared.isAvailable else {
            return "a-Shell Python 运行时不可用"
        }
        return await AShellBridge.shared.run(pythonCommand(args), cwd: docsPath, timeout: timeout)
        #else
        return "本机调试功能仅在 Developer 版本提供"
        #endif
    }

    // MARK: - 刷新

    func refreshAll() async {
        await refreshPairInfo()
        await refreshStatus()
    }

    func refreshPairInfo() async {
        loadingPairInfo = true
        defer { loadingPairInfo = false }
        let output = await runPython(["pairinfo", "--json"], timeout: 15)
        guard let object = Self.lastJSONObject(in: output) else { return }
        paired = (object["paired"] as? Bool) ?? false
        pairingFile = object["pairing_file"] as? String ?? ""
        exportFile = object["export_file"] as? String ?? ""
        if let peer = object["peer"] as? [String: Any] {
            peerName = peer["name"] as? String ?? ""
            peerModel = peer["model"] as? String ?? ""
            peerUDID = peer["udid"] as? String ?? ""
        } else {
            peerName = ""; peerModel = ""; peerUDID = ""
        }
    }

    func refreshStatus() async {
        statusLoading = true
        defer { statusLoading = false }
        let output = await runPython(["status"], timeout: 20)
        guard let object = Self.lastJSONObject(in: output) else {
            let reason = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reason.isEmpty { actionMessage = "状态检测失败：\(reason.prefix(200))" }
            return
        }
        applyStatus(object)
    }

    private func applyStatus(_ object: [String: Any]) {
        wifiJoined = (object["wifi_joined"] as? Bool) ?? false
        if let wifi = object["wifi"] as? [String: Any] {
            let addr = wifi["addr"] as? String ?? ""
            let iface = wifi["iface"] as? String ?? ""
            wifiText = addr.isEmpty ? "已连接" : "\(addr) · \(iface)"
        } else {
            wifiText = wifiJoined ? "已连接" : "未连接"
        }
        if let vpn = object["vpn"] as? [String: Any] {
            let iface = vpn["iface"] as? String ?? "utun"
            let addr = vpn["addr"] as? String ?? ""
            let peer = vpn["peer"] as? String ?? ""
            vpnText = peer.isEmpty ? "\(iface) · \(addr)" : "\(iface) · \(addr) → \(peer)"
        } else {
            vpnText = "未检测到回环 VPN 隧道"
        }
        loopbackOK = (object["loopback"] as? Bool) ?? false
        routeText = object["route"] as? String ?? ""
        if let pairedValue = object["paired"] as? Bool {
            paired = pairedValue
            if let peer = object["peer"] as? [String: Any] {
                peerName = peer["name"] as? String ?? peerName
                peerModel = peer["model"] as? String ?? peerModel
                peerUDID = peer["udid"] as? String ?? peerUDID
            }
        }
        if let pairingFileValue = object["pairing_file"] as? String, !pairingFileValue.isEmpty {
            pairingFile = pairingFileValue
        }
        if isPairing, let ps = object["pair_status"] as? [String: Any] {
            applyPairStatus(ps)
        }
        lastStatusAt = Date()
    }

    // MARK: - 本地配对

    func startPairing() {
        #if TERMINAL_JAILED_DEVELOPER
        guard !isPairing else { return }
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            actionMessage = "调试脚本缺失：peak_bari.py 未打包进 App"
            return
        }
        guard AShellBridge.shared.isAvailable else {
            actionMessage = "a-Shell Python 运行时不可用，无法启动本机配对"
            return
        }
        ensureDirs()
        try? FileManager.default.removeItem(atPath: statusPath)
        try? FileManager.default.removeItem(atPath: cancelPath)
        cancelRequested = false
        notifiedCode = ""
        pairState = "starting"
        pairCode = ""
        pairError = ""
        pairPeer = ""
        pairTries = 0
        pairLocalNetworkOK = true
        isPairing = true
        actionMessage = nil
        PairingGuard.requestNotificationPermission()
        PeakPiPController.shared.startForPairing(detail: "本机配对中 · 请前往 设置 › 开发者模式")
        let args = ["pair", "--name", "Terminal_Jailed", "--status", statusPath, "--cancel", cancelPath, "--wait", "300"]
        let command = pythonCommand(args)
        EngineLog.shared.add("PAIR start")
        pairRunTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await AShellBridge.shared.run(command, cwd: self.docsPath, timeout: 330)
            self.finishPairingRun(result)
        }
        pairPollTask?.cancel()
        pairPollTask = Task { @MainActor [weak self] in
            while let self, self.isPairing, !Task.isCancelled {
                self.readPairStatusFile()
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
        #else
        actionMessage = "本机配对仅在 Developer 版本提供"
        #endif
    }

    func cancelPairing() {
        guard isPairing else { return }
        cancelRequested = true
        pairState = "cancelling"
        ensureDirs()
        try? "cancel".write(toFile: cancelPath, atomically: true, encoding: .utf8)
        EngineLog.shared.add("PAIR cancel requested")
    }

    private func readPairStatusFile() {
        guard let data = FileManager.default.contents(atPath: statusPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        applyPairStatus(object)
    }

    private func applyPairStatus(_ object: [String: Any]) {
        let state = object["state"] as? String ?? pairState
        let code = object["code"] as? String ?? ""
        let tries = (object["tries"] as? NSNumber)?.intValue ?? 0
        let error = object["error"] as? String ?? ""
        let peer = object["peer"] as? String ?? ""
        if state == "cancelling" && !cancelRequested {
            // ignore stale file
        }
        pairState = state
        pairCode = code
        pairTries = tries
        if !peer.isEmpty { pairPeer = peer }
        if let local = object["local_network"] as? Bool { pairLocalNetworkOK = local }
        if !error.isEmpty && state != "announcing" && state != "connected" && state != "code" {
            pairError = error
        } else if state == "announcing" || state == "connected" || state == "code" {
            if !error.isEmpty {
                pairError = error
            } else if state == "code" {
                pairError = ""
            }
        }
        PeakPiPController.shared.updatePairingCode(code, state: state, detail: error)
        if state == "code", !code.isEmpty, code != notifiedCode {
            notifiedCode = code
            UIPasteboard.general.string = code
            PairingGuard.notifyPairCode(code)
            EngineLog.shared.add("PAIR code issued")
        }
    }

    private func finishPairingRun(_ result: String) {
        readPairStatusFile()
        if cancelRequested {
            pairState = "cancelled"
            pairError = "已取消配对"
        } else if pairState == "starting" || pairState == "announcing" || pairState == "connected" || pairState == "code" {
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("PAIRED") {
                pairState = "paired"
            } else {
                pairState = "failed"
                pairError = trimmed.isEmpty ? "配对进程已退出" : String(trimmed.suffix(260))
            }
        } else if pairState == "failed" && pairError.isEmpty {
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { pairError = String(trimmed.suffix(260)) }
        }
        isPairing = false
        pairPollTask?.cancel()
        pairPollTask = nil
        pairRunTask = nil
        PairingGuard.removePairNotification()
        EngineLog.shared.add("PAIR finished state=\(pairState) peer=\(pairPeer)")
        PeakPiPController.shared.stop()
        NotificationCenter.default.post(name: .peakDebugPairingFinished, object: nil)
        if pairState == "paired" {
            actionMessage = "配对成功：\(pairPeer.isEmpty ? "iOS 设备" : pairPeer)"
            Task { @MainActor [weak self] in
                await self?.refreshAll()
            }
        } else if pairState == "failed" && pairError.isEmpty {
            pairError = "配对失败，请检查 Wi-Fi、本地网络权限与开发者模式后重试"
        }
    }

    func deletePairing() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let output = await self.runPython(["deletepair"], timeout: 15)
            self.actionMessage = output.trimmingCharacters(in: .whitespacesAndNewlines)
            self.pairState = "idle"
            self.pairCode = ""
            self.pairError = ""
            await self.refreshAll()
        }
    }

    // MARK: - 回环 VPN 辅助

    func openClashMiProfile() {
        let raw = "clashmi://install-config?url=https%3A%2F%2Fbarismd.github.io%2FBariStore%2Floopback.yaml&name=BariStore"
        guard let url = URL(string: raw) else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                Task { @MainActor in
                    self?.actionMessage = "无法打开 Clash Mi（未安装或 URL Scheme 不可用）；可复制配置链接后手动导入。"
                }
            }
        }
    }

    func openLocalDevVPN() {
        let schemes = ["localdevvpn://", "LocalDevVPN://"]
        openFirstAvailable(schemes: schemes, index: 0, failureMessage: "无法直接打开 LocalDevVPN（未安装或没有 URL Scheme）。请手动打开 LocalDevVPN 并连接；连接后回到本页点「检测回环 VPN」。")
    }

    private func openFirstAvailable(schemes: [String], index: Int, failureMessage: String) {
        guard index < schemes.count, let url = URL(string: schemes[index]) else {
            actionMessage = failureMessage
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                Task { @MainActor in
                    self?.openFirstAvailable(schemes: schemes, index: index + 1, failureMessage: failureMessage)
                }
            }
        }
    }

    func openClashMi() {
        guard let url = URL(string: "clashmi://") else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                Task { @MainActor in self?.actionMessage = "未安装 Clash Mi。若已安装 LocalDevVPN，可点「打开 LocalDevVPN」并连接；也可使用 Karing 等同配置回环 VPN。" }
            }
        }
    }

    func copyLoopbackURL() {
        UIPasteboard.general.string = "https://barismd.github.io/BariStore/loopback.yaml"
        actionMessage = "已复制回环 VPN 配置链接（clashmi://install-config 或手动导入）"
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func copyLoopbackYAML() {
        let path = Bundle.main.bundlePath + "/loopback.yaml"
        if let text = try? String(contentsOfFile: path, encoding: .utf8) {
            UIPasteboard.general.string = text
            actionMessage = "已复制 loopback.yaml 配置内容"
        } else {
            copyLoopbackURL()
        }
    }

    // MARK: - 工具

    nonisolated static func lastJSONObject(in output: String) -> [String: Any]? {
        for line in output.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
        }
        return nil
    }
}

/// 通知权限与配对码通知。
enum PairingGuard {
    static func requestNotificationPermission() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notifyPairCode(_ code: String) {
        let content = UNMutableNotificationContent()
        content.title = "Terminal_Jailed 本机配对码"
        content.body = "前往 设置 → 隐私与安全性 → 开发者模式 →「与 Terminal_Jailed 配对」，输入配对码：\(code)（已复制到剪贴板）"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "terminal_jailed-pair-code", content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ["terminal_jailed-pair-code"])
        center.add(request)
    }

    static func removePairNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["terminal_jailed-pair-code"])
        center.removeDeliveredNotifications(withIdentifiers: ["terminal_jailed-pair-code"])
    }
}
