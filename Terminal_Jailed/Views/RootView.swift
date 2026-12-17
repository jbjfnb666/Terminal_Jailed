import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch app.selectedTab {
                case .terminal:
                    terminalWorkspace
                case .files:
                    FileManagerView()
                case .ssh:
                    SSHServerView()
                case .exploits:
                    ExploitsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomBar
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    // MARK: - Terminal workspace (NewTerm-style windows)

    private var terminalWorkspace: some View {
        VStack(spacing: 0) {
            appHeader
            windowTabs
            if let window = app.activeWindow {
                TerminalView(session: window.session)
                    .id(window.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "terminal")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Theme.textTertiary)
                    Button(L10n.pick(zh: "新建终端窗口", en: "New Terminal Window")) {
                        app.createWindow()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.black)
    }

    private var appHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.mint)
            Text("Terminal Jailed")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
            Text("a-Shell")
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.white.opacity(0.06)))
            Spacer()
            if app.sshRunning {
                HStack(spacing: 4) {
                    Circle().fill(Theme.mint).frame(width: 6, height: 6)
                    Text("SSH :\(app.sshPort)")
                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.mint)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Theme.mint.opacity(0.10)))
            }
            Button {
                app.createWindow()
            } label: {
                Label(L10n.pick(zh: "新窗口", en: "New"), systemImage: "plus.square.on.square")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.mint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.mint.opacity(0.12)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(white: 0.07))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }

    private var windowTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(app.windows.enumerated()), id: \.element.id) { index, window in
                    let active = app.activeWindowID == window.id
                    HStack(spacing: 5) {
                        Button {
                            app.selectWindow(window.id)
                        } label: {
                            HStack(spacing: 5) {
                                if window.session.busy {
                                    ProgressView().controlSize(.mini).tint(Theme.amber)
                                } else {
                                    Circle()
                                        .fill(active ? Theme.mint : Theme.textTertiary)
                                        .frame(width: 5, height: 5)
                                }
                                Text("\(L10n.pick(zh: "终端", en: "Term")) \(index + 1)")
                                    .font(.system(size: 10, weight: active ? .bold : .medium, design: .monospaced))
                                    .foregroundStyle(active ? Theme.textPrimary : Theme.textSecondary)
                                Text(window.session.prompt)
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 90, alignment: .leading)
                            }
                            .padding(.leading, 8)
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        Button {
                            app.closeWindow(window.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(active ? Theme.textSecondary : Theme.textTertiary)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.pick(zh: "关闭窗口", en: "Close window"))
                    }
                    .padding(.trailing, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(active ? Theme.mint.opacity(0.10) : Color.white.opacity(0.035))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(active ? Theme.mint.opacity(0.45) : Theme.hairline, lineWidth: 1)
                    )
                }
                Button {
                    app.createWindow()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.mint)
                        .frame(width: 30, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.mint.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.pick(zh: "新建窗口", en: "New window"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .background(Color(white: 0.055))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }

    // MARK: - Bottom navigation

    private var bottomBar: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    app.selectedTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 15, weight: app.selectedTab == tab ? .semibold : .regular))
                        Text(tab.title)
                            .font(.system(size: 9, weight: .medium))
                    }
                    .foregroundStyle(app.selectedTab == tab ? Theme.mint : Theme.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 2)
        .background(Theme.bgElevated.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }
}
