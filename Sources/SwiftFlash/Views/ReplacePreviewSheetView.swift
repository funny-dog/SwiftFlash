import AppKit
import SwiftUI

struct ReplacePreviewSheetView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var plan: ReplacePreviewPlan
    @State private var report: ReplaceExecutionReport? = nil
    @State private var isExecuting: Bool = false
    @State private var cancelBox = ReplaceCancelBox()
    @State private var expandedFileIDs: Set<UUID> = []
    @Environment(\.dismiss) private var dismiss

    init(workspace: WorkspaceState, initialPlan: ReplacePreviewPlan) {
        self.workspace = workspace
        _plan = State(initialValue: initialPlan)
        _expandedFileIDs = State(initialValue: Set(initialPlan.files.prefix(20).map(\.id)))
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Color(nsColor: ZedTheme.border))

            if plan.isTruncated {
                truncatedWarningBanner
            }

            if let report {
                reportView(report)
            } else {
                selectionToolbar
                Divider().overlay(Color(nsColor: ZedTheme.border).opacity(0.6))
                previewList
            }

            Divider().overlay(Color(nsColor: ZedTheme.border))
            footerBar
        }
        .frame(width: 720, height: 540)
        .background(Color(nsColor: ZedTheme.sidebarBackground))
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.function))

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n("search.replacePreview.title"))
                    .font(themeManager.uiSwiftUIFont(size: 14, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                Text(L10n("search.replacePreview.subtitleFormat", plan.query, plan.replacement))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                    .lineLimit(1)
            }

            Spacer()

            Text(L10n(
                "search.replacePreview.statsFormat",
                plan.selectedMatchCount,
                plan.totalMatchCount,
                plan.selectedFileCount,
                plan.totalFileCount
            ))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var truncatedWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(Color(nsColor: ZedTheme.typeName))
            Text(L10n("search.replaceAll.confirmTruncatedNote"))
                .font(.system(size: 11.5))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: ZedTheme.typeName).opacity(0.14))
    }

    private var selectionToolbar: some View {
        HStack(spacing: 10) {
            Button(L10n("search.replacePreview.selectAll")) {
                plan.selectAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(Color(nsColor: ZedTheme.function))

            Button(L10n("search.replacePreview.deselectAll")) {
                plan.deselectAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

            Spacer()

            Button(L10n("search.expandAll")) {
                expandedFileIDs = Set(plan.files.map(\.id))
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))

            Button(L10n("search.collapseAll")) {
                expandedFileIDs.removeAll()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    private var previewList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(plan.files) { file in
                    let isExpanded = expandedFileIDs.contains(file.id)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Button {
                                let target = !file.isAllSelected
                                plan.setFileSelected(fileID: file.id, selected: target)
                            } label: {
                                Image(systemName: file.isAllSelected
                                      ? "checkmark.square.fill"
                                      : (file.isPartiallySelected ? "minus.square.fill" : "square"))
                                    .foregroundColor(Color(nsColor: file.isAllSelected || file.isPartiallySelected ? ZedTheme.function : ZedTheme.mutedText))
                            }
                            .buttonStyle(.plain)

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
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                    if file.isDirtyOpenBuffer {
                                        Text(L10n("search.badge.memory"))
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.18)))
                                    }
                                    Spacer()
                                    Text("\(file.selectedMatchCount)/\(file.matches.count)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(nsColor: ZedTheme.tabBarBackground).opacity(0.8))

                        if isExpanded {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(file.matches) { match in
                                    HStack(alignment: .top, spacing: 8) {
                                        Button {
                                            plan.setMatchSelected(
                                                fileID: file.id,
                                                matchID: match.id,
                                                selected: !match.isSelected
                                            )
                                        } label: {
                                            Image(systemName: match.isSelected ? "checkmark.square.fill" : "square")
                                                .font(.system(size: 12))
                                                .foregroundColor(Color(nsColor: match.isSelected ? ZedTheme.function : ZedTheme.mutedText))
                                        }
                                        .buttonStyle(.plain)
                                        .padding(.top, 2)

                                        Text("\(match.lineNumber)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(Color(nsColor: ZedTheme.number))
                                            .frame(minWidth: 32, alignment: .trailing)
                                            .padding(.top, 2)

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("- \(match.originalLine)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.attribute))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 4)
                                                .background(Color(nsColor: ZedTheme.attribute).opacity(0.11))
                                                .lineLimit(2)

                                            Text("+ \(match.replacedLine)")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(Color(nsColor: ZedTheme.string))
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.horizontal, 4)
                                                .background(Color(nsColor: ZedTheme.string).opacity(0.11))
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 3)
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

    private func reportView(_ report: ReplaceExecutionReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                summaryChip(L10n("search.replace.report.modifiedFormat", report.filesModified), color: ZedTheme.string)
                summaryChip(L10n("search.replace.report.replacementsFormat", report.replacementsApplied), color: ZedTheme.function)
                if report.filesSkipped > 0 {
                    summaryChip(L10n("search.replace.report.skippedFormat", report.filesSkipped), color: ZedTheme.typeName)
                }
                if report.filesFailed > 0 {
                    summaryChip(L10n("search.replace.report.failedFormat", report.filesFailed), color: ZedTheme.attribute)
                }
                if report.wasCancelled {
                    summaryChip(L10n("search.status.cancelled"), color: ZedTheme.mutedText)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(report.outcomes) { outcome in
                        HStack(spacing: 8) {
                            Image(systemName: outcome.kind == .modified ? "checkmark.circle.fill" : (outcome.kind == .failed ? "xmark.circle.fill" : "exclamationmark.triangle.fill"))
                                .foregroundColor(Color(nsColor: outcome.kind == .modified ? ZedTheme.string : (outcome.kind == .failed ? ZedTheme.attribute : ZedTheme.typeName)))
                                .font(.system(size: 12))
                            Text(outcome.relativePath)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer()
                            Text(outcome.reason)
                                .font(.system(size: 11))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background).opacity(0.6)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
    }

    private func summaryChip(_ title: String, color: NSColor) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundColor(Color(nsColor: color))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: color).opacity(0.14)))
    }

    private var footerBar: some View {
        HStack {
            Spacer()
            if report != nil {
                Button(L10n("common.done")) {
                    workspace.searchState.isReplacePreviewVisible = false
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n("common.cancel")) {
                    if isExecuting {
                        cancelBox.cancel()
                    } else {
                        workspace.searchState.isReplacePreviewVisible = false
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    execute()
                } label: {
                    HStack(spacing: 5) {
                        if isExecuting {
                            ProgressView().scaleEffect(0.55).frame(width: 12, height: 12)
                        }
                        Text(L10n("search.replacePreview.executeFormat", plan.selectedMatchCount, plan.selectedFileCount))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isExecuting || plan.selectedMatchCount == 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func execute() {
        isExecuting = true
        let box = ReplaceCancelBox()
        cancelBox = box
        let capturedPlan = plan
        let result = workspace.executeReplacePlan(capturedPlan) {
            box.isCancelled
        }
        workspace.searchState.lastReplaceReport = result
        report = result
        isExecuting = false
    }
}

private final class ReplaceCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}
