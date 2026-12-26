import AppKit
import SwiftUI

// MARK: - Whole-Group Refactor Preview Sheet (Section E)

struct RefactorPreviewSheetView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    let plan: RefactorPreviewPlan
    @State private var report: RefactorExecutionReport?
    @State private var expandedFileIDs: Set<UUID>
    @Environment(\.dismiss) private var dismiss

    init(workspace: WorkspaceState, plan: RefactorPreviewPlan) {
        self.workspace = workspace
        self.plan = plan
        _expandedFileIDs = State(initialValue: Set(plan.files.prefix(20).map(\.id)))
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Color(nsColor: ZedTheme.border))

            if !plan.annotationsSummary.isEmpty && report == nil {
                HStack(spacing: 6) {
                    Image(systemName: "tag")
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.function))
                    Text(plan.annotationsSummary.joined(separator: " • "))
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: ZedTheme.background).opacity(0.45))
            }

            if let report {
                reportView(report)
            } else {
                HStack {
                    Text(L10n("lsp.refactor.wholeGroupHint"))
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    Spacer()
                    Button(L10n("search.expandAll")) { expandedFileIDs = Set(plan.files.map(\.id)) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    Button(L10n("search.collapseAll")) { expandedFileIDs.removeAll() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)

                Divider().overlay(Color(nsColor: ZedTheme.border).opacity(0.6))
                previewList
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))
            footerBar
        }
        .frame(width: 720, height: 520)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.line")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            VStack(alignment: .leading, spacing: 2) {
                Text(plan.title)
                    .font(themeManager.uiSwiftUIFont(size: 14, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Text(L10n("lsp.refactor.statsFormat", plan.totalEditCount, plan.totalFileCount))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var previewList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(plan.files) { file in
                    let isExpanded = expandedFileIDs.contains(file.id)
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            if isExpanded {
                                expandedFileIDs.remove(file.id)
                            } else {
                                expandedFileIDs.insert(file.id)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    .frame(width: 12)
                                Text(file.relativePath)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                if file.isOpenBuffer {
                                    Text(L10n(file.isDirtyOpenBuffer ? "search.badge.memory" : "lsp.refactor.badge.open"))
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: file.isDirtyOpenBuffer ? ZedTheme.typeName : ZedTheme.function))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: (file.isDirtyOpenBuffer ? ZedTheme.typeName : ZedTheme.function)).opacity(0.16)))
                                }
                                Spacer()
                                Text("\(file.changeCount)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(nsColor: ZedTheme.tabBarBackground).opacity(0.8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isExpanded {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(file.diffEntries) { diff in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text("\(diff.lineNumber)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.number))
                                            .frame(minWidth: 32, alignment: .trailing)
                                            .padding(.top, 2)

                                        VStack(alignment: .leading, spacing: 1) {
                                            if let label = diff.annotationLabel, !label.isEmpty {
                                                Text(label)
                                                    .font(.system(size: 9.5, weight: .medium))
                                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                            }
                                            Text("- \(diff.originalLine)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 4)
                                                .background(Color(nsColor: ZedTheme.attribute).opacity(0.11))
                                                .lineLimit(2)
                                            Text("+ \(diff.updatedLine)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.string))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 4)
                                                .background(Color(nsColor: ZedTheme.string).opacity(0.11))
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 2)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
                    )
                }
            }
            .padding(12)
        }
    }

    private func reportView(_ report: RefactorExecutionReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let err = report.errorMessage {
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: ZedTheme.attribute).opacity(0.12)))
                }
                fileSection(title: L10n("lsp.refactor.section.modified"), items: report.modifiedFiles, color: ZedTheme.string)
                fileSection(title: L10n("lsp.refactor.section.rolledBack"), items: report.rolledBackFiles, color: ZedTheme.typeName)
                fileSection(title: L10n("lsp.refactor.section.unmodified"), items: report.unmodifiedFiles, color: ZedTheme.mutedText)
                fileSection(title: L10n("lsp.refactor.section.needsRecovery"), items: report.needsManualRecoveryFiles, color: ZedTheme.attribute)
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func fileSection(title: String, items: [String], color: NSColor) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title) (\(items.count))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: color))
                ForEach(items, id: \.self) { path in
                    Text(path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background).opacity(0.6)))
                }
            }
        }
    }

    private var footerBar: some View {
        HStack {
            Spacer()
            if report != nil {
                Button(L10n("common.done")) {
                    workspace.pendingRefactorPlan = nil
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n("common.cancel")) {
                    workspace.pendingRefactorPlan = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    let result = workspace.executeRefactorPlan(plan)
                    if result.succeeded {
                        workspace.pendingRefactorPlan = nil
                        dismiss()
                    } else {
                        report = result
                    }
                } label: {
                    Text(L10n("lsp.refactor.applyFormat", plan.totalEditCount, plan.totalFileCount))
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

// MARK: - Multi-Location Navigation Picker & Peek Definition Sheet (Section C.1)

struct MultiLocationPickerSheetView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    let picker: MultiLocationPickerState
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @Environment(\.dismiss) private var dismiss

    private var filteredItems: [NavigationPreviewItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return picker.items }
        return picker.items.filter {
            $0.relativePath.lowercased().contains(trimmed)
                || $0.previewLine.lowercased().contains(trimmed)
        }
    }

    var body: some View {
        let items = filteredItems
        let selectedItem = items.indices.contains(selectedIndex) ? items[selectedIndex] : items.first
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: picker.isPeekMode ? "eye" : "arrow.triangle.branch")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                Text(picker.title)
                    .font(themeManager.uiSwiftUIFont(size: 13.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                if picker.source == .localFastSearch {
                    Text(L10n("navigation.source.localFast"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.14)))
                }
                Spacer()
                Text("\(items.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(Color(nsColor: ZedTheme.border))

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                TextField(L10n("lsp.navigation.filterPlaceholder"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .onSubmit {
                        if let item = selectedItem { open(item, toSide: false) }
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(nsColor: ZedTheme.background).opacity(0.45))

            Divider().overlay(Color(nsColor: ZedTheme.border).opacity(0.7))

            HSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            let isSelected = idx == selectedIndex
                            Button {
                                selectedIndex = idx
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(item.relativePath):\(item.line):\(item.column)")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.function))
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                    Text(item.previewLine)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(minWidth: 250, idealWidth: 290)

                // Live snippet preview without recording navigation history
                Group {
                    if let item = selectedItem {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(item.contextLines.enumerated()), id: \.offset) { offset, lineText in
                                    let lineNo = item.contextStartLine + offset
                                    let isTarget = lineNo == item.line
                                    HStack(spacing: 10) {
                                        Text("\(lineNo)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(Color(nsColor: isTarget ? ZedTheme.function : ZedTheme.mutedText))
                                            .frame(minWidth: 34, alignment: .trailing)
                                        Text(lineText)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(isTarget ? Color(nsColor: ZedTheme.function).opacity(0.14) : Color.clear)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    } else {
                        Text(L10n("lsp.definition.notFound"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 320)
                .background(Color(nsColor: ZedTheme.background))
            }
            .frame(maxHeight: .infinity)

            Divider().overlay(Color(nsColor: ZedTheme.border))

            HStack {
                Button(L10n("common.cancel")) {
                    workspace.activeLocationPicker = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if let item = selectedItem {
                    Button(L10n("lsp.navigation.openToSide")) {
                        open(item, toSide: true)
                    }
                    Button(L10n("lsp.navigation.open")) {
                        open(item, toSide: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(width: 740, height: 440)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            if !items.isEmpty { selectedIndex = min(selectedIndex + 1, items.count - 1) }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !items.isEmpty { selectedIndex = max(selectedIndex - 1, 0) }
            return .handled
        }
    }

    private func open(_ item: NavigationPreviewItem, toSide: Bool) {
        workspace.activeLocationPicker = nil
        dismiss()
        if toSide {
            workspace.isSplitEditorActive = true
            workspace.openFile(
                url: item.fileURL,
                atLine: item.line,
                atColumn: item.column,
                recordHistory: true,
                targetPane: .secondary
            )
        } else {
            workspace.openFile(
                url: item.fileURL,
                atLine: item.line,
                atColumn: item.column,
                recordHistory: true,
                targetPane: picker.originatingPane
            )
        }
    }
}
