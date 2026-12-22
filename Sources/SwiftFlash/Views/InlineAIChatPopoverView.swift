import AppKit
import Combine
import SwiftUI

// MARK: - Inline AI Chat State

@MainActor
final class InlineAIChatState: ObservableObject {
    enum Mode: Equatable {
        case hidden
        case pill
        case dialog
    }

    @Published var mode: Mode = .hidden
    @Published var messages: [AIChatMessage] = []
    @Published var input: String = ""
    @Published var isSending: Bool = false
    @Published var focusNonce: Int = 0
    @Published private(set) var selectedLineCount: Int = 1

    var tabID: UUID?
    var selectionRange: NSRange = NSRange(location: 0, length: 0)
    var selectedText: String = ""
    var fileName: String = ""
    var language: String = ""

    private var requestTask: Task<Void, Never>?
    private let maxHistoryMessages = 10

    private static let systemPrompt = """
    You are an inline AI coding assistant embedded in the SwiftFlash editor.
    The user has selected a snippet of code and wants to ask about it, understand it, or rewrite it.
    Answer concisely in the same language the user writes in.
    When suggesting a replacement for the selected code, put the complete replacement code in a single fenced Markdown code block so it can be applied directly.
    """

    func showPill(
        tabID: UUID,
        range: NSRange,
        selectedText: String,
        fileName: String,
        language: String
    ) {
        guard mode != .dialog else { return }
        self.tabID = tabID
        self.selectionRange = range
        self.selectedText = selectedText
        self.fileName = fileName
        self.language = language
        self.selectedLineCount = Self.lineCount(of: selectedText)
        self.mode = .pill
    }

    func openDialog(
        tabID: UUID,
        range: NSRange,
        selectedText: String,
        fileName: String,
        language: String,
        initialPrompt: String? = nil,
        autoSend: Bool = false
    ) {
        let isSameSelection = (self.tabID == tabID && self.selectionRange == range && self.selectedText == selectedText)
        if !isSameSelection {
            cancel()
            messages = []
        }
        self.tabID = tabID
        self.selectionRange = range
        self.selectedText = selectedText
        self.fileName = fileName
        self.language = language
        self.selectedLineCount = Self.lineCount(of: selectedText)
        self.mode = .dialog

        if let initialPrompt, !initialPrompt.isEmpty {
            if autoSend {
                send(initialPrompt)
            } else {
                input = initialPrompt
                focusNonce &+= 1
            }
        } else {
            focusNonce &+= 1
        }
    }

    func send(_ rawText: String? = nil) {
        let text = (rawText ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        if rawText == nil { input = "" }

        messages.append(AIChatMessage(role: .user, text: text))

        guard AIAssistantSettings.shared.chatEnabled else {
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.disabled")))
            return
        }
        guard let config = AIAssistantSettings.shared.resolvedChatConfig() else {
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.notConfigured")))
            return
        }

        let contextText = selectedText.count > AICodeText.maxContextChars
            ? String(selectedText.prefix(AICodeText.maxContextChars))
            : selectedText
        let includeSnippet = !InlineCompletionEngine.isSensitive(path: fileName) && !contextText.isEmpty

        var apiMessages: [[String: String]] = [["role": "system", "content": Self.systemPrompt]]
        let history = messages.filter { $0.role != .error }.suffix(maxHistoryMessages)
        for (index, message) in history.enumerated() {
            var content = message.text
            if index == 0, message.role == .user, includeSnippet {
                content += "\n\n[File: \(fileName) (\(language))]\nSelected code:\n```\n\(contextText)\n```"
            }
            apiMessages.append(["role": message.role == .user ? "user" : "assistant", "content": content])
        }

        isSending = true
        requestTask = Task { [weak self] in
            do {
                let raw = try await AIChatClient.chatOffMain(
                    config: config,
                    messages: apiMessages,
                    maxTokens: 2048,
                    temperature: 0.2,
                    timeout: 90
                )
                guard let self, !Task.isCancelled else { return }
                let reply = raw.replacingOccurrences(
                    of: #"<think\b[^>]*>[\s\S]*?(</think>|$)"#, with: "",
                    options: [.regularExpression, .caseInsensitive]
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                self.messages.append(AIChatMessage(
                    role: reply.isEmpty ? .error : .assistant,
                    text: reply.isEmpty ? L10n("ai.chat.emptyReply") : reply
                ))
                self.isSending = false
                self.requestTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.messages.append(AIChatMessage(
                    role: .error,
                    text: L10n("ai.chat.errorFormat", error.localizedDescription)
                ))
                self.isSending = false
                self.requestTask = nil
            }
        }
    }

    func cancel() {
        requestTask?.cancel()
        requestTask = nil
        isSending = false
    }

    func dismiss() {
        cancel()
        mode = .hidden
    }

    func estimatedDialogHeight() -> CGFloat {
        guard mode == .dialog else { return 30 }
        let scale = max(0.85, ThemeManager.shared.aiChatFontSize / 12.5)
        if messages.isEmpty && !isSending {
            return 98 * min(1.3, scale)
        }
        var approx: CGFloat = 96
        let charsPerLine = max(24, Int(42 / scale))
        for msg in messages {
            let lineCount = max(1, msg.text.components(separatedBy: "\n").count)
            let wrapped = max(lineCount, (msg.text.count / charsPerLine) + 1)
            approx += min(240, CGFloat(wrapped) * (16.5 * scale) + 22)
        }
        if isSending { approx += 30 }
        return min(440, max(168, approx))
    }

    private static func lineCount(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var trimmed = text
        if trimmed.hasSuffix("\n") { trimmed.removeLast() }
        if trimmed.hasSuffix("\r") { trimmed.removeLast() }
        return max(1, trimmed.components(separatedBy: "\n").count)
    }
}

// MARK: - Inline AI Popover View (Pill & Dialog)

struct InlineAIChatPopoverView: View {
    @ObservedObject var state: InlineAIChatState
    @ObservedObject private var themeManager = ThemeManager.shared
    let onOpenDialog: (_ initialPrompt: String?, _ autoSend: Bool) -> Void
    let onApplyCode: (String) -> Void
    let onMoveToSidebar: () -> Void
    let onDismiss: () -> Void

    @FocusState private var inputFocused: Bool

    private var bodyFontSize: CGFloat { themeManager.aiChatFontSize }
    private var codeFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1) }
    private var metaFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1.5) }
    private var codeHeaderFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 2) }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        Group {
            switch state.mode {
            case .hidden:
                EmptyView()
            case .pill:
                pillView
            case .dialog:
                dialogView
            }
        }
    }

    private var pillView: some View {
        HStack(spacing: 2) {
            pillButton(icon: "sparkles", title: L10n("ai.inline.ask"), accent: true) {
                onOpenDialog(nil, false)
            }
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.6))
                .frame(width: 1, height: 12)
            pillButton(icon: nil, title: L10n("ai.inline.explain"), accent: false) {
                onOpenDialog(L10n("ai.chat.explainPrompt"), true)
            }
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.6))
                .frame(width: 1, height: 12)
            pillButton(icon: nil, title: L10n("ai.inline.edit"), accent: false) {
                onOpenDialog(nil, false)
            }
        }
        .padding(.horizontal, 5)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: ZedTheme.sidebarBackground).opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
    }

    private func pillButton(icon: String?, title: String, accent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                Text(title)
                    .font(.system(size: 11, weight: accent ? .semibold : .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var dialogView: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                Text(L10n("ai.inline.selectedLinesFormat", state.selectedLineCount))
                    .font(themeManager.aiChatSwiftUIFont(size: metaFontSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                Spacer()
                Button(action: onMoveToSidebar) {
                    HStack(spacing: 3) {
                        Text(L10n("ai.inline.moveToSidebar"))
                            .font(themeManager.aiChatSwiftUIFont(size: codeHeaderFontSize, weight: .medium))
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 10.5))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .buttonStyle(.plain)
                .help(L10n("ai.inline.moveToSidebar"))

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .buttonStyle(.plain)
                .help(L10n("ai.chat.close"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            if !state.messages.isEmpty || state.isSending {
                Divider().opacity(0.45)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(state.messages) { message in
                                messageView(message)
                                    .id(message.id)
                            }
                            if state.isSending {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(L10n("ai.chat.thinking"))
                                        .font(themeManager.aiChatSwiftUIFont(size: metaFontSize))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                }
                                .id("inline-thinking")
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: state.messages.count) { _, _ in
                        if let last = state.messages.last {
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                }
            }

            Divider().opacity(0.45)

            // Input bar
            HStack(alignment: .bottom, spacing: 6) {
                TextField(L10n("ai.inline.placeholder"), text: $state.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onSubmit { state.send() }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                Button {
                    if state.isSending {
                        state.cancel()
                    } else {
                        state.send()
                    }
                } label: {
                    Image(systemName: state.isSending ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                .buttonStyle(.plain)
                .help(state.isSending ? L10n("ai.chat.stop") : L10n("ai.chat.send"))
            }
            .padding(8)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: ZedTheme.sidebarBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 5)
        .onAppear {
            DispatchQueue.main.async { inputFocused = true }
        }
        .onChange(of: state.focusNonce) { _, _ in
            DispatchQueue.main.async { inputFocused = true }
        }
    }

    @ViewBuilder
    private func messageView(_ message: AIChatMessage) -> some View {
        switch message.role {
        case .user:
            Text(message.text)
                .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .textSelection(.enabled)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: ZedTheme.function).opacity(0.14))
                )
        case .error:
            Text(message.text)
                .font(themeManager.aiChatSwiftUIFont(size: metaFontSize))
                .foregroundColor(.red.opacity(0.85))
                .textSelection(.enabled)
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(AICodeText.segments(of: message.text)) { segment in
                    switch segment {
                    case .text(_, let text):
                        Text(Self.markdown(text))
                            .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .code(_, let language, let code):
                        codeBlock(language: language, code: code)
                    }
                }
            }
        }
    }

    private func codeBlock(language: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(themeManager.aiChatSwiftUIFont(size: codeHeaderFontSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Spacer()
                Button(L10n("ai.chat.copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
                Button(L10n("ai.inline.replace")) {
                    onApplyCode(code)
                }
            }
            .buttonStyle(.plain)
            .font(themeManager.aiChatSwiftUIFont(size: codeHeaderFontSize, weight: .medium))
            .foregroundColor(Color(nsColor: ZedTheme.function))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(themeManager.editorSwiftUIFont(size: codeFontSize))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.black.opacity(0.18))
        )
    }

    private static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
