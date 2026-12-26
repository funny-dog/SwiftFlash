import AppKit
import SwiftUI

// MARK: - Shared Stateless AI Chat Presentation Components

struct AIChatPresentationStyle: Equatable, Sendable {
    let userHorizontalPadding: CGFloat
    let userVerticalPadding: CGFloat
    let userCornerRadius: CGFloat
    let assistantSegmentSpacing: CGFloat
    let codeHeaderSpacing: CGFloat
    let codeHorizontalPadding: CGFloat
    let codeHeaderVerticalPadding: CGFloat
    let codeBodyBottomPadding: CGFloat
    let codeCornerRadius: CGFloat

    static let sidebar = AIChatPresentationStyle(
        userHorizontalPadding: 10,
        userVerticalPadding: 7,
        userCornerRadius: 8,
        assistantSegmentSpacing: 8,
        codeHeaderSpacing: 10,
        codeHorizontalPadding: 10,
        codeHeaderVerticalPadding: 5,
        codeBodyBottomPadding: 8,
        codeCornerRadius: 7
    )

    static let inline = AIChatPresentationStyle(
        userHorizontalPadding: 8,
        userVerticalPadding: 5,
        userCornerRadius: 6,
        assistantSegmentSpacing: 6,
        codeHeaderSpacing: 8,
        codeHorizontalPadding: 8,
        codeHeaderVerticalPadding: 4,
        codeBodyBottomPadding: 6,
        codeCornerRadius: 6
    )
}

struct AIChatThinkingRowView: View {
    @ObservedObject private var themeManager = ThemeManager.shared

    private var metaFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1.5) }

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(L10n("ai.chat.thinking"))
                .font(themeManager.aiChatSwiftUIFont(size: metaFontSize))
                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
        }
    }
}

struct AIChatCodeBlockView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    let language: String
    let code: String
    let applyDecision: AIApplyDecision
    let applyButtonTitle: String
    let applyButtonHelp: String
    let style: AIChatPresentationStyle
    let onCopy: () -> Void
    let onApply: () -> Void

    private var codeFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1) }
    private var codeHeaderFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 2) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: style.codeHeaderSpacing) {
                Text(language.isEmpty ? "code" : language)
                    .font(themeManager.aiChatSwiftUIFont(size: codeHeaderFontSize, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                Spacer()
                Button(L10n("ai.chat.copy"), action: onCopy)
                Button(applyButtonTitle, action: onApply)
                    .disabled(!applyDecision.isAllowed)
                    .foregroundColor(Color(nsColor: applyDecision.isAllowed ? ZedTheme.function : ZedTheme.mutedText))
                    .help(applyDecision.localizedReason ?? applyButtonHelp)
            }
            .buttonStyle(.plain)
            .font(themeManager.aiChatSwiftUIFont(size: codeHeaderFontSize, weight: .medium))
            .foregroundColor(Color(nsColor: ZedTheme.function))
            .padding(.horizontal, style.codeHorizontalPadding)
            .padding(.vertical, style.codeHeaderVerticalPadding)

            if let reason = applyDecision.localizedReason {
                Text(reason)
                    .font(themeManager.aiChatSwiftUIFont(size: max(9.5, codeHeaderFontSize)))
                    .foregroundColor(Color.orange.opacity(0.9))
                    .padding(.horizontal, style.codeHorizontalPadding)
                    .padding(.bottom, style.codeHeaderVerticalPadding)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(themeManager.editorSwiftUIFont(size: codeFontSize))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .textSelection(.enabled)
                    .padding(.horizontal, style.codeHorizontalPadding)
                    .padding(.bottom, style.codeBodyBottomPadding)
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: style.codeCornerRadius, style: .continuous)
                .fill(Color.black.opacity(0.18))
        )
    }
}

struct AIChatMessageRowView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    let message: AIChatMessage
    let style: AIChatPresentationStyle
    let applyButtonTitle: String
    let applyButtonHelp: String
    let evaluateApply: (_ message: AIChatMessage, _ code: String) -> AIApplyDecision
    let onApply: (_ code: String, _ message: AIChatMessage) -> Void

    private var bodyFontSize: CGFloat { themeManager.aiChatFontSize }
    private var metaFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1.5) }

    var body: some View {
        switch message.role {
        case .user:
            Text(message.text)
                .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .textSelection(.enabled)
                .padding(.horizontal, style.userHorizontalPadding)
                .padding(.vertical, style.userVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: style.userCornerRadius, style: .continuous)
                        .fill(Color(nsColor: ZedTheme.function).opacity(0.14))
                )
        case .error:
            Text(message.text)
                .font(themeManager.aiChatSwiftUIFont(size: metaFontSize))
                .foregroundColor(.red.opacity(0.85))
                .textSelection(.enabled)
        case .assistant:
            VStack(alignment: .leading, spacing: style.assistantSegmentSpacing) {
                ForEach(AICodeText.segments(of: message.text)) { segment in
                    switch segment {
                    case .text(_, let text):
                        Text(AICodeText.inlineMarkdown(text))
                            .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .code(_, let language, let code):
                        AIChatCodeBlockView(
                            language: language,
                            code: code,
                            applyDecision: evaluateApply(message, code),
                            applyButtonTitle: applyButtonTitle,
                            applyButtonHelp: applyButtonHelp,
                            style: style,
                            onCopy: { AICodeText.copyToPasteboard(code) },
                            onApply: { onApply(code, message) }
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Sidebar AI Chat View

struct AIChatView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var store: AIChatStore
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var aiSettings = AIAssistantSettings.shared
    @ObservedObject private var commitSettings = CommitMessageSettingsStore.shared
    @FocusState private var inputFocused: Bool

    init(workspace: WorkspaceState) {
        self.workspace = workspace
        self._store = ObservedObject(wrappedValue: workspace.aiChatStore)
    }

    private var bodyFontSize: CGFloat { themeManager.aiChatFontSize }
    private var metaFontSize: CGFloat { max(10, themeManager.aiChatFontSize - 1.5) }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            header
            modelStatusBar
            Divider().opacity(0.4)
            messageList
            Divider().opacity(0.4)
            composer
        }
        .background(themeManager.windowLayoutStyle == .floatingIslands ? Color.clear : Color(nsColor: ZedTheme.sidebarBackground))
        .onAppear {
            store.refreshMetadata()
        }
        .onChange(of: workspace.isAISidebarVisible) { _, visible in
            if visible {
                store.refreshMetadata()
            }
        }
    }

    private var modelStatusBar: some View {
        let resolved = aiSettings.resolvedChatConfig()
        let baseModel = commitSettings.resolvedConfig()?.model
        let matched = resolved.flatMap { cfg in store.availableModels.first { $0.id == cfg.model } }
        let displayModel = matched?.displayName ?? resolved?.model ?? L10n("ai.chat.noModel")
        let modelRate = matched?.rate

        return HStack(spacing: 6) {
            Menu {
                if let baseModel, !baseModel.isEmpty {
                    Button {
                        aiSettings.chatModel = ""
                    } label: {
                        HStack {
                            Text("\(L10n("ai.chat.useDefaultModel")) (\(baseModel))")
                            if aiSettings.chatModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                }
                if !store.availableModels.isEmpty {
                    ForEach(store.availableModels) { model in
                        Button {
                            aiSettings.chatModel = model.id
                        } label: {
                            HStack {
                                if let rate = model.rate {
                                    Text("\(model.displayName)  (\(rate))")
                                } else {
                                    Text(model.displayName)
                                }
                                if resolved?.model == model.id && !aiSettings.chatModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                }
                Button {
                    store.refreshMetadata(force: true)
                } label: {
                    Label(L10n("ai.chat.refreshMeta"), systemImage: "arrow.clockwise")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    Text(displayModel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: resolved == nil ? ZedTheme.mutedText : ZedTheme.primaryText))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let modelRate {
                        Text(modelRate)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(resolved == nil)

            Spacer(minLength: 4)

            if let balance = store.balance {
                Button {
                    store.refreshMetadata(force: true)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "creditcard")
                            .font(.system(size: 10))
                        Text(balance.isCredits ? L10n("ai.chat.creditsFormat", balance.label) : balance.label)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                }
                .buttonStyle(.plain)
                .help(balance.detail.map { "\($0)\n\(L10n("ai.chat.balanceHelp"))" } ?? L10n("ai.chat.balanceHelp"))
            } else if store.isRefreshingMeta {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 7)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .foregroundColor(Color(nsColor: ZedTheme.function))
            Text(L10n("ai.chat.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            Spacer()
            Button {
                store.clear()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            .help(L10n("ai.chat.clear"))
            .disabled(store.messages.isEmpty && !store.isSending)

            Button {
                workspace.isAISidebarVisible = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            .help(L10n("ai.chat.close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if store.messages.isEmpty {
                        Text(L10n("ai.chat.empty"))
                            .font(themeManager.aiChatSwiftUIFont(size: metaFontSize))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .padding(.top, 6)
                    }
                    ForEach(store.messages) { message in
                        AIChatMessageRowView(
                            message: message,
                            style: .sidebar,
                            applyButtonTitle: L10n("ai.chat.apply"),
                            applyButtonHelp: L10n("ai.chat.applyHelp"),
                            evaluateApply: { msg, code in
                                AICodeText.evaluateSidebarApply(message: msg, code: code)
                            },
                            onApply: { code, msg in
                                _ = workspace.aiApplyCode(code, from: msg)
                            }
                        )
                        .id(message.id)
                    }
                    if store.isSending {
                        AIChatThinkingRowView()
                            .id("thinking")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: store.messages.count) { _, _ in
                if let last = store.messages.last {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = store.contextNotice {
                Text(notice)
                    .font(.system(size: 10.5))
                    .foregroundColor(Color.orange.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $store.includeContext) {
                Text(contextLabel)
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            HStack(alignment: .bottom, spacing: 8) {
                TextField(L10n("ai.chat.placeholder"), text: $store.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(themeManager.aiChatSwiftUIFont(size: bodyFontSize))
                    .lineLimit(1...6)
                    .focused($inputFocused)
                    .onSubmit { store.send(workspace: workspace) }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                    )
                Button {
                    if store.isSending {
                        store.cancel()
                    } else {
                        store.send(workspace: workspace)
                    }
                } label: {
                    Image(systemName: store.isSending ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                }
                .buttonStyle(.plain)
                .help(store.isSending ? L10n("ai.chat.stop") : L10n("ai.chat.send"))
            }
        }
        .padding(10)
        .onChange(of: store.focusNonce) { _, _ in inputFocused = true }
    }

    private var contextLabel: String {
        guard let ctx = workspace.aiEditorContext() else { return L10n("ai.chat.contextNone") }
        if ctx.isSensitiveContext {
            return L10n("ai.chat.contextSensitiveFormat", ctx.fileName)
        }
        return ctx.selection != nil
            ? L10n("ai.chat.contextSelectionFormat", ctx.fileName)
            : L10n("ai.chat.contextFileFormat", ctx.fileName)
    }
}
