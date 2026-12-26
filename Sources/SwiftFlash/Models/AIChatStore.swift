import AppKit
import Combine
import Foundation

// MARK: - AI Request & Apply Safety Models

enum AIRequestIntent: String, Equatable, Sendable {
    case ask
    case explain
    case edit
}

struct AISelectionSnapshot: Equatable, Sendable {
    let projectRootPath: String
    let tabID: UUID
    let fileURL: URL?
    let fileName: String
    let language: String
    let range: NSRange
    let exactText: String
    let documentVersion: UInt64

    func matches(_ other: AISelectionSnapshot) -> Bool {
        projectRootPath == other.projectRootPath
            && tabID == other.tabID
            && fileURL?.standardized == other.fileURL?.standardized
            && range == other.range
            && documentVersion == other.documentVersion
            && DocumentPolicy.identical(exactText, other.exactText)
    }
}

enum AISelectionContextState: Equatable, Sendable {
    case full(AISelectionSnapshot)
    case truncated(originalCharCount: Int, sentCharCount: Int)
    case sensitiveSuppressed
    case notSent
}

enum AIApplyDecision: Equatable, Sendable {
    case allowed
    case blocked(reasonKey: String)

    var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }

    @MainActor
    var localizedReason: String? {
        switch self {
        case .allowed: return nil
        case .blocked(let key): return L10n(key)
        }
    }
}

// MARK: - Editor context

struct AIEditorContext {
    let tabID: UUID
    let fileURL: URL?
    let fileName: String
    let language: String
    let documentVersion: UInt64
    let isVirtualTab: Bool
    let isSensitiveContext: Bool
    /// Selected text safe to attach to an AI prompt (capped at `AICodeText.maxContextChars`, nil if none or sensitive).
    let selection: String?
    /// Full unclamped selection text in the buffer for verification/length accounting (never sent when truncated or sensitive).
    let fullSelectionText: String?
    let selectionRange: NSRange
    let originalSelectionCharCount: Int
    let isSelectionTruncated: Bool
    /// Code around the cursor (used when nothing is selected; empty when sensitive context is suppressed).
    let surroundingText: String
}

typealias AIChatTransport = @Sendable (
    _ config: CommitMessageAIConfig,
    _ messages: [[String: String]],
    _ maxTokens: Int,
    _ temperature: Double,
    _ timeout: TimeInterval
) async throws -> AIChatResponse

struct AIChatSanitizedReply: Equatable, Sendable {
    let text: String
    let finishReason: String?
    let isTruncated: Bool

    var isEmpty: Bool { text.isEmpty }
}

enum AICodeText {
    static let maxContextChars = 6_000

    private static let thinkBlockRegex = try! NSRegularExpression(
        pattern: #"<think\b[^>]*>[\s\S]*?(</think>|$)"#,
        options: [.caseInsensitive]
    )

    static func stripThinking(_ raw: String) -> String {
        thinkBlockRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(raw.startIndex..., in: raw),
            withTemplate: ""
        )
    }

    /// Sanitizes an AI chat response by stripping `<think>` blocks, trimming whitespace,
    /// and computing whether the reply was truncated by token limit or an unclosed code fence.
    static func sanitizeReply(_ response: AIChatResponse) -> AIChatSanitizedReply {
        let cleaned = stripThinking(response.content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isTruncated = response.isTruncatedByLength
            || hasUnclosedCodeFence(in: response.content)
        return AIChatSanitizedReply(
            text: cleaned,
            finishReason: response.finishReason,
            isTruncated: isTruncated
        )
    }

    /// Slices conversation history after `boundaryIndex`, drops `.error` turns, caps to `maxCount`,
    /// and removes any orphaned leading `.assistant` turns so requests always start with a user turn.
    static func trimmedHistoryMessages(
        from messages: [AIChatMessage],
        boundaryIndex: Int,
        maxCount: Int
    ) -> [AIChatMessage] {
        guard maxCount > 0, !messages.isEmpty else { return [] }
        let safeBoundary = max(0, min(boundaryIndex, messages.count))
        var history = Array(messages[safeBoundary...].filter { $0.role != .error }.suffix(maxCount))
        while history.first?.role == .assistant {
            history.removeFirst()
        }
        return history
    }

    /// Parses inline Markdown while preserving whitespace, falling back to plain text.
    static func inlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    @MainActor
    static func copyToPasteboard(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Detects unclosed Markdown code fences (or an unclosed `<think>` reasoning tag) indicating a truncated reply.
    static func hasUnclosedCodeFence(in raw: String) -> Bool {
        let lower = raw.lowercased()
        if let openThink = lower.range(of: "<think") {
            let afterOpen = lower[openThink.upperBound...]
            if !afterOpen.contains("</think>") {
                return true
            }
        }
        let cleaned = stripThinking(raw).replacingOccurrences(of: "\r\n", with: "\n")
        let lines = cleaned.components(separatedBy: "\n")
        var openFenceLength: Int?

        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            var backticks = 0
            for ch in trimmed {
                if ch == "`" { backticks += 1 } else { break }
            }
            if let needed = openFenceLength {
                if backticks >= needed {
                    let rest = trimmed.dropFirst(backticks)
                    if rest.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                        openFenceLength = nil
                    }
                }
            } else if backticks >= 3 {
                let rest = trimmed.dropFirst(backticks)
                let closingMarker = String(repeating: "`", count: backticks)
                // If an inline fence opens and closes on the same line, treat it as closed.
                if !rest.contains(closingMarker) {
                    openFenceLength = backticks
                }
            }
        }
        return openFenceLength != nil
    }

    static func isValidUTF16Range(_ range: NSRange, in text: NSString) -> Bool {
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= text.length else {
            return false
        }
        return isValidUTF16Boundary(range.location, in: text)
            && isValidUTF16Boundary(NSMaxRange(range), in: text)
    }

    static func isValidUTF16Boundary(_ offset: Int, in text: NSString) -> Bool {
        guard offset >= 0, offset <= text.length else { return false }
        guard offset > 0, offset < text.length else { return true }
        let prev = text.character(at: offset - 1)
        let curr = text.character(at: offset)
        let isHighSurrogate = (0xD800...0xDBFF).contains(prev)
        let isLowSurrogate = (0xDC00...0xDFFF).contains(curr)
        return !(isHighSurrogate && isLowSurrogate)
    }

    /// Evaluates whether an inline AI assistant reply can perform one-click whole-selection replacement.
    static func evaluateInlineApply(message: AIChatMessage, code: String) -> AIApplyDecision {
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .blocked(reasonKey: "ai.edit.empty")
        }
        if message.isTruncatedResponse {
            return .blocked(reasonKey: "ai.apply.blockedTruncatedResponse")
        }
        if message.requestIntent == .explain {
            return .blocked(reasonKey: "ai.apply.blockedExplanationOnly")
        }
        switch message.selectionContextState {
        case .full:
            return .allowed
        case .truncated:
            return .blocked(reasonKey: "ai.apply.blockedTruncatedSelection")
        case .sensitiveSuppressed:
            return .blocked(reasonKey: "ai.apply.blockedSensitiveContext")
        case .notSent:
            return .blocked(reasonKey: "ai.apply.blockedSelectionNotSent")
        }
    }

    /// Evaluates whether a sidebar chat code block is eligible to be applied to the current editor selection/caret.
    static func evaluateSidebarApply(message: AIChatMessage?, code: String) -> AIApplyDecision {
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .blocked(reasonKey: "ai.edit.empty")
        }
        if message?.isTruncatedResponse == true {
            return .blocked(reasonKey: "ai.apply.blockedTruncatedResponse")
        }
        return .allowed
    }

    /// Pulls code out of a model reply: first fenced block if present, otherwise the whole text.
    static func extractCode(from raw: String) -> String {
        var text = stripThinking(raw)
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
    var aiProjectScopeKey: String {
        hasWorkspaceOpen ? rootURL.standardized.path : "__empty__:\(workspaceID.uuidString)"
    }

    /// Determines whether a tab (regular file, symlink, Markdown preview, file comparison, or Git Diff virtual tab)
    /// contains or references any sensitive path. Fails closed if underlying virtual/symlink paths cannot be safely resolved.
    func isTabSensitiveForAI(_ tab: EditorTab) -> Bool {
        if tab.virtualKey == nil {
            return InlineCompletionEngine.isSensitive(url: tab.url, path: tab.url?.path, fileName: tab.title)
        }

        if tab.isTerminalToolTab {
            return true
        }

        if tab.isMarkdownPreview {
            let sourceURL = markdownPreviewSourceURL(for: tab.id) ?? tab.url
            if let sourceURL {
                return InlineCompletionEngine.isSensitive(url: sourceURL, path: sourceURL.path, fileName: tab.title)
            }
            // Preview without a verifiable source URL fails closed if title/key is suspicious or unresolvable.
            let strippedKey = tab.virtualKey.map { String($0.dropFirst(EditorTab.markdownPreviewKeyPrefix.count)) }
            if let strippedKey, InlineCompletionEngine.isSensitive(path: strippedKey) {
                return true
            }
            return InlineCompletionEngine.isSensitive(path: tab.title)
        }

        // Virtual diff / comparison tab: must have a verifiable session; fail closed otherwise.
        guard let key = tab.virtualKey, let session = gitWorkflow.diffSessionsByKey[key] else {
            return true
        }

        switch session.origin {
        case .files(let left, let right):
            if InlineCompletionEngine.isSensitive(url: left, path: left.path, fileName: left.lastPathComponent) {
                return true
            }
            if InlineCompletionEngine.isSensitive(url: right, path: right.path, fileName: right.lastPathComponent) {
                return true
            }
            return false

        case .externalConflict(let conflict):
            return InlineCompletionEngine.isSensitive(
                url: conflict.fileURL,
                path: conflict.fileURL.path,
                fileName: conflict.fileURL.lastPathComponent
            )

        case .git(let source):
            let repoRoot = verifiedGitRepoTopLevel() ?? rootURL
            func isSensitiveRelative(_ rel: String) -> Bool {
                if InlineCompletionEngine.isSensitive(path: rel) { return true }
                let joined = repoRoot.appendingPathComponent(rel)
                return InlineCompletionEngine.isSensitive(url: joined, path: joined.path, fileName: joined.lastPathComponent)
            }

            if let rel = session.parsed.relativePath, isSensitiveRelative(rel) {
                return true
            }
            switch source {
            case .uncommittedFile(let rel, _):
                if isSensitiveRelative(rel) { return true }
            case .commit(_, _, let filePath):
                if let filePath, isSensitiveRelative(filePath) { return true }
            case .uncommittedAll, .stash:
                break
            }

            if InlineCompletionEngine.isSensitiveDiffText(session.parsed.rawUnifiedDiff, repoRoot: repoRoot) {
                return true
            }
            if !DocumentPolicy.identical(tab.content, session.parsed.rawUnifiedDiff),
               InlineCompletionEngine.isSensitiveDiffText(tab.content, repoRoot: repoRoot) {
                return true
            }
            return false
        }
    }

    func aiEditorContext() -> AIEditorContext? {
        guard let tab = focusedTab else { return nil }
        let isSensitive = isTabSensitiveForAI(tab)
        let content = tab.content
        let ns = content as NSString
        var range = onGetSelectedRangeInActiveEditor?() ?? NSRange(location: 0, length: 0)
        range.location = max(0, min(range.location, ns.length))
        range.length = max(0, min(range.length, ns.length - range.location))

        let fullSelectionText: String? = range.length > 0 ? ns.substring(with: range) : nil
        let originalSelectionCharCount = fullSelectionText?.count ?? 0
        let isSelectionTruncated = originalSelectionCharCount > AICodeText.maxContextChars

        let safeSelection: String?
        let surrounding: String
        if isSensitive {
            safeSelection = nil
            surrounding = ""
        } else {
            if let full = fullSelectionText {
                safeSelection = isSelectionTruncated ? String(full.prefix(AICodeText.maxContextChars)) : full
            } else {
                safeSelection = nil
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
            var around = ns.substring(with: window)
            if around.count > AICodeText.maxContextChars {
                around = String(around.prefix(AICodeText.maxContextChars))
            }
            surrounding = around
        }

        return AIEditorContext(
            tabID: tab.id,
            fileURL: tab.url,
            fileName: tab.url?.lastPathComponent ?? tab.title,
            language: tab.language.rawValue,
            documentVersion: tab.contentVersion,
            isVirtualTab: tab.virtualKey != nil,
            isSensitiveContext: isSensitive,
            selection: safeSelection,
            fullSelectionText: fullSelectionText,
            selectionRange: range,
            originalSelectionCharCount: originalSelectionCharCount,
            isSelectionTruncated: isSelectionTruncated,
            surroundingText: surrounding
        )
    }

    func showAIChat() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        aiChatStore.switchProject(to: aiProjectScopeKey)
        if let onShowAISidebarAction {
            onShowAISidebarAction()
        } else {
            isAISidebarVisible = true
        }
        aiChatStore.focusNonce &+= 1
    }

    func toggleAISidebar() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        aiChatStore.switchProject(to: aiProjectScopeKey)
        if let onToggleAISidebarAction {
            onToggleAISidebarAction()
        } else {
            isAISidebarVisible.toggle()
        }
        if isAISidebarVisible {
            aiChatStore.focusNonce &+= 1
        }
    }

    /// Opens inline AI dialog for the selection (if present), otherwise opens the right AI sidebar.
    func aiExplainSelection() {
        guard AIAssistantSettings.shared.chatEnabled else {
            statusMessage = L10n("ai.chat.disabled")
            return
        }
        if let ctx = aiEditorContext(), ctx.selectionRange.length > 0, !ctx.isVirtualTab,
           let openInline = onOpenInlineAIRequested {
            openInline(L10n("ai.chat.explainPrompt"), true)
            return
        }
        showAIChat()
        aiChatStore.send(L10n("ai.chat.explainPrompt"), workspace: self, intent: .explain)
    }

    private func confirmOverlongSelectionOverwrite(selectedChars: Int) -> Bool {
        if let handler = aiOverlongApplyConfirmationHandler {
            return handler(selectedChars, AICodeText.maxContextChars)
        }
        guard isProductionDefaults else {
            return false
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n("ai.apply.overlongConfirmTitle")
        alert.informativeText = L10n("ai.apply.overlongConfirmMessageFormat", selectedChars, AICodeText.maxContextChars)
        alert.addButton(withTitle: L10n("common.cancel"))
        alert.addButton(withTitle: L10n("ai.apply.overlongConfirmReplace"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Replaces the current selection (or inserts at the caret) with code from a sidebar chat reply.
    /// Verifies target editor, tab identity, document version, exact selection bytes, and execution result.
    @discardableResult
    func aiApplyCode(_ code: String, from message: AIChatMessage? = nil) -> Bool {
        let decision = AICodeText.evaluateSidebarApply(message: message, code: code)
        if case .blocked(let reasonKey) = decision {
            statusMessage = L10n(reasonKey)
            return false
        }

        guard !isTornDown,
              let tab = focusedTab,
              tab.virtualKey == nil,
              !tab.isReadOnlyOnDisk,
              let ctx = aiEditorContext() else {
            statusMessage = L10n("ai.edit.noEditor")
            return false
        }

        // Verify an active editor view is mounted before claiming apply.
        let verifiedReplacer = onApplyVerifiedTextReplacementInActiveEditor
        let legacyReplacer = onReplaceTextInActiveEditor
        guard verifiedReplacer != nil || legacyReplacer != nil else {
            statusMessage = L10n("ai.edit.noEditor")
            return false
        }

        // Never silently overwrite an overlong (> 6,000 char) selection from the sidebar.
        if ctx.isSelectionTruncated {
            guard confirmOverlongSelectionOverwrite(selectedChars: ctx.originalSelectionCharCount) else {
                statusMessage = L10n("ai.apply.blockedTruncatedSelection")
                return false
            }
        }

        let range = ctx.selectionRange
        let original = ctx.fullSelectionText ?? ""
        let expectedTabID = tab.id
        let expectedVersion = tab.contentVersion

        if let verifiedReplacer {
            let applied = verifiedReplacer(expectedTabID, expectedVersion, range, original, code)
            guard applied else {
                statusMessage = (focusedTab?.id == expectedTabID && focusedTab?.virtualKey == nil)
                    ? L10n("ai.edit.stale")
                    : L10n("ai.edit.noEditor")
                return false
            }
            statusMessage = L10n("ai.edit.applied")
            return true
        }

        // Fallback path for lightweight tests registering only `onReplaceTextInActiveEditor`.
        let ns = tab.content as NSString
        guard focusedTab?.id == expectedTabID,
              focusedTab?.contentVersion == expectedVersion,
              AICodeText.isValidUTF16Range(range, in: ns),
              DocumentPolicy.identical(ns.substring(with: range), original) else {
            statusMessage = L10n("ai.edit.stale")
            return false
        }
        legacyReplacer?(range, code)
        statusMessage = L10n("ai.edit.applied")
        return true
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
        guard ctx.selectionRange.length > 0 else {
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
}

extension AIChatClient {
    static let defaultOffMainTransport: AIChatTransport = { config, messages, maxTokens, temperature, timeout in
        try await AIChatClient.chatOffMainDetailed(
            config: config,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            timeout: timeout
        )
    }

    /// Runs the request off the main actor while keeping task cancellation wired through.
    static func chatOffMainDetailed(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double,
        timeout: TimeInterval
    ) async throws -> AIChatResponse {
        let work = Task.detached(priority: .userInitiated) {
            try await AIChatClient.chatDetailed(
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

    static func chatOffMain(
        config: CommitMessageAIConfig,
        messages: [[String: String]],
        maxTokens: Int,
        temperature: Double,
        timeout: TimeInterval
    ) async throws -> String {
        try await chatOffMainDetailed(
            config: config,
            messages: messages,
            maxTokens: maxTokens,
            temperature: temperature,
            timeout: timeout
        ).content
    }
}

// MARK: - Chat store

struct AIChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, error }
    let id = UUID()
    let role: Role
    let text: String
    let finishReason: String?
    let isTruncatedResponse: Bool
    let requestIntent: AIRequestIntent
    let selectionContextState: AISelectionContextState
    let endpointSignature: String?

    init(
        role: Role,
        text: String,
        finishReason: String? = nil,
        isTruncatedResponse: Bool = false,
        requestIntent: AIRequestIntent = .ask,
        selectionContextState: AISelectionContextState = .notSent,
        endpointSignature: String? = nil
    ) {
        self.role = role
        self.text = text
        self.finishReason = finishReason
        self.isTruncatedResponse = isTruncatedResponse
        self.requestIntent = requestIntent
        self.selectionContextState = selectionContextState
        self.endpointSignature = endpointSignature
    }

    @MainActor
    static func fromResponse(
        _ response: AIChatResponse,
        intent: AIRequestIntent,
        selectionContextState: AISelectionContextState,
        endpointSignature: String?
    ) -> AIChatMessage {
        let sanitized = AICodeText.sanitizeReply(response)
        return AIChatMessage(
            role: sanitized.isEmpty ? .error : .assistant,
            text: sanitized.isEmpty ? L10n("ai.chat.emptyReply") : sanitized.text,
            finishReason: sanitized.finishReason,
            isTruncatedResponse: sanitized.isTruncated,
            requestIntent: intent,
            selectionContextState: selectionContextState,
            endpointSignature: endpointSignature
        )
    }

    @MainActor
    static func fromError(_ error: Error, endpointSignature: String?) -> AIChatMessage {
        AIChatMessage(
            role: .error,
            text: L10n("ai.chat.errorFormat", error.localizedDescription),
            endpointSignature: endpointSignature
        )
    }
}

@MainActor
final class AIChatStore: ObservableObject {
    typealias ChatTransport = AIChatTransport
    typealias ModelsFetcher = @Sendable (_ config: CommitMessageAIConfig) async throws -> [AIModelInfo]
    typealias BalanceFetcher = @Sendable (_ config: CommitMessageAIConfig) async -> AIBalanceInfo?

    private struct ProjectChatSession {
        var messages: [AIChatMessage]
        var input: String
        var includeContext: Bool
        var activeEndpointSignature: String?
        var historyBoundaryIndex: Int
        var contextNotice: String?
    }

    /// Fallback instance kept only for legacy callers; each window owns an isolated `WorkspaceState.aiChatStore`.
    static let shared = AIChatStore()

    @Published private(set) var messages: [AIChatMessage] = []
    @Published var input: String = ""
    @Published var includeContext: Bool = true
    @Published private(set) var isSending = false
    @Published var focusNonce = 0
    @Published private(set) var availableModels: [AIModelInfo] = []
    @Published private(set) var balance: AIBalanceInfo?
    @Published private(set) var isRefreshingMeta: Bool = false
    @Published private(set) var contextNotice: String? = nil

    /// Injectable hooks for deterministic offline tests (never touch network/Keychain in tests).
    var chatTransport: ChatTransport = AIChatClient.defaultOffMainTransport
    var modelsFetcher: ModelsFetcher = { config in
        try await AIChatClient.fetchModels(config: config)
    }
    var balanceFetcher: BalanceFetcher = { config in
        await AIChatClient.fetchBalance(config: config)
    }
    var configProvider: (() -> CommitMessageAIConfig?)?
    var isChatEnabledProvider: (() -> Bool)?

    private(set) var currentProjectKey: String = ""
    private var projectSessions: [String: ProjectChatSession] = [:]
    private var projectSessionOrder: [String] = []
    private static let maxCachedProjectSessions = 8

    private var activeEndpointSignature: String?
    private var historyBoundaryIndex: Int = 0
    private var sessionGeneration: UInt64 = 0

    private var task: Task<Void, Never>?
    private var metaTask: Task<Void, Never>?
    private var metaRequestGeneration: UInt64 = 0
    private var lastMetaSignature: String = ""
    private var loadedMetaSignature: String = ""
    private var lastMetaRefreshAt: Date = .distantPast
    private let maxHistoryMessages = 12

    private static let systemPrompt = """
    You are an AI coding assistant built into the SwiftFlash code editor.
    Answer concisely and precisely, in the same language the user writes in.
    Put code in fenced Markdown code blocks. When asked to change code, reply with the complete changed code in one block so it can be applied directly.
    """

    func switchProject(to newProjectKey: String) {
        guard !newProjectKey.isEmpty, newProjectKey != currentProjectKey else { return }
        cancel()
        sessionGeneration &+= 1

        if !currentProjectKey.isEmpty {
            saveSession(for: currentProjectKey)
        }
        currentProjectKey = newProjectKey

        if let restored = projectSessions[newProjectKey] {
            messages = restored.messages
            input = restored.input
            includeContext = restored.includeContext
            activeEndpointSignature = restored.activeEndpointSignature
            historyBoundaryIndex = restored.historyBoundaryIndex
            contextNotice = restored.contextNotice
            touchProjectSessionLRU(newProjectKey)
        } else {
            messages = []
            input = ""
            activeEndpointSignature = nil
            historyBoundaryIndex = 0
            contextNotice = nil
        }
    }

    private func saveSession(for key: String) {
        projectSessions[key] = ProjectChatSession(
            messages: messages,
            input: input,
            includeContext: includeContext,
            activeEndpointSignature: activeEndpointSignature,
            historyBoundaryIndex: historyBoundaryIndex,
            contextNotice: contextNotice
        )
        touchProjectSessionLRU(key)
    }

    private func touchProjectSessionLRU(_ key: String) {
        projectSessionOrder.removeAll { $0 == key }
        projectSessionOrder.append(key)
        while projectSessionOrder.count > Self.maxCachedProjectSessions {
            let evicted = projectSessionOrder.removeFirst()
            if evicted != currentProjectKey {
                projectSessions.removeValue(forKey: evicted)
            }
        }
    }

    func clear() {
        cancel()
        sessionGeneration &+= 1
        messages = []
        activeEndpointSignature = nil
        historyBoundaryIndex = 0
        contextNotice = nil
        if !currentProjectKey.isEmpty {
            saveSession(for: currentProjectKey)
        }
    }

    func adoptConversation(
        _ newMessages: [AIChatMessage],
        projectKey: String? = nil,
        endpointSignature: String? = nil
    ) {
        guard !newMessages.isEmpty else { return }
        if let projectKey, !projectKey.isEmpty {
            switchProject(to: projectKey)
        }
        cancel()
        sessionGeneration &+= 1
        messages = newMessages
        activeEndpointSignature = endpointSignature ?? newMessages.last(where: { $0.endpointSignature != nil })?.endpointSignature
        historyBoundaryIndex = 0
        contextNotice = nil
        if !currentProjectKey.isEmpty {
            saveSession(for: currentProjectKey)
        }
    }

    func cancel() {
        sessionGeneration &+= 1
        task?.cancel()
        task = nil
        isSending = false
    }

    private func resolvedChatConfig() -> CommitMessageAIConfig? {
        if let configProvider {
            return configProvider()
        }
        return AIAssistantSettings.shared.resolvedChatConfig()
    }

    func cancelMetadataRefresh(clearCache: Bool = false) {
        metaRequestGeneration &+= 1
        metaTask?.cancel()
        metaTask = nil
        isRefreshingMeta = false
        if clearCache {
            availableModels = []
            balance = nil
            lastMetaSignature = ""
            loadedMetaSignature = ""
            lastMetaRefreshAt = .distantPast
        }
    }

    private nonisolated static func runOffMainCancellable<T: Sendable>(
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () async -> T
    ) async -> T {
        let work = Task.detached(priority: priority) {
            await operation()
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    @discardableResult
    func refreshMetadata(force: Bool = false) -> Task<Void, Never>? {
        guard let config = resolvedChatConfig() else {
            cancelMetadataRefresh(clearCache: true)
            return nil
        }
        let signature = AIChatClient.metadataSignature(for: config)
        if !force,
           signature == lastMetaSignature,
           signature == loadedMetaSignature,
           !isRefreshingMeta,
           Date().timeIntervalSince(lastMetaRefreshAt) < 30 {
            return nil
        }

        // Never retain another account/endpoint's cached models or balance across a config switch.
        if signature != loadedMetaSignature {
            availableModels = []
            balance = nil
            loadedMetaSignature = ""
        }

        metaTask?.cancel()
        metaRequestGeneration &+= 1
        let expectedGeneration = metaRequestGeneration
        isRefreshingMeta = true
        lastMetaSignature = signature
        lastMetaRefreshAt = Date()

        let fetchModels = modelsFetcher
        let fetchBalance = balanceFetcher

        let newMetaTask = Task { [weak self] in
            async let modelsResult: [AIModelInfo]? = Self.runOffMainCancellable {
                guard !Task.isCancelled else { return nil }
                return try? await fetchModels(config)
            }
            async let balanceResult: AIBalanceInfo? = Self.runOffMainCancellable {
                guard !Task.isCancelled else { return nil }
                return await fetchBalance(config)
            }

            let (models, bal) = await (modelsResult, balanceResult)
            guard let self,
                  !Task.isCancelled,
                  self.metaRequestGeneration == expectedGeneration,
                  self.lastMetaSignature == signature else { return }

            // Re-validate live config so a stale request never writes back after config changed/invalidated.
            guard let liveConfig = self.resolvedChatConfig(),
                  AIChatClient.metadataSignature(for: liveConfig) == signature else {
                self.availableModels = []
                self.balance = nil
                self.loadedMetaSignature = ""
                self.lastMetaSignature = ""
                self.lastMetaRefreshAt = .distantPast
                self.isRefreshingMeta = false
                self.metaTask = nil
                return
            }

            if let models {
                self.availableModels = models
                self.loadedMetaSignature = signature
            } else if self.loadedMetaSignature != signature {
                self.availableModels = []
            }
            if let bal {
                self.balance = bal
                self.loadedMetaSignature = signature
            } else {
                self.balance = nil
            }
            if models == nil && bal == nil {
                self.lastMetaRefreshAt = .distantPast
            } else {
                self.lastMetaRefreshAt = Date()
            }
            self.isRefreshingMeta = false
            self.metaTask = nil
        }
        metaTask = newMetaTask
        return newMetaTask
    }

    @discardableResult
    func send(
        _ rawText: String? = nil,
        workspace: WorkspaceState,
        intent: AIRequestIntent = .ask
    ) -> Task<Void, Never>? {
        switchProject(to: workspace.aiProjectScopeKey)

        let chatEnabled = isChatEnabledProvider?() ?? AIAssistantSettings.shared.chatEnabled
        let text = (rawText ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard chatEnabled, !text.isEmpty, !isSending else { return nil }
        if rawText == nil { input = "" }

        guard let config = resolvedChatConfig() else {
            messages.append(AIChatMessage(role: .user, text: text, requestIntent: intent))
            messages.append(AIChatMessage(role: .error, text: L10n("ai.chat.notConfigured")))
            return nil
        }

        let currentSignature = AIChatClient.endpointSignature(for: config)
        // Do not auto-forward prior history across a provider/endpoint switch.
        if let previousSignature = activeEndpointSignature, previousSignature != currentSignature {
            historyBoundaryIndex = messages.count
        }
        activeEndpointSignature = currentSignature

        messages.append(AIChatMessage(
            role: .user,
            text: text,
            requestIntent: intent,
            endpointSignature: currentSignature
        ))

        let editorCtx = includeContext ? workspace.aiEditorContext() : nil
        let attachedContextBlock: String?
        let selectionContextState: AISelectionContextState
        if let ctx = editorCtx {
            if ctx.isSensitiveContext {
                attachedContextBlock = nil
                selectionContextState = .sensitiveSuppressed
                contextNotice = L10n("ai.chat.sensitiveContextSkipped")
            } else {
                attachedContextBlock = Self.contextBlock(ctx)
                if let full = ctx.fullSelectionText, ctx.selectionRange.length > 0 {
                    if ctx.isSelectionTruncated {
                        selectionContextState = .truncated(
                            originalCharCount: ctx.originalSelectionCharCount,
                            sentCharCount: ctx.selection?.count ?? AICodeText.maxContextChars
                        )
                        contextNotice = L10n("ai.chat.selectionTruncatedNoticeFormat", ctx.originalSelectionCharCount, AICodeText.maxContextChars)
                    } else {
                        selectionContextState = .full(AISelectionSnapshot(
                            projectRootPath: workspace.aiProjectScopeKey,
                            tabID: ctx.tabID,
                            fileURL: ctx.fileURL,
                            fileName: ctx.fileName,
                            language: ctx.language,
                            range: ctx.selectionRange,
                            exactText: full,
                            documentVersion: ctx.documentVersion
                        ))
                        contextNotice = nil
                    }
                } else {
                    selectionContextState = .notSent
                    contextNotice = nil
                }
            }
        } else {
            attachedContextBlock = nil
            selectionContextState = .notSent
            contextNotice = nil
        }

        var apiMessages: [[String: String]] = [["role": "system", "content": Self.systemPrompt]]
        let history = AICodeText.trimmedHistoryMessages(
            from: messages,
            boundaryIndex: historyBoundaryIndex,
            maxCount: maxHistoryMessages
        )
        let latestUserIndex = history.lastIndex(where: { $0.role == .user })
        for (index, message) in history.enumerated() {
            var content = message.text
            // Attach editor context to the latest user turn only.
            if index == latestUserIndex, let attachedContextBlock {
                content += "\n\n" + attachedContextBlock
            }
            apiMessages.append(["role": message.role == .user ? "user" : "assistant", "content": content])
        }

        isSending = true
        let expectedProjectKey = currentProjectKey
        let expectedGeneration = sessionGeneration
        let transport = chatTransport

        let newTask = Task { [weak self] in
            do {
                let response = try await transport(config, apiMessages, 2048, 0.3, 90)
                guard let self,
                      !Task.isCancelled,
                      self.currentProjectKey == expectedProjectKey,
                      self.sessionGeneration == expectedGeneration else { return }
                self.messages.append(AIChatMessage.fromResponse(
                    response,
                    intent: intent,
                    selectionContextState: selectionContextState,
                    endpointSignature: currentSignature
                ))
                self.isSending = false
                self.task = nil
                if self.balance != nil {
                    self.refreshMetadata(force: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.currentProjectKey == expectedProjectKey,
                      self.sessionGeneration == expectedGeneration else { return }
                self.messages.append(AIChatMessage.fromError(error, endpointSignature: currentSignature))
                self.isSending = false
                self.task = nil
            }
        }
        task = newTask
        return newTask
    }

    private static func contextBlock(_ ctx: AIEditorContext) -> String {
        if let selection = ctx.selection {
            return "[Current file: \(ctx.fileName) (\(ctx.language))]\nSelected code:\n```\n\(selection)\n```"
        }
        return "[Current file: \(ctx.fileName) (\(ctx.language))]\nCode around the cursor:\n```\n\(ctx.surroundingText)\n```"
    }
}
