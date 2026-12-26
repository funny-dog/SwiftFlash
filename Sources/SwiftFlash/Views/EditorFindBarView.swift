import AppKit
import SwiftUI

struct EditorFindBarView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject var findState: EditorFindState
    @ObservedObject private var themeManager = ThemeManager.shared
    @FocusState private var focusedField: FocusField?

    private enum FocusField {
        case find
        case replace
        case goToLine
    }

    var body: some View {
        VStack(spacing: 6) {
            if findState.isFindBarVisible {
                findRow
                if findState.isReplaceExpanded {
                    replaceRow
                }
                if findState.isMatchingLinesOnlyVisible {
                    matchingLinesPanel
                }
            }
            if findState.isGoToLineVisible {
                goToLineRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border))
                .frame(height: 1)
        }
        .onAppear {
            requestAppropriateFocus()
        }
        .onChange(of: findState.focusRequestNonce) { _, _ in
            requestAppropriateFocus()
        }
        .onChange(of: findState.isFindBarVisible) { _, visible in
            if visible {
                requestAppropriateFocus()
            }
        }
        .onChange(of: findState.isGoToLineVisible) { _, visible in
            if visible {
                requestAppropriateFocus()
            }
        }
    }

    private func requestAppropriateFocus() {
        let target: FocusField? = findState.isGoToLineVisible
            ? .goToLine
            : (findState.isFindBarVisible ? .find : nil)
        guard let target else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            focusedField = target
        }
    }

    private var findRow: some View {
        HStack(spacing: 6) {
            Button {
                findState.isReplaceExpanded.toggle()
            } label: {
                Image(systemName: findState.isReplaceExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .frame(width: 18, height: 22)
            }
            .buttonStyle(.plain)
            .help(L10n("find.toggleReplaceHelp"))

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                TextField(L10n("find.placeholder"), text: $findState.findQuery, axis: .vertical)
                    .lineLimit(1...4)
                    .onKeyPress(.upArrow) { findState.browseHistory(replacing: false, older: true); return .handled }
                    .onKeyPress(.downArrow) { findState.browseHistory(replacing: false, older: false); return .handled }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.isEmpty else { return .ignored }
                        workspace.findNextInActiveFile()
                        return .handled
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .focused($focusedField, equals: .find)
                    .onSubmit {
                        workspace.findNextInActiveFile()
                    }
                    .onChange(of: findState.findQuery) { _, _ in
                        workspace.recomputeFindMatches()
                    }
                    .onKeyPress(.escape) {
                        workspace.closeFindAndGoToLine()
                        return .handled
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minWidth: 80, maxWidth: 280)
            .background(Color(nsColor: ZedTheme.background))
            .cornerRadius(5)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color(nsColor: findState.invalidRegex ? ZedTheme.attribute : ZedTheme.border), lineWidth: 1)
            )

            toggleChip(
                label: "Aa",
                isActive: findState.isCaseSensitive,
                helpText: L10n("find.caseSensitiveHelp")
            ) {
                findState.isCaseSensitive.toggle()
                workspace.recomputeFindMatches()
            }

            toggleChip(
                label: ".*",
                isActive: findState.isRegex,
                helpText: L10n("find.regexHelp")
            ) {
                findState.isRegex.toggle()
                workspace.recomputeFindMatches()
            }

            toggleChip(label: "ab", isActive: findState.wholeWord, helpText: L10n("search.wholeWordHelp")) {
                findState.wholeWord.toggle()
                workspace.recomputeFindMatches()
            }
            let range = workspace.focusedTab.map { workspace.selectedRange(for: $0.id) }
            toggleChip(label: "[…]", isActive: findState.scope != nil, helpText: L10n("find.selection")) {
                findState.scope = findState.scope == nil ? range : nil
                workspace.recomputeFindMatches()
            }
            .disabled(findState.scope == nil && (range?.length ?? 0) == 0)
            .fixedSize()

            toggleChip(
                label: L10n("find.matchingLines.toggle"),
                isActive: findState.isMatchingLinesOnlyVisible,
                helpText: L10n("find.matchingLines.toggleHelp")
            ) {
                workspace.toggleFindMatchingLinesOnly()
            }
            .fixedSize()

            Text(matchCounterText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(
                    findState.matches.isEmpty && !findState.findQuery.isEmpty
                        ? Color(nsColor: ZedTheme.attribute)
                        : Color(nsColor: ZedTheme.mutedText)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 56, alignment: .center)

            iconButton(icon: "chevron.up", helpText: L10n("find.previousHelp")) {
                workspace.findPreviousInActiveFile()
            }
            .disabled(findState.matches.isEmpty)

            iconButton(icon: "chevron.down", helpText: L10n("find.nextHelp")) {
                workspace.findNextInActiveFile()
            }
            .disabled(findState.matches.isEmpty)

            Spacer()

            iconButton(icon: "xmark", helpText: "ESC") {
                workspace.closeFindAndGoToLine()
            }
        }
    }

    private var replaceRow: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: 18, height: 22)

            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))

                TextField(L10n("find.replacePlaceholder"), text: $findState.replaceQuery, axis: .vertical)
                    .lineLimit(1...4)
                    .onKeyPress(.upArrow) { findState.browseHistory(replacing: true, older: true); return .handled }
                    .onKeyPress(.downArrow) { findState.browseHistory(replacing: true, older: false); return .handled }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.isEmpty else { return .ignored }
                        workspace.replaceCurrentInActiveFile()
                        return .handled
                    }
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .focused($focusedField, equals: .replace)
                    .onSubmit {
                        workspace.replaceCurrentInActiveFile()
                    }
                    .onKeyPress(.escape) {
                        workspace.closeFindAndGoToLine()
                        return .handled
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minWidth: 120, maxWidth: 280)
            .background(Color(nsColor: ZedTheme.background))
            .cornerRadius(5)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )

            actionButton(title: L10n("find.replaceButton")) {
                workspace.replaceCurrentInActiveFile()
            }
            .disabled(findState.matches.isEmpty || workspace.focusedTab?.virtualKey != nil)

            actionButton(title: L10n("find.replaceAllButton")) {
                workspace.replaceAllInActiveFile()
            }
            .disabled(findState.matches.isEmpty || workspace.focusedTab?.virtualKey != nil)

            Spacer()
        }
    }

    private var goToLineRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 13))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            Text(L10n("goToLine.label"))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

            TextField(L10n("goToLine.placeholder"), text: $findState.goToLineInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .focused($focusedField, equals: .goToLine)
                .frame(width: 140)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color(nsColor: ZedTheme.background))
                .cornerRadius(5)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                )
                .onSubmit {
                    workspace.commitGoToLine()
                }
                .onKeyPress(.escape) {
                    workspace.closeFindAndGoToLine()
                    return .handled
                }

            actionButton(title: L10n("goToLine.jump")) {
                workspace.commitGoToLine()
            }

            Spacer()

            iconButton(icon: "xmark", helpText: "ESC") {
                findState.isGoToLineVisible = false
                findState.goToLineInput = ""
                workspace.onFocusEditorRequested?()
            }
        }
    }

    private var matchingLinesPanel: some View {
        let font = themeManager.editorFont(size: max(11, themeManager.editorFontSize - 1))
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.function))

                Text(matchingLinesSummaryText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color(nsColor: findState.invalidRegex ? ZedTheme.attribute : ZedTheme.primaryText))
                    .lineLimit(1)

                if findState.scope != nil {
                    Text(L10n("find.matchingLines.scopeBadge"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.function).opacity(0.14)))
                        .fixedSize()
                }

                if findState.truncated {
                    Text(L10n("find.matchingLines.truncatedBadge", EditorFindEngine.defaultDisplayMatchLimit))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.14)))
                        .fixedSize()
                }

                Spacer(minLength: 4)

                Button {
                    workspace.copyAllFindMatchingLines()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.doc").font(.system(size: 10))
                        Text(L10n("search.copyAllLines")).font(.system(size: 10.5))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(findState.matchingLines.isEmpty)
                .opacity(findState.matchingLines.isEmpty ? 0.45 : 1)
                .fixedSize()

                Button {
                    workspace.closeFindMatchingLinesOnly(restoreCursor: true)
                } label: {
                    Text(L10n("find.matchingLines.exit"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: ZedTheme.tabBarBackground))

            Divider().overlay(Color(nsColor: ZedTheme.border))

            if findState.invalidRegex {
                matchingLinesStateRow(
                    icon: "exclamationmark.triangle.fill",
                    text: L10n("find.matchingLines.invalidRegex"),
                    color: ZedTheme.attribute
                )
            } else if findState.findQuery.isEmpty {
                matchingLinesStateRow(
                    icon: "magnifyingglass",
                    text: L10n("find.matchingLines.emptyQuery"),
                    color: ZedTheme.mutedText
                )
            } else if findState.matchingLines.isEmpty {
                matchingLinesStateRow(
                    icon: "text.magnifyingglass",
                    text: L10n("find.noResults"),
                    color: ZedTheme.mutedText
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(findState.matchingLines) { line in
                            let isSelected = findState.selectedMatchingLineNumber == line.lineNumber
                            HStack(spacing: 8) {
                                Text("\(line.lineNumber)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.gutterText))
                                    .frame(minWidth: 38, alignment: .trailing)

                                Text(highlightedMatchingLine(line))
                                    .font(Font(font))
                                    .lineLimit(1)
                                    .truncationMode(.tail)

                                Spacer(minLength: 4)

                                if line.matchCount > 1 {
                                    Text("×\(line.matchCount)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                        .fixedSize()
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                workspace.jumpToFindMatchingLine(line, closePanel: true)
                            }
                            .onTapGesture(count: 1) {
                                workspace.jumpToFindMatchingLine(line, closePanel: false)
                            }
                            .contextMenu {
                                Button(L10n("find.matchingLines.jumpBack")) {
                                    workspace.jumpToFindMatchingLine(line, closePanel: true)
                                }
                                Button(L10n("search.context.copyMatch")) {
                                    workspace.copyFindMatchingLine(line)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
                .frame(maxHeight: 200)
                .background(Color(nsColor: ZedTheme.background))
            }
        }
        .background(Color(nsColor: ZedTheme.background))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
        )
    }

    private func matchingLinesStateRow(icon: String, text: String, color: NSColor) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: color))
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(Color(nsColor: color))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(Color(nsColor: ZedTheme.background))
    }

    private var matchingLinesSummaryText: String {
        if findState.invalidRegex { return L10n("find.invalid") }
        if findState.findQuery.isEmpty { return L10n("find.matchingLines.title") }
        if findState.matchingLines.isEmpty { return L10n("find.noResults") }
        return L10n("find.matchingLines.summaryFormat", findState.matchingLines.count, findState.matches.count)
    }

    private func highlightedMatchingLine(_ line: EditorFindMatchingLine) -> AttributedString {
        var attr = AttributedString(line.rawLineText)
        attr.foregroundColor = Color(nsColor: ZedTheme.secondaryText)
        for nsRange in line.lineMatchRanges {
            if let range = Range(nsRange, in: line.rawLineText),
               let lower = AttributedString.Index(range.lowerBound, within: attr),
               let upper = AttributedString.Index(range.upperBound, within: attr) {
                attr[lower..<upper].backgroundColor = Color(nsColor: ZedTheme.typeName).opacity(0.30)
                attr[lower..<upper].foregroundColor = Color(nsColor: ZedTheme.primaryText)
            }
        }
        return attr
    }

    private var matchCounterText: String {
        if findState.invalidRegex { return L10n("find.invalid") }
        if findState.findQuery.isEmpty { return "" }
        if findState.matches.isEmpty { return L10n("find.noResults") }
        let idx = max(0, findState.currentMatchIndex) + 1
        return "\(idx)/\(findState.matches.count)" + (findState.truncated ? "+" : "")
    }

    private func toggleChip(label: String, isActive: Bool, helpText: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(Color(nsColor: isActive ? ZedTheme.pillText : ZedTheme.secondaryText))
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: isActive ? ZedTheme.pillBackground : ZedTheme.background))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private func iconButton(icon: String, helpText: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .frame(width: 26, height: 24)
                .background(Color(nsColor: ZedTheme.background))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(helpText)
    }

    private func actionButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color(nsColor: ZedTheme.background))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}
