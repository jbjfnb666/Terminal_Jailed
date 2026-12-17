import SwiftUI
import UIKit

struct SSHServerView: View {
    @Environment(AppState.self) private var app
    @State private var portText = ""
    @State private var passwordText = ""
    @State private var showPassword = false
    @State private var didLoad = false

    private let refreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                statusCard
                accessCard
                settingsCard
                notesCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Theme.bg.ignoresSafeArea())
        .onAppear {
            if !didLoad {
                didLoad = true
                portText = String(app.sshPort)
                passwordText = app.sshPassword
            }
            app.refreshSSH()
        }
        .onReceive(refreshTimer) { _ in
            app.refreshSSH()
        }
        .onChange(of: app.sshPort) { _, newValue in
            if portText.isEmpty { portText = String(newValue) }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.pick(zh: "SSH 服务器", en: "SSH Server"))
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.textPrimary)
                Text(L10n.pick(zh: "内置 libssh 进程内服务端 · SSH / SFTP", en: "Embedded in-process libssh server · SSH / SFTP"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            Circle()
                .fill(app.sshRunning ? Theme.mint : (app.sshStarting ? Theme.amber : Theme.red))
                .frame(width: 10, height: 10)
                .shadow(color: (app.sshRunning ? Theme.mint : Theme.red).opacity(0.6), radius: 5)
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(app.sshRunning
                      ? L10n.pick(zh: "运行中", en: "Running")
                      : (app.sshStarting ? L10n.pick(zh: "启动中…", en: "Starting…") : L10n.pick(zh: "已停止", en: "Stopped")),
                      systemImage: app.sshRunning ? "checkmark.shield.fill" : "shield.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(app.sshRunning ? Theme.mint : Theme.textSecondary)
                Spacer()
                if app.sshRunning {
                    Text("PORT \(app.sshPort)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Theme.mint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Theme.mint.opacity(0.12)))
                }
            }
            Text(app.sshURL.isEmpty ? L10n.pick(zh: "启动后显示连接地址", en: "Connection address appears after start") : app.sshURL)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
            if !app.sshError.isEmpty {
                Text(app.sshError)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.red)
            }
            HStack(spacing: 9) {
                if app.sshRunning {
                    Button {
                        app.restartSSH(port: Int(portText))
                    } label: {
                        Label(L10n.pick(zh: "重启", en: "Restart"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    Button(role: .destructive) {
                        app.stopSSH()
                    } label: {
                        Label(L10n.pick(zh: "停止", en: "Stop"), systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        app.startSSH(port: Int(portText))
                    } label: {
                        Label(L10n.pick(zh: "启动 SSH 服务器", en: "Start SSH Server"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(app.sshStarting)
                }
                Spacer()
                if !app.sshURL.isEmpty {
                    Button {
                        UIPasteboard.general.string = app.sshURL
                        app.banner = L10n.pick(zh: "已复制 SSH 地址", en: "SSH address copied")
                    } label: {
                        Label(L10n.pick(zh: "复制", en: "Copy"), systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                }
            }
            if let banner = app.banner {
                Text(banner)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.mint)
            }
        }
        .card(radius: 16, padding: 14)
    }

    private var accessCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(L10n.pick(zh: "连接信息", en: "Connection"), systemImage: "person.2")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            infoRow(L10n.pick(zh: "用户", en: "Users"), "mobile / root / terminal_jailed")
            infoRow(L10n.pick(zh: "密码", en: "Password"), app.sshPassword)
            infoRow("SSH", "ssh -p \(app.sshPort) mobile@<\(L10n.pick(zh: "设备 IP", en: "device IP"))>")
            infoRow("SFTP", "sftp -P \(app.sshPort) mobile@<\(L10n.pick(zh: "设备 IP", en: "device IP"))>")
            infoRow(L10n.pick(zh: "SFTP 根目录", en: "SFTP root"), "~/Documents")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 16, padding: 14)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.pick(zh: "服务器设置", en: "Server Settings"), systemImage: "gearshape")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            HStack(spacing: 8) {
                Text(L10n.pick(zh: "端口", en: "Port"))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                TextField("2222", text: $portText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.35)))
                    .frame(width: 92)
                Spacer()
                Button(L10n.pick(zh: "应用端口", en: "Apply Port")) {
                    if let port = Int(portText), port > 0, port < 65536 {
                        if app.sshRunning { app.restartSSH(port: port) } else { PeakSSHServerSetPort(port); app.refreshSSH() }
                    }
                }
                .font(.system(size: 10.5, weight: .semibold))
                .buttonStyle(.bordered)
            }
            HStack(spacing: 8) {
                Text(L10n.pick(zh: "密码", en: "Password"))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                Group {
                    if showPassword {
                        TextField("alpine", text: $passwordText)
                    } else {
                        SecureField("alpine", text: $passwordText)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.35)))
                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                Button(L10n.pick(zh: "保存", en: "Save")) {
                    app.setSSHPassword(passwordText)
                    app.banner = L10n.pick(zh: "SSH 密码已更新", en: "SSH password updated")
                }
                .font(.system(size: 10.5, weight: .semibold))
                .buttonStyle(.bordered)
            }
        }
        .card(radius: 16, padding: 14)
    }

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.pick(zh: "说明", en: "Notes"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(L10n.pick(zh: "• SSH/SFTP 服务在 App 进程内运行，退出 App 后停止。\n• 需要同一局域网并允许本地网络权限。\n• 默认密码 alpine，建议修改后再使用；请仅在可信网络中使用。\n• SSH 使用与终端相同的 a-Shell 运行时和当前安装的 App 容器；支持 SFTP 浏览 Documents。",
                             en: "• The SSH/SFTP server runs inside the App process and stops when the App exits.\n• Requires the same LAN and Local Network permission.\n• Default password is alpine; change it before use and only use on trusted networks.\n• SSH shares the same a-Shell runtime and current App container as the terminal; SFTP browses Documents."))
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 16, padding: 14)
    }
}
