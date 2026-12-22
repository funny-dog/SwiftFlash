import AppKit
import Combine
import Foundation

// MARK: - Editor context

struct AIEditorContext {
    let fileName: String
    let language: String
    /// Non-empty selected text, if any.
    let selection: String?
    let selectionRange: NSRange
    /// Code around the cursor (used when nothing is selected).
    let surroundingText: String
}

enum AICodeText {
    static let maxContextChars = 6_000

    /// Pulls code out of a model reply: first fenced block if present, otherwise the whole text.
    static func extractCode(from raw: String) -> String {
        var text = raw
        if let regex = try? NSRegularExpression(pattern: #"<think\b[^>]*>[\s\S]*?(</think>|$)"#, options: [.caseInsensitive]) {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        if let open = text.range(of: "```") {
            var rest = text[open.upperBound...]
            if let nl = rest.firstIndex(of: "\n") { rest = rest[rest.index(after: nl)...] }
            if let close = rest.range(of: "```") { rest = rest[..<close.lowerBound] }
            text = String(rest)
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        while text.hasPrefix("\n") { text.removeFirst() }
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    enum Segment: Identifiable {
        case text(id: Int, String)
        case code(id: Int, language: String, String)

        var id: Int {
            switch self {
            case .text(let id, _), .code(let id, _, _): return id
            }
        }
    }

    /// Splits a Markdown reply into prose and fenced code segments (unterminated fences are treated as code).
    static func segments(of text: String) -> [Segment] {
        var result: [Segment] = []
        let parts = text.components(separatedBy: "```")
        for (i, part) in parts.enumerated() {
            if i % 2 == 0 {
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(.text(id: i, trimmed)) }
            } else {
                var body = Substring(part)
                var lang = ""
                if let nl = body.firstIndex(of: "\n") {
                    lang = String(body[..<nl]).trimmingCharacters(in: .whitespaces)
                    body = body[body.index(after: nl)...]
                }
                var code = String(body)
                while code.hasSuffix("\n") { code.removeLast() }
                result.append(.code(id: i, language: lang, code))
            }
        }
        return result
    }
}

extension WorkspaceState {
    func aiEditorContext() -> AIEditorContext? {
        guard let tab = focusedTab else { return nil }
        let content = tab.content
        let ns = content as NSString
        var range = onGetSelectedRangeInActiveEditor?() ?? NSRange(location: 0, length: 0)
        range.location = max(0, min(range.location, ns.length))
        range.length = max(0, min(range.length, ns.length - range.location))

        var selection: String?
        if range.length > 0 {
            selection = ns.substring(with: range)
            if let s = selection, s.count > AICodeText.maxContextChars {
                selection = String(s.prefix(AICodeText.maxContextChars))
            }
        }

        // Window of ~±60 lines around the cursor, capped by size.
        let cursor = NSRange(location: range.location, length: 0)
        var start = ns.lineRange(for: cursor)
        for _ in 0..<60 where start.location > 0 {
            start = ns.lineRange(for: NSRange(location: start.location - 1, length: 0))
        }
        var end = ns.lineRange(for: cursor)
        for _ in 0..<60 where NSMaxRange(end) < ns.length {
            end = ns.lineRange(for: NSRange(location: NSMaxRange(end), length: 0))
        }
        let window = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        var surrounding = ns.substring(with: window)
        if surrounding.count > AICodeText.maxContextChars {
            surrounding = String(surrounding.prefix(AICodeText.maxContextChars))
        }

        return AIEditorContext(
            fileName: tab.url?.lastPathComponent ?? tab.title,
            language: tab.language.rawValue,
            selection: selection,
            selectionRange: range,
            surroundingText: surrounding
        )
    }

    func showAIChat() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        if let onShowAISidebarAction {
            onShowAISidebarAction()
        } else {
            isAISidebarVisible = true
        }
        AIChatStore.shared.focusNonce &+= 1
    }

    func toggleAISidebar() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        if let onToggleAISidebarAction {
            onToggleAISidebarAction()
        } else {
            isAISidebarVisible.toggle()
        }
        if isAISidebarVisible {
            AIChatStore.shared.focusNonce &+= 1
        }
    }

    /// Opens inline AI dialog for the selection (if present), otherwise opens the right AI sidebar.
    func aiExplainSelection() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        if let ctx = aiEditorContext(), ctx.selectionRange.length > 0,
           let openInline = onOpenInlineAIRequested {
            openInline(L10n("ai.chat.explainPrompt"), true)
            return
        }
        showAIChat()
        AIChatStore.shared.send(L10n("ai.chat.explainPrompt"), workspace: self)
    }

    /// Replaces the current selection (or inserts at the caret) with code from a chat reply.
    func aiApplyCode(_ code: String) {
        guard let ctx = aiEditorContext(), focusedTab?.virtualKey == nil else {
            statusMessage = L10n("ai.edit.noEditor")
            return
        }
        // Use the unclamped selection from the editor, not the truncated preview.
        let range = ctx.selectionRange
        onReplaceTextInActiveEditor?(range, code)
        statusMessage = L10n("ai.edit.applied")
    }

    /// Opens inline AI dialog to rewrite the selected code.
    func promptAIEditSelection() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        guard let ctx = aiEditorContext(), focusedTab?.virtualKey == nil else {
            statusMessage = L10n("ai.edit.noEditor")
            return
        }
        guard ctx.selection != nil, ctx.selectionRange.length > 0 else {
            statusMessage = L10n("ai.edit.noSelection")
            NSSound.beep()
            return
        }
        if let openInline = onOpenInlineAIRequested {
            openInline(nil, false)
            return
        }
        showAIChat()
    }

    func aiEditSelection(instruction: String) {
        guard let ctx = aiEditorContext(), let original = ctx.selection,
              let tabID = focusedTabID, ctx.selectionRange.length > 0 else { return }
        guard let config = AIAssistantSettings.shared.resolvedChatConfig() else {
            statusMessage = L10n("ai.chat.notConfigured")
            return
        }
        let range = ctx.selectionRange
        let system = """
        You are a code editing engine. Rewrite the given code according to the user's instruction.
        Reply with ONLY the full replacement code inside a single fenced code block. No explanations.
        Keep the original indentation style and do not change anything unrelated to the instruction.
        """
        let user = "File: \(ctx.fileName) (\(ctx.language))\nInstruction: \(instruction)\n\nCode:\n```\n\(original)\n```"
        statusMessage = L10n("ai.edit.working")

        Task { @MainActor [weak self] in
            do {
                let raw = try await AIChatClient.chatOffMain(
                    config: config,
                    messages: [["role": "system", "content": system], ["role": "user", "content": user]],
                    maxTokens: 4096,
                    temperature: 0.1,
                    timeout: 90
                )
                guard let self else { return }
                var code = AICodeText.extractCode(from: raw)
                guard !code.isEmpty else {
                    self.statusMessage = L10n("ai.edit.empty")
                    return
                }
                // Abort if the buffer changed under us while the request was in flight.
                guard self.focusedTabID == tabID,
                      let tab = self.focusedTab,
                      (tab.content as NSString).length >= NSMaxRange(range),
                      (tab.content as NSString).substring(with: range) == original else {
                    self.statusMessage = L10n("ai.edit.stale")
                    return
                }
                if original.hasSuffix("\n"), !code.hasSuffix("\n") { code += "\n" }
                self.onReplaceTextInActiveEditor?(range, code)
                self.statusMessage = L10n("ai.edit.applied")
            } catch is CancellationError {
                return
            } catch {
                self?.statusMessage = L10n("ai.chat.errorFormat", error.localizedDescription)
            }
        }
    }
}

extension AIChatClient {
    /// Runs the request off the main actor while keeping task cancellation wired through.
    static func chatOffMain(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double,
        timeout: TimeInterval
    ) async throws -> String {
        let work = Task.detached(priority: .userInitiated) {
            try await AIChatClient.chat(
                config: config, messages: messages,
                maxTokens: maxTokens, temperature: temperature, timeout: timeout
            )
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

// MARK: - Chat store

struct AIChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant, error }
    let id = UUID()
    let role: Role
    let text: String
}

@MainActor
final class AIChatStore: ObservableObject {
    static let shared = AIChatStore()

    @Published private(set) var messages: [AIChatMessage] = []
    @Published var input: String = ""
    @Published var includeContext: Bool = true
    @Published private(set) var isSending = false
    @Published var focusNonce = 0
    @Published private(set) var availableModels: [AIModelInfo] = []
    @Published private(set) var balance: AIBalanceInfo?
    @Published private(set) var isRefreshingMeta: Bool = false

    private var task: Task<Void, Never>?
    private var metaTask: Task<Void, Never>?
    private var lastMetaEndpoint: String = ""
    private var lastMetaRefreshAt: Date = .distantPast
    private let maxHistoryMessages = 12

    private static let systemPrompt = """
    You are an AI coding assistant built into the SwiftFlash code editor.
    Answer concisely and precisely, in the same language the user writes in.
    Put code in fenced Markdown code blocks. When asked to change code, reply with the complete changed code in one block so it can be applied directly.
    """

    func clear() {
        cancel()
        messages = []
    }

    func adoptConversation(_ newMessages: [AIChatMessage]) {
        guard !newMessages.isEmpty else { return }
        cancel()
        messages = newMessages
    }

    func cancel() {
        task?.cancel()
        task = nil
        isSending = false
    }

    func refreshMetadata(force: Bool = false) {
        guard let config = AIAssistantSettings.shared.resolvedChatConfig() else {
            availableModels = []
            balance = nil
            lastMetaEndpoint = ""
            return
        }
        let endpoint = config.apiURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !force, endpoint == lastMetaEndpoint, Date().timeIntervalSince(lastMetaRefreshAt) < 30 {
            return
        }
        metaTask?.cancel()
        isRefreshingMeta = true
        lastMetaEndpoint = endpoint
        lastMetaRefreshAt = Date()

        metaTask = Task { [weak self] in
            async let modelsResult = Task.detached(priority: .utility) {
                try? await AIChatClient.fetchModels(config: config)
            }.value
            async let balanceResult = Task.detached(priority: .utility) {
                await AIChatClient.fetchBalance(config: config)
            }.value

            let (models, bal) = await (modelsResult, balanceResult)
            guard let self, !Task.isCancelled else { return }
            if let models {
                self.availableModels = models
            }
            self.balance = bal
            self.isRefreshingMeta = false
        }
    }

    func send(_ rawText: String? = nil, workspace: WorkspaceState) {
        let text = (rawText ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard AIAssistantSettings.shared.chatEnabled, !text.isEmpty, !isSending else { return }
        if rawText == nil { input = "" }

        messages.append(AIChatMessage(role: .user, text: text))

        guard let config = AIAssistantSettings.shared.resolvedChatConfig() else {
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.notConfigured")))
            return
        }

        var apiMessages: [[String: String]] = [["role": "system", "content": Self.systemPrompt]]
        let history = messages.filter { $0.role != .error }.suffix(maxHistoryMessages)
        for (index, message) in history.enumerated() {
            var content = message.text
            // Attach editor context to the latest user turn only.
            if index == history.count - 1, message.role == .user, includeContext,
               let ctx = workspace.aiEditorContext(),
               !InlineCompletionEngine.isSensitive(path: ctx.fileName) {
                content += "\n\n" + Self.contextBlock(ctx)
            }
            apiMessages.append(["role": message.role == .user ? "user" : "assistant", "content": content])
        }

        isSending = true
        task = Task { [weak self] in
            do {
                let raw = try await AIChatClient.chatOffMain(
                    config: config, messages: apiMessages,
                    maxTokens: 2048, temperature: 0.3, timeout: 90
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
                if self.balance != nil {
                    self.refreshMetadata(force: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.messages.append(AIChatMessage(
                    role: .error, text: L10n("ai.chat.errorFormat", error.localizedDescription)
                ))
                self.isSending = false
            }
        }
    }

    private static func contextBlock(_ ctx: AIEditorContext) -> String {
        if let selection = ctx.selection {
            return "[Current file: \(ctx.fileName) (\(ctx.language))]\nSelected code:\n```\n\(selection)\n```"
        }
        return "[Current file: \(ctx.fileName) (\(ctx.language))]\nCode around the cursor:\n```\n\(ctx.surroundingText)\n```"
    }
}
