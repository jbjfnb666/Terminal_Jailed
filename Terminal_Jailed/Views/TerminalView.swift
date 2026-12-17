import SwiftUI
import UIKit
import Combine

/// 全屏交互式终端窗口：
/// - 文本直接输入到终端底部提示符（支持光标移动、退格、历史、Tab、硬件键盘方向键/Ctrl+C）
/// - 输出流式追加，不再是“底部输入框逐句提交”的卡片式交互
/// - 底部提供 ⌃C（中断）与强制终止按钮，可在任务运行时随时打断
struct TerminalView: View {
    let session: TerminalSession

    @State private var input: [Character] = []
    @State private var cursor = 0
    @State private var historyIndex: Int?
    @State private var draft: [Character] = []
    @State private var focusToken = 0
    @State private var dismissKeyboardToken = 0
    @State private var layoutTick = 0

    var body: some View {
        VStack(spacing: 0) {
            topBar(session)
            TerminalSurfaceView(
                transcript: session.transcript,
                prompt: session.prompt,
                input: String(input),
                cursor: cursor,
                busy: session.busy,
                layoutTick: layoutTick,
                onTap: { focusInput() },
                onScrollBegin: { dismissKeyboard() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            bottomBar(session)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .topLeading) {
            TerminalInputCapture(
                focusToken: focusToken,
                dismissToken: dismissKeyboardToken,
                onInsert: handleInsert,
                onDelete: handleDelete,
                onUp: { historyMove(-1) },
                onDown: { historyMove(1) },
                onLeft: { moveCursor(-1) },
                onRight: { moveCursor(1) },
                onTab: handleTab,
                onEscape: handleEscape,
                onCtrlC: handleCtrlC,
                onPaste: pasteFromClipboard
            )
            .frame(width: 2, height: 2)
            .opacity(0.01)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { _ in
            layoutTick += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            layoutTick += 1
        }
        .onAppear {
            focusInput()
        }
        .onDisappear {
            dismissKeyboard()
        }
    }

    // MARK: - Bars

    private func topBar(_ session: TerminalSession) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(session.busy ? Color.orange : Color(red: 0.30, green: 0.86, blue: 0.55))
                .frame(width: 8, height: 8)
            Text("Terminal Jailed")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            if session.busy {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.orange)
                Text(L10n.pick(zh: "运行中", en: "running"))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button {
                session.clear()
                focusInput()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.72))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("清空"))
            Button {
                pasteFromClipboard()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 11, weight: .medium))
                    Text(L10n.pick(zh: "粘贴", en: "Paste"))
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(Color(white: 0.78))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.pick(zh: "粘贴命令", en: "Paste command"))
            Button {
                UIPasteboard.general.string = session.transcript
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(white: 0.72))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.t("复制"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(white: 0.075))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func bottomBar(_ session: TerminalSession) -> some View {
        VStack(spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        handleCtrlC()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("⌃C")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                            Text(L10n.pick(zh: "中断", en: "Interrupt"))
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.36))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.16)))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.32), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button {
                        session.forceTerminateCurrent()
                        focusInput()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text(L10n.pick(zh: "强制终止", en: "Force kill"))
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(session.busy ? Color(red: 1.0, green: 0.38, blue: 0.36) : Color(white: 0.42))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(session.busy ? 0.17 : 0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(session.busy ? 0.38 : 0.10), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(!session.busy)

                    Spacer(minLength: 6)

                    keyButton("doc.on.clipboard") { pasteFromClipboard() }
                    keyButton("tab") { handleTab() }
                    keyButton("arrow.up") { historyMove(-1) }
                    keyButton("arrow.down") { historyMove(1) }
                    keyButton("arrow.left") { moveCursor(-1) }
                    keyButton("arrow.right") { moveCursor(1) }
                    keyButton("escape") { handleEscape() }
                    keyButton("keyboard.chevron.compact.down", refocus: false) {
                        dismissKeyboard()
                    }
                }
                .padding(.horizontal, 12)
            }
            HStack(spacing: 6) {
                Text(session.prompt)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color(white: 0.58))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(session.busy
                     ? L10n.pick(zh: "可随时 ⌃C 中断或强制终止", en: "Use ⌃C or Force kill to interrupt")
                     : L10n.pick(zh: "默认无超时 · 支持方向键/历史/Tab", en: "No timeout by default · arrows/history/Tab"))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(Color(white: 0.42))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 7)
        }
        .padding(.top, 8)
        .background(Color(white: 0.065))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func keyButton(_ systemImage: String, refocus: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            action()
            if refocus { focusInput() }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(white: 0.78))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.10), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Editing

    private func focusInput() {
        focusToken += 1
    }

    private func dismissKeyboard() {
        dismissKeyboardToken += 1
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    private func moveCursor(_ delta: Int) {
        cursor = max(0, min(input.count, cursor + delta))
    }

    private func handleInsert(_ raw: String) {
        guard !session.busy else { return }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if text == "\n" {
            submit()
            return
        }
        if let newline = text.firstIndex(of: "\n") {
            text = String(text[..<newline])
            for ch in text { insertCharacter(ch) }
            submit()
            return
        }
        for ch in text { insertCharacter(ch) }
    }

    private func insertCharacter(_ ch: Character) {
        if ch == "\t" {
            handleTab()
            return
        }
        guard let scalar = ch.unicodeScalars.first, scalar.value >= 32 else { return }
        let idx = max(0, min(input.count, cursor))
        input.insert(ch, at: idx)
        cursor = idx + 1
        historyIndex = nil
    }

    private func handleDelete() {
        guard !session.busy else { return }
        guard cursor > 0, !input.isEmpty else { return }
        let idx = min(cursor, input.count)
        input.remove(at: idx - 1)
        cursor = idx - 1
        historyIndex = nil
    }

    private func handleTab() {
        guard !session.busy else { return }
        let idx = max(0, min(input.count, cursor))
        input.insert(contentsOf: [" ", " "], at: idx)
        cursor = min(input.count, idx + 2)
        historyIndex = nil
    }

    private func handleEscape() {
        guard !session.busy else { return }
        input.removeAll()
        cursor = 0
        historyIndex = nil
    }

    private func pasteFromClipboard() {
        guard !session.busy else { return }
        guard let raw = UIPasteboard.general.string, !raw.isEmpty else { return }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let singleLine = normalized.replacingOccurrences(of: "\n", with: "; ")
        let idx = max(0, min(cursor, input.count))
        let chars = Array(singleLine)
        input.insert(contentsOf: chars, at: idx)
        cursor = idx + chars.count
        historyIndex = nil
        focusInput()
    }

    private func handleCtrlC() {
        if session.busy {
            session.interruptCurrent()
        } else {
            input.removeAll()
            cursor = 0
            historyIndex = nil
            session.appendNotice("^C")
        }
        focusInput()
    }

    private func submit() {
        guard !session.busy else { return }
        let command = String(input).trimmingCharacters(in: .whitespacesAndNewlines)
        input.removeAll()
        cursor = 0
        historyIndex = nil
        draft = []
        guard !command.isEmpty else {
            session.appendNotice("")
            return
        }
        Task { @MainActor in
            await session.run(command)
            focusInput()
        }
    }

    private func historyMove(_ direction: Int) {
        guard !session.busy else { return }
        let history = session.history
        guard !history.isEmpty else { return }
        if direction < 0 {
            if historyIndex == nil {
                draft = input
                historyIndex = history.count - 1
            } else if let index = historyIndex, index > 0 {
                historyIndex = index - 1
            }
            if let index = historyIndex, index < history.count {
                input = Array(history[index])
                cursor = input.count
            }
        } else {
            guard let index = historyIndex else { return }
            if index + 1 >= history.count {
                historyIndex = nil
                input = draft
            } else {
                historyIndex = index + 1
                input = Array(history[index + 1])
            }
            cursor = input.count
        }
    }

}

// MARK: - Terminal surface (read-only mono text, prompt/input/cursor rendered inline)

private struct TerminalSurfaceView: UIViewRepresentable {
    let transcript: String
    let prompt: String
    let input: String
    let cursor: Int
    let busy: Bool
    let layoutTick: Int
    let onTap: () -> Void
    let onScrollBegin: () -> Void

    struct RenderState: Equatable {
        let transcript: String
        let prompt: String
        let input: String
        let cursor: Int
        let busy: Bool
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var isFollowingBottom = true
        var isProgrammaticUpdate = false
        var hasRendered = false
        var pendingRender = false
        var lastState: RenderState?
        var latestState: RenderState?
        var lastLayoutTick = -1
        var pendingForceBottom = false
        var onTap: (() -> Void)?
        var onScrollBegin: (() -> Void)?

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isProgrammaticUpdate else { return }
            let maxY = max(-scrollView.adjustedContentInset.top,
                           scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            isFollowingBottom = scrollView.contentOffset.y >= maxY - 32
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            onScrollBegin?()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { applyPendingIfNeeded(to: scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            applyPendingIfNeeded(to: scrollView)
        }

        @objc func handleTap() {
            onTap?()
        }

        func applyPendingIfNeeded(to scrollView: UIScrollView) {
            guard pendingRender, let state = latestState, let view = scrollView as? UITextView else { return }
            pendingRender = false
            let force = pendingForceBottom
            pendingForceBottom = false
            apply(state, to: view, forceBottom: force)
        }

        func apply(_ state: RenderState, to view: UITextView, forceBottom: Bool = false) {
            guard state != lastState || forceBottom else { return }
            let wasFollowingBottom = isFollowingBottom || forceBottom
            let savedOffset = view.contentOffset
            if forceBottom { isFollowingBottom = true }
            isProgrammaticUpdate = true
            view.attributedText = TerminalSurfaceView.makeAttributed(state)
            view.layoutIfNeeded()
            let maxY = max(-view.adjustedContentInset.top,
                           view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            if wasFollowingBottom {
                if maxY.isFinite {
                    view.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
                }
            } else {
                let targetY = min(savedOffset.y, maxY)
                view.setContentOffset(CGPoint(x: savedOffset.x, y: targetY), animated: false)
            }
            isProgrammaticUpdate = false
            lastState = state
            hasRendered = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 14, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.indicatorStyle = .white
        view.dataDetectorTypes = []
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onTap = onTap
        coordinator.onScrollBegin = onScrollBegin
        let state = RenderState(transcript: transcript,
                                prompt: prompt,
                                input: input,
                                cursor: cursor,
                                busy: busy)
        coordinator.latestState = state
        let previous = coordinator.lastState
        let inputChanged = previous?.input != state.input || previous?.cursor != state.cursor
        let busyChanged = previous?.busy != state.busy
        let layoutChanged = coordinator.lastLayoutTick != layoutTick
        coordinator.lastLayoutTick = layoutTick
        // Keep the prompt/input line visible when typing, when the keyboard frame changes,
        // or when a command finishes; output-only updates preserve the user's scroll position.
        let forceBottom = !coordinator.hasRendered || inputChanged || busyChanged || layoutChanged
        // Never mutate attributedText while the user is dragging/decelerating:
        // doing so can interrupt the pan gesture and fight the user's scroll position.
        if view.isDragging || view.isDecelerating || view.isTracking {
            coordinator.pendingRender = true
            coordinator.pendingForceBottom = coordinator.pendingForceBottom || forceBottom
            return
        }
        coordinator.apply(state, to: view, forceBottom: forceBottom)
    }

    static func makeAttributed(_ state: RenderState) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let boldFont = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        let outputColor = UIColor(red: 0.82, green: 0.89, blue: 0.85, alpha: 1)
        let mint = UIColor(red: 0.43, green: 0.93, blue: 0.74, alpha: 1)
        let inputColor = UIColor(red: 0.95, green: 0.98, blue: 0.96, alpha: 1)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        paragraph.lineBreakMode = .byCharWrapping
        let base: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: outputColor,
            .paragraphStyle: paragraph
        ]
        result.append(NSAttributedString(string: state.transcript, attributes: base))
        if state.busy { return result }

        let promptStyle: [NSAttributedString.Key: Any] = [
            .font: boldFont,
            .foregroundColor: mint,
            .paragraphStyle: paragraph
        ]
        result.append(NSAttributedString(string: "\(state.prompt) $ ", attributes: promptStyle))

        let chars = Array(state.input)
        let index = max(0, min(state.cursor, chars.count))
        let before = String(chars[0..<index])
        let after = String(chars[index...])
        let inputStyle: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: inputColor,
            .paragraphStyle: paragraph
        ]
        result.append(NSAttributedString(string: before, attributes: inputStyle))
        result.append(NSAttributedString(string: "▌", attributes: [
            .font: baseFont,
            .foregroundColor: mint,
            .paragraphStyle: paragraph
        ]))
        result.append(NSAttributedString(string: after, attributes: inputStyle))
        return result
    }
}

// MARK: - Hidden keyboard capture (UIKeyInput + hardware keys)

private struct TerminalInputCapture: UIViewRepresentable {
    let focusToken: Int
    let dismissToken: Int
    let onInsert: (String) -> Void
    let onDelete: () -> Void
    let onUp: () -> Void
    let onDown: () -> Void
    let onLeft: () -> Void
    let onRight: () -> Void
    let onTab: () -> Void
    let onEscape: () -> Void
    let onCtrlC: () -> Void
    let onPaste: () -> Void

    final class Coordinator {
        var lastFocusToken = -1
        var lastDismissToken = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TerminalKeyCaptureView {
        let view = TerminalKeyCaptureView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: TerminalKeyCaptureView, context: Context) {
        view.onInsertText = onInsert
        view.onDeleteBackward = onDelete
        view.onUpArrow = onUp
        view.onDownArrow = onDown
        view.onLeftArrow = onLeft
        view.onRightArrow = onRight
        view.onTabKey = onTab
        view.onEscapeKey = onEscape
        view.onCtrlCKey = onCtrlC
        view.onPasteKey = onPaste
        if context.coordinator.lastDismissToken != dismissToken {
            context.coordinator.lastDismissToken = dismissToken
            DispatchQueue.main.async { [weak view] in
                view?.resignFirstResponder()
            }
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { [weak view] in
                guard let view, view.window != nil else { return }
                view.becomeFirstResponder()
            }
        }
    }
}

final class TerminalKeyCaptureView: UIView, UIKeyInput {
    var onInsertText: ((String) -> Void)?
    var onDeleteBackward: (() -> Void)?
    var onUpArrow: (() -> Void)?
    var onDownArrow: (() -> Void)?
    var onLeftArrow: (() -> Void)?
    var onRightArrow: (() -> Void)?
    var onTabKey: (() -> Void)?
    var onEscapeKey: (() -> Void)?
    var onCtrlCKey: (() -> Void)?
    var onPasteKey: (() -> Void)?

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var keyboardType: UIKeyboardType = .asciiCapable
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    func insertText(_ text: String) {
        onInsertText?(text)
    }

    func deleteBackward() {
        onDeleteBackward?()
    }

    override var keyCommands: [UIKeyCommand]? {
        let commands = [
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(handleUp)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(handleDown)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeft)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRight)),
            UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(handleTab)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleEscape)),
            UIKeyCommand(input: "c", modifierFlags: .control, action: #selector(handleCtrlC)),
            UIKeyCommand(input: "\u{03}", modifierFlags: [], action: #selector(handleCtrlC)),
            UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(handlePaste))
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func handleUp() { onUpArrow?() }
    @objc private func handleDown() { onDownArrow?() }
    @objc private func handleLeft() { onLeftArrow?() }
    @objc private func handleRight() { onRightArrow?() }
    @objc private func handleTab() { onTabKey?() }
    @objc private func handleEscape() { onEscapeKey?() }
    @objc private func handleCtrlC() { onCtrlCKey?() }
    @objc private func handlePaste() { onPasteKey?() }
}
