import AppKit
import Combine
import SwiftUI

// MARK: - Inline AI Selection Identity

struct InlineAISelectionIdentity: Equatable, Sendable {
    let projectRootPath: String
    let tabID: UUID
    let fileURL: URL?
    let fileName: String
    let language: String
    let range: NSRange
    let exactText: String
    let documentVersion: UInt64
    let isSensitive: Bool

    init(
        projectRootPath: String = "",
        tabID: UUID,
        fileURL: URL? = nil,
        fileName: String,
        language: String,
        range: NSRange,
        exactText: String,
        documentVersion: UInt64 = 0,
        isSensitive: Bool? = nil
    ) {
        self.projectRootPath = projectRootPath
        self.tabID = tabID
        self.fileURL = fileURL?.standardized
        self.fileName = fileName
        self.language = language
        self.range = range
        self.exactText = exactText
        self.documentVersion = documentVersion
        self.isSensitive = isSensitive ?? InlineCompletionEngine.isSensitive(
            url: fileURL,
            path: fileURL?.path,
            fileName: fileName
        )
    }

    var isTruncated: Bool {
        exactText.count > AICodeText.maxContextChars
    }

    func isSameSelection(as other: InlineAISelectionIdentity) -> Bool {
        projectRootPath == other.projectRootPath
            && tabID == other.tabID
            && fileURL?.standardized == other.fileURL?.standardized
            && range == other.range
            && documentVersion == other.documentVersion
            && DocumentPolicy.identical(exactText, other.exactText)
    }

    func toSnapshot() -> AISelectionSnapshot {
        AISelectionSnapshot(
            projectRootPath: projectRootPath,
            tabID: tabID,
            fileURL: fileURL,
            fileName: fileName,
            language: language,
            range: range,
            exactText: exactText,
            documentVersion: documentVersion
        )
    }
}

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
    @Published private(set) var contextBannerNotice: String? = nil

    /// Hover-pill candidate selection (completely isolated from `activeSession` so hovering never mutates dialog ownership).
    private(set) var pillTarget: InlineAISelectionIdentity?
    /// Active dialog session identity (owns `messages` and `input`).
    private(set) var activeSession: InlineAISelectionIdentity?
    private(set) var currentIntent: AIRequestIntent = .ask

    var displayedSelectionTarget: InlineAISelectionIdentity? {
        switch mode {
        case .pill: return pillTarget
        case .dialog: return activeSession
        case .hidden: return nil
        }
    }

    var tabID: UUID? { displayedSelectionTarget?.tabID ?? activeSession?.tabID }
    var selectionRange: NSRange { displayedSelectionTarget?.range ?? activeSession?.range ?? NSRange(location: 0, length: 0) }
    var selectedText: String { displayedSelectionTarget?.exactText ?? activeSession?.exactText ?? "" }
    var fileName: String { displayedSelectionTarget?.fileName ?? activeSession?.fileName ?? "" }
    var language: String { displayedSelectionTarget?.language ?? activeSession?.language ?? "" }

    /// Injectable hooks for deterministic offline tests.
    var chatTransport: AIChatTransport = AIChatClient.defaultOffMainTransport
    var configProvider: (() -> CommitMessageAIConfig?)?
    var isChatEnabledProvider: (() -> Bool)?

    private var requestTask: Task<Void, Never>?
    private var activeEndpointSignature: String?
    private var historyBoundaryIndex: Int = 0
    private var sessionGeneration: UInt64 = 0
    private let maxHistoryMessages = 10

    private static let systemPrompt = """
    You are an inline AI coding assistant embedded in the SwiftFlash editor.
    The user has selected a snippet of code and wants to ask about it, understand it, or rewrite it.
    Answer concisely in the same language the user writes in.
    When suggesting a replacement for the selected code, put the complete replacement code in a single fenced Markdown code block so it can be applied directly.
    """

    func showPill(target: InlineAISelectionIdentity) {
        guard mode != .dialog else { return }
        pillTarget = target
        selectedLineCount = Self.lineCount(of: target.exactText)
        mode = .pill
    }

    func showPill(
        tabID: UUID,
        range: NSRange,
        selectedText: String,
        fileName: String,
        language: String,
        fileURL: URL? = nil,
        documentVersion: UInt64 = 0,
        projectRootPath: String = "",
        isSensitive: Bool? = nil
    ) {
        showPill(target: InlineAISelectionIdentity(
            projectRootPath: projectRootPath,
            tabID: tabID,
            fileURL: fileURL,
            fileName: fileName,
            language: language,
            range: range,
            exactText: selectedText,
            documentVersion: documentVersion,
            isSensitive: isSensitive
        ))
    }

    func openDialog(
        target: InlineAISelectionIdentity,
        intent: AIRequestIntent = .ask,
        initialPrompt: String? = nil,
        autoSend: Bool = false
    ) {
        let isSameSelection = activeSession?.isSameSelection(as: target) == true
        if !isSameSelection {
            cancel()
            sessionGeneration &+= 1
            messages = []
            input = ""
            activeEndpointSignature = nil
            historyBoundaryIndex = 0
        }
        activeSession = target
        pillTarget = nil
        currentIntent = intent
        selectedLineCount = Self.lineCount(of: target.exactText)
        contextBannerNotice = Self.bannerNotice(for: target)
        mode = .dialog

        if let initialPrompt, !initialPrompt.isEmpty {
            if autoSend {
                _ = send(initialPrompt, intent: intent)
            } else {
                input = initialPrompt
                focusNonce &+= 1
            }
        } else {
            focusNonce &+= 1
        }
    }

    func openDialog(
        tabID: UUID,
        range: NSRange,
        selectedText: String,
        fileName: String,
        language: String,
        fileURL: URL? = nil,
        documentVersion: UInt64 = 0,
        projectRootPath: String = "",
        isSensitive: Bool? = nil,
        intent: AIRequestIntent = .ask,
        initialPrompt: String? = nil,
        autoSend: Bool = false
    ) {
        openDialog(
            target: InlineAISelectionIdentity(
                projectRootPath: projectRootPath,
                tabID: tabID,
                fileURL: fileURL,
                fileName: fileName,
                language: language,
                range: range,
                exactText: selectedText,
                documentVersion: documentVersion,
                isSensitive: isSensitive
            ),
            intent: intent,
            initialPrompt: initialPrompt,
            autoSend: autoSend
        )
    }

    @discardableResult
    func send(_ rawText: String? = nil, intent: AIRequestIntent? = nil) -> Task<Void, Never>? {
        let text = (rawText ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending, let session = activeSession else { return nil }
        if rawText == nil { input = "" }

        let turnIntent: AIRequestIntent
        if let intent {
            turnIntent = intent
        } else {
            // Follow-up messages typed manually by the user after an initial Explain turn are treated as general ask/edit turns.
            turnIntent = (currentIntent == .explain && !messages.isEmpty) ? .ask : currentIntent
        }

        let chatEnabled = isChatEnabledProvider?() ?? AIAssistantSettings.shared.chatEnabled
        guard chatEnabled else {
            messages.append(AIChatMessage(role: .user, text: text, requestIntent: turnIntent))
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.disabled")))
            return nil
        }
        let resolvedConfig = configProvider != nil ? configProvider?() : AIAssistantSettings.shared.resolvedChatConfig()
        guard let config = resolvedConfig else {
            messages.append(AIChatMessage(role: .user, text: text, requestIntent: turnIntent))
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.notConfigured")))
            return nil
        }

        let currentSignature = AIChatClient.endpointSignature(for: config)
        if let previousSignature = activeEndpointSignature, previousSignature != currentSignature {
            historyBoundaryIndex = messages.count
        }
        activeEndpointSignature = currentSignature

        messages.append(AIChatMessage(
            role: .user,
            text: text,
            requestIntent: turnIntent,
            endpointSignature: currentSignature
        ))

        let selectionContextState: AISelectionContextState
        let snippetToAttach: String?
        if session.isSensitive {
            selectionContextState = .sensitiveSuppressed
            snippetToAttach = nil
            contextBannerNotice = L10n("ai.chat.sensitiveContextSkipped")
        } else if session.exactText.isEmpty {
            selectionContextState = .notSent
            snippetToAttach = nil
        } else if session.isTruncated {
            let truncated = String(session.exactText.prefix(AICodeText.maxContextChars))
            selectionContextState = .truncated(
                originalCharCount: session.exactText.count,
                sentCharCount: truncated.count
            )
            snippetToAttach = truncated
            contextBannerNotice = L10n("ai.chat.selectionTruncatedNoticeFormat", session.exactText.count, AICodeText.maxContextChars)
        } else {
            selectionContextState = .full(session.toSnapshot())
            snippetToAttach = session.exactText
            contextBannerNotice = nil
        }

        var apiMessages: [[String: String]] = [["role": "system", "content": Self.systemPrompt]]
        // Drop any orphaned leading assistant turns after window truncation so history begins with a user turn
        // and the selection snippet is ALWAYS attached on the 6th+ turn.
        let history = AICodeText.trimmedHistoryMessages(
            from: messages,
            boundaryIndex: historyBoundaryIndex,
            maxCount: maxHistoryMessages
        )
        let firstUserIndex = history.firstIndex(where: { $0.role == .user })
        for (index, message) in history.enumerated() {
            var content = message.text
            if index == firstUserIndex, let snippet = snippetToAttach {
                content += "\n\n[File: \(session.fileName) (\(session.language))]\nSelected code:\n```\n\(snippet)\n```"
            }
            apiMessages.append(["role": message.role == .user ? "user" : "assistant", "content": content])
        }

        isSending = true
        let expectedSession = session
        let expectedGeneration = sessionGeneration
        let transport = chatTransport

        let newTask = Task { [weak self] in
            do {
                let response = try await transport(config, apiMessages, 2048, 0.2, 90)
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == expectedGeneration,
                      self.activeSession == expectedSession else { return }
                self.messages.append(AIChatMessage.fromResponse(
                    response,
                    intent: turnIntent,
                    selectionContextState: selectionContextState,
                    endpointSignature: currentSignature
                ))
                self.isSending = false
                self.requestTask = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == expectedGeneration,
                      self.activeSession == expectedSession else { return }
                self.messages.append(AIChatMessage.fromError(error, endpointSignature: currentSignature))
                self.isSending = false
                self.requestTask = nil
            }
        }
        requestTask = newTask
        return newTask
    }

    func exportForSidebar() -> (messages: [AIChatMessage], endpointSignature: String?)? {
        guard mode == .dialog, activeSession != nil, !messages.isEmpty else { return nil }
        return (messages, activeEndpointSignature)
    }

    func cancel() {
        sessionGeneration &+= 1
        requestTask?.cancel()
        requestTask = nil
        isSending = false
    }

    func dismiss() {
        cancel()
        pillTarget = nil
        mode = .hidden
    }

    func clearSession() {
        cancel()
        pillTarget = nil
        activeSession = nil
        messages = []
        input = ""
        activeEndpointSignature = nil
        historyBoundaryIndex = 0
        contextBannerNotice = nil
        mode = .hidden
    }

    func estimatedDialogHeight() -> CGFloat {
        guard mode == .dialog else { return 30 }
        let scale = max(0.85, ThemeManager.shared.aiChatFontSize / 12.5)
        let bannerExtra: CGFloat = contextBannerNotice != nil ? 30 : 0
        if messages.isEmpty && !isSending {
            return (98 * min(1.3, scale)) + bannerExtra
        }
        var approx: CGFloat = 96 + bannerExtra
        let charsPerLine = max(24, Int(42 / scale))
        for msg in messages {
            let lineCount = max(1, msg.text.components(separatedBy: "\n").count)
            let wrapped = max(lineCount, (msg.text.count / charsPerLine) + 1)
            approx += min(240, CGFloat(wrapped) * (16.5 * scale) + 22)
        }
        if isSending { approx += 30 }
        return min(440, max(168, approx))
    }

    private static func bannerNotice(for target: InlineAISelectionIdentity) -> String? {
        if target.isSensitive {
            return L10n("ai.chat.sensitiveContextSkipped")
        }
        if target.isTruncated {
            return L10n("ai.chat.selectionTruncatedNoticeFormat", target.exactText.count, AICodeText.maxContextChars)
        }
        return nil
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
    let onOpenDialog: (_ intent: AIRequestIntent, _ initialPrompt: String?, _ autoSend: Bool) -> Void
    let onApplyCode: (_ code: String, _ message: AIChatMessage) -> Void
    let onMoveToSidebar: () -> Void
    let onDismiss: () -> Void

    @FocusState private var inputFocused: Bool

    private var bodyFontSize: CGFloat { themeManager.aiChatFontSize }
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
                onOpenDialog(.ask, nil, false)
            }
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.6))
                .frame(width: 1, height: 12)
            pillButton(icon: nil, title: L10n("ai.inline.explain"), accent: false) {
                onOpenDialog(.explain, L10n("ai.chat.explainPrompt"), true)
            }
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(0.6))
                .frame(width: 1, height: 12)
            pillButton(icon: nil, title: L10n("ai.inline.edit"), accent: false) {
                onOpenDialog(.edit, nil, false)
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

            if let notice = state.contextBannerNotice {
                Divider().opacity(0.35)
                Text(notice)
                    .font(themeManager.aiChatSwiftUIFont(size: max(9.5, codeHeaderFontSize)))
                    .foregroundColor(Color.orange.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }

            if !state.messages.isEmpty || state.isSending {
                Divider().opacity(0.45)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(state.messages) { message in
                                AIChatMessageRowView(
                                    message: message,
                                    style: .inline,
                                    applyButtonTitle: L10n("ai.inline.replace"),
                                    applyButtonHelp: L10n("ai.inline.replace"),
                                    evaluateApply: { msg, code in
                                        AICodeText.evaluateInlineApply(message: msg, code: code)
                                    },
                                    onApply: { code, msg in
                                        onApplyCode(code, msg)
                                    }
                                )
                                .id(message.id)
                            }
                            if state.isSending {
                                AIChatThinkingRowView()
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
                    .onSubmit { _ = state.send() }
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
                        _ = state.send()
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
}
