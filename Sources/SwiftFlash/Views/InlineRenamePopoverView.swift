import AppKit
import Combine
import SwiftUI

@MainActor
final class InlineRenameState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var sessionID: UUID = UUID()
    @Published var text: String = ""
    @Published var initialName: String = ""
    @Published var errorMessage: String? = nil

    func show(initialName: String) {
        self.initialName = initialName
        self.text = initialName
        self.errorMessage = nil
        self.sessionID = UUID()
        self.isVisible = true
    }

    func dismiss() {
        isVisible = false
        errorMessage = nil
    }
}

struct InlineRenamePopoverView: View {
    @ObservedObject var state: InlineRenameState
    @ObservedObject private var themeManager = ThemeManager.shared
    let onSubmit: () -> Bool
    let onCancel: () -> Void
    let onBlur: () -> Void

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let isFloating = themeManager.windowLayoutStyle == .floatingIslands
        let hasError = (state.errorMessage?.isEmpty == false)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "pencil.line")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.function))

                InlineEditableTextField(
                    sessionID: state.sessionID,
                    text: $state.text,
                    placeholder: state.initialName,
                    font: themeManager.editorFont(size: max(12, themeManager.uiFontSize)),
                    textColor: ZedTheme.primaryText,
                    selectStemOnly: false,
                    selectAllOnFocus: true,
                    onTextChanged: { _ in
                        state.errorMessage = nil
                    },
                    onSubmit: onSubmit,
                    onCancel: onCancel,
                    onBlur: onBlur
                )
                .frame(height: 20)

                Button {
                    _ = onSubmit()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n("lsp.rename.confirm"))

                Button {
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .frame(width: 18, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n("common.cancel"))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: isFloating ? IslandGlassPalette.softPillFill : ZedTheme.background))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(hasError ? Color.red.opacity(0.85) : Color(nsColor: ZedTheme.cursor), lineWidth: 1)
            )

            if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(Color.red.opacity(0.9))
                    Text(errorMessage)
                        .font(.system(size: 10.5))
                        .foregroundColor(Color.red.opacity(0.9))
                        .lineLimit(2)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(6)
        .background {
            if isFloating {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: IslandGlassPalette.popoverTint))
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: ZedTheme.sidebarBackground))
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(ZedTheme.isDark ? 0.36 : 0.14), radius: 10, x: 0, y: 4)
    }
}
