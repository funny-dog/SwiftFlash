import AppKit
import Foundation

// MARK: - Refactor Edit Plan & Safe Multi-File Atomic Execution (Section E)

struct RefactorDiffEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let lineNumber: Int      // 1-based
    let originalLine: String
    let updatedLine: String
    let annotationLabel: String?
}

struct RefactorPlanFile: Identifiable, Equatable, Sendable {
    let id = UUID()
    let url: URL
    let relativePath: String
    let originalText: String
    let updatedText: String
    let edits: [LSPTextEdit]
    let resolvedEdits: [LSPTextUtilities.ResolvedTextEdit]
    let diffEntries: [RefactorDiffEntry]
    let isOpenBuffer: Bool
    let isDirtyOpenBuffer: Bool
    let expectedDocumentVersion: Int?
    let originalEncodingRaw: UInt
    let hadUTF8BOM: Bool
    let originalPOSIXPermissions: Int?
    let baselineDiskHash: Data?
    let baselineDiskSnapshot: FileDiskSnapshot?

    var originalEncoding: String.Encoding {
        String.Encoding(rawValue: originalEncodingRaw)
    }

    var changeCount: Int {
        edits.count
    }
}

struct RefactorPreviewPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let rootURL: URL
    let files: [RefactorPlanFile]
    let annotationsSummary: [String]

    var totalFileCount: Int { files.count }
    var totalEditCount: Int { files.reduce(0) { $0 + $1.changeCount } }
    var isCrossFile: Bool { files.count > 1 }
}

enum RefactorPreflightError: LocalizedError, Equatable, Sendable {
    case emptyEdit
    case unsupportedOperations([String])
    case invalidURI(String)
    case outsideWorkspace(String)
    case readOnlyVirtualTab(String)
    case dirtyElsewhere(String)
    case divergingBuffers(String)
    case staleDocumentVersion(file: String, expected: Int, actual: Int?)
    case fileUnavailable(String)
    case unsupportedEncodingOrBinary(String)
    case editValidationFailed(file: String, reason: String)
    case stalePreview(changedFiles: [String])

    var errorDescription: String? {
        switch self {
        case .emptyEdit:
            return "Workspace edit contains no changes."
        case .unsupportedOperations(let ops):
            return "Unsupported refactoring operations rejected as a group: \(ops.joined(separator: ", "))"
        case .invalidURI(let uri):
            return "Invalid file URI: \(uri)"
        case .outsideWorkspace(let path):
            return "Refused edit outside workspace: \(path)"
        case .readOnlyVirtualTab(let name):
            return "Cannot edit read-only virtual tab: \(name)"
        case .dirtyElsewhere(let path):
            return "File has unsaved edits in another window or cached project: \(path)"
        case .divergingBuffers(let path):
            return "File has diverging buffers across multiple windows: \(path)"
        case .staleDocumentVersion(let file, let expected, let actual):
            let actualDesc = actual.map(String.init) ?? "none"
            return "Document version mismatch for \(file) (expected v\(expected), current v\(actualDesc))"
        case .fileUnavailable(let path):
            return "File is unavailable or exceeds editable size limit: \(path)"
        case .unsupportedEncodingOrBinary(let path):
            return "Unsupported encoding or binary file: \(path)"
        case .editValidationFailed(let file, let reason):
            return "Invalid edit in \(file): \(reason)"
        case .stalePreview(let files):
            return "Targets changed after preview. Re-preview required: \(files.joined(separator: ", "))"
        }
    }
}

struct RefactorExecutionReport: Equatable, Sendable {
    let succeeded: Bool
    let modifiedFiles: [String]
    let rolledBackFiles: [String]
    let unmodifiedFiles: [String]
    let needsManualRecoveryFiles: [String]
    let errorMessage: String?
}

enum RefactorPlanBuilder {
    static func buildDiffEntries(
        originalText: String,
        edits: [LSPTextEdit],
        annotations: [String: LSPChangeAnnotation]
    ) -> [RefactorDiffEntry] {
        let origLines = originalText.components(separatedBy: "\n")
        var entries: [RefactorDiffEntry] = []
        let sorted = edits.sorted { lhs, rhs in
            if lhs.range.start.line != rhs.range.start.line { return lhs.range.start.line < rhs.range.start.line }
            return lhs.range.start.character < rhs.range.start.character
        }

        for edit in sorted {
            let lineIdx = max(0, edit.range.start.line)
            let origLineRaw = lineIdx < origLines.count ? origLines[lineIdx] : ""
            let origLine = origLineRaw.hasSuffix("\r") ? String(origLineRaw.dropLast()) : origLineRaw

            // Produce accurate single-line preview when edit fits on one line, else summarize.
            let updatedLine: String
            if edit.range.start.line == edit.range.end.line {
                let nsLine = origLine as NSString
                let startCol = max(0, min(edit.range.start.character, nsLine.length))
                let endCol = max(startCol, min(edit.range.end.character, nsLine.length))
                let mutable = NSMutableString(string: origLine)
                mutable.replaceCharacters(in: NSRange(location: startCol, length: endCol - startCol), with: edit.newText.replacingOccurrences(of: "\n", with: "↵"))
                updatedLine = mutable as String
            } else {
                updatedLine = edit.newText.replacingOccurrences(of: "\n", with: "↵")
            }

            let annLabel = edit.annotationId.flatMap { annotations[$0]?.label }
            entries.append(RefactorDiffEntry(
                lineNumber: lineIdx + 1,
                originalLine: origLine,
                updatedLine: updatedLine,
                annotationLabel: annLabel
            ))
            if entries.count >= 500 { break }
        }
        return entries
    }
}

extension WorkspaceState {
    /// Preflights an entire `LSPWorkspaceEdit` without mutating any buffer or disk file.
    /// Rejects the whole group if ANY unsupported operation, out-of-bounds edit, version mismatch,
    /// workspace escape, symlink escape, dirty cross-window conflict, or unsupported encoding is found.
    func preflightWorkspaceEdit(
        _ edit: LSPWorkspaceEdit,
        title: String,
        versionProvider: ((URL, CodeLanguage) -> Int?)? = nil
    ) -> Result<RefactorPreviewPlan, RefactorPreflightError> {
        if edit.hasUnsupportedOperations {
            return .failure(.unsupportedOperations(edit.unsupportedOperations))
        }
        let ops = edit.effectiveOperations
        guard !ops.isEmpty else {
            return .failure(.emptyEdit)
        }

        let root = rootURL.standardized
        let rootPath = root.path

        // Merge ordered operations per target canonical path while preserving protocol edit order
        // and checking every declared document version.
        struct GroupedTarget {
            let url: URL
            var version: Int?
            var edits: [LSPTextEdit]
        }
        var orderedKeys: [String] = []
        var groupedByPath: [String: GroupedTarget] = [:]

        for op in ops {
            guard !op.edits.isEmpty else { continue }
            guard let rawURL = LSPTextUtilities.fileURL(fromURI: op.uri) else {
                return .failure(.invalidURI(op.uri))
            }
            guard SafeTextFileIO.isInsideWorkspace(rawURL, rootURL: root) else {
                return .failure(.outsideWorkspace(rawURL.path))
            }
            let key = rawURL.resolvingSymlinksInPath().standardizedFileURL.path
            if var existing = groupedByPath[key] {
                if let opVer = op.version {
                    if let prevVer = existing.version, prevVer != opVer {
                        return .failure(.staleDocumentVersion(file: rawURL.lastPathComponent, expected: opVer, actual: prevVer))
                    }
                    existing.version = opVer
                }
                existing.edits.append(contentsOf: op.edits)
                groupedByPath[key] = existing
            } else {
                orderedKeys.append(key)
                groupedByPath[key] = GroupedTarget(url: rawURL, version: op.version, edits: op.edits)
            }
        }

        guard !orderedKeys.isEmpty else {
            return .failure(.emptyEdit)
        }

        var planFiles: [RefactorPlanFile] = []
        planFiles.reserveCapacity(orderedKeys.count)

        for key in orderedKeys {
            guard let target = groupedByPath[key] else { continue }
            let url = target.url.standardized
            let relPath = url.path.hasPrefix(rootPath + "/")
                ? String(url.path.dropFirst(rootPath.count + 1))
                : url.lastPathComponent

            // Reject read-only virtual tabs targeting the same URL.
            if let virtual = openTabs.first(where: { $0.url?.standardized.path == url.path && $0.virtualKey != nil }) {
                return .failure(.readOnlyVirtualTab(virtual.title))
            }

            // Never overwrite unsaved edits in other live windows or background cached projects.
            if hasUnsavedEditElsewhere(for: url) {
                return .failure(.dirtyElsewhere(relPath))
            }
            if isProductionDefaults && LSPManager.shared.hasDivergingBuffers(for: url) {
                return .failure(.divergingBuffers(relPath))
            }

            let openIdx = openTabs.firstIndex(where: {
                $0.virtualKey == nil && (
                    $0.url?.standardized.path == url.path
                        || $0.url?.resolvingSymlinksInPath().standardized.path == key
                )
            })

            let originalText: String
            let encoding: String.Encoding
            let hadUTF8BOM: Bool
            let perms = SafeTextFileIO.readPOSIXPermissions(at: url)
            let baselineHash: Data?
            let baselineSnap: FileDiskSnapshot?
            let isOpenBuffer: Bool
            let isDirtyOpenBuffer: Bool

            if let openIdx {
                let tab = openTabs[openIdx]
                if let expectedVersion = target.version {
                    let currentVersion = versionProvider?(url, tab.language)
                        ?? (isProductionDefaults ? LSPManager.shared.currentDocumentVersion(url: url, language: tab.language, workspaceRoot: root) : nil)
                    if currentVersion != expectedVersion {
                        return .failure(.staleDocumentVersion(file: relPath, expected: expectedVersion, actual: currentVersion))
                    }
                }
                originalText = tab.content
                encoding = tab.encoding
                if let diskData = try? Data(contentsOf: url) {
                    hadUTF8BOM = diskData.starts(with: SafeTextFileIO.utf8BOM)
                    baselineHash = tab.savedDiskContentHash ?? Self.sha256Digest(of: diskData)
                    baselineSnap = tab.savedDiskSnapshot ?? FileDiskSnapshot.capture(at: url)
                } else {
                    hadUTF8BOM = false
                    baselineHash = tab.savedDiskContentHash
                    baselineSnap = tab.savedDiskSnapshot
                }
                isOpenBuffer = true
                isDirtyOpenBuffer = tab.isDirty
            } else {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let size = values.fileSize,
                      size <= Self.maxEditableFileSizeBytes,
                      let data = try? Data(contentsOf: url) else {
                    return .failure(.fileUnavailable(relPath))
                }
                guard let decoded = SafeTextFileIO.decodeStrictPreservingBOM(data) else {
                    return .failure(.unsupportedEncodingOrBinary(relPath))
                }
                if let expectedVersion = target.version {
                    let language = CodeLanguage.detect(from: url, content: decoded.text)
                    let currentVersion = versionProvider?(url, language)
                        ?? (isProductionDefaults ? LSPManager.shared.currentDocumentVersion(url: url, language: language, workspaceRoot: root) : nil)
                    if currentVersion != expectedVersion {
                        return .failure(.staleDocumentVersion(file: relPath, expected: expectedVersion, actual: currentVersion))
                    }
                }
                originalText = decoded.text
                encoding = decoded.encoding
                hadUTF8BOM = decoded.hadUTF8BOM
                baselineHash = Self.sha256Digest(of: data)
                baselineSnap = FileDiskSnapshot.capture(at: url)
                isOpenBuffer = false
                isDirtyOpenBuffer = false
            }

            // Validate UTF-16 ranges, bounds, and overlap against snapshot.
            let resolved: [LSPTextUtilities.ResolvedTextEdit]
            switch LSPTextUtilities.validateAndResolveEdits(target.edits, in: originalText) {
            case .success(let list):
                resolved = list
            case .failure(let err):
                return .failure(.editValidationFailed(file: relPath, reason: err.localizedDescription))
            }

            let updatedText = LSPTextUtilities.applyResolvedEdits(resolved, to: originalText)
            guard SafeTextFileIO.encodePreservingBOM(updatedText, encoding: encoding, hadUTF8BOM: hadUTF8BOM) != nil else {
                return .failure(.unsupportedEncodingOrBinary(relPath))
            }

            let diffs = RefactorPlanBuilder.buildDiffEntries(
                originalText: originalText,
                edits: target.edits,
                annotations: edit.changeAnnotations
            )
            planFiles.append(RefactorPlanFile(
                url: url,
                relativePath: relPath,
                originalText: originalText,
                updatedText: updatedText,
                edits: target.edits,
                resolvedEdits: resolved,
                diffEntries: diffs,
                isOpenBuffer: isOpenBuffer,
                isDirtyOpenBuffer: isDirtyOpenBuffer,
                expectedDocumentVersion: target.version,
                originalEncodingRaw: encoding.rawValue,
                hadUTF8BOM: hadUTF8BOM,
                originalPOSIXPermissions: perms,
                baselineDiskHash: baselineHash,
                baselineDiskSnapshot: baselineSnap
            ))
        }

        let annSummary = edit.changeAnnotations.values.map(\.label).sorted()
        return .success(RefactorPreviewPlan(
            title: title,
            rootURL: root,
            files: planFiles,
            annotationsSummary: annSummary
        ))
    }

    /// Executes a preflighted `RefactorPreviewPlan` atomically per file, with full re-verification
    /// before ANY write happens and safe conditional rollback if a write fails mid-flight.
    func executeRefactorPlan(
        _ plan: RefactorPreviewPlan,
        diskWriter: ((Data, URL, Int?) throws -> Void)? = nil
    ) -> RefactorExecutionReport {
        // Phase 1: Re-verify ALL targets BEFORE touching any buffer or disk file.
        var staleFiles: [String] = []
        for file in plan.files {
            let url = file.url.standardized
            guard plan.rootURL.standardized == rootURL.standardized,
                  SafeTextFileIO.isInsideWorkspace(url, rootURL: plan.rootURL) else {
                staleFiles.append(file.relativePath)
                continue
            }
            if hasUnsavedEditElsewhere(for: url) {
                staleFiles.append(file.relativePath)
                continue
            }
            if let index = editableTabIndex(for: url) {
                let tab = openTabs[index]
                let staleVersion = file.expectedDocumentVersion.map { expected in
                    isProductionDefaults && LSPManager.shared.currentDocumentVersion(
                        url: url, language: tab.language, workspaceRoot: rootURL) != expected
                } ?? false
                if staleVersion || tab.hasExternalConflict || tab.isDeletedOnDisk
                    || !DocumentPolicy.identical(tab.content, file.originalText) {
                    staleFiles.append(file.relativePath)
                }
            } else {
                guard !file.isOpenBuffer, Self.isWithinEditableFileSizeLimit(url),
                      let data = try? Data(contentsOf: url) else {
                    staleFiles.append(file.relativePath)
                    continue
                }
                let hash = Self.sha256Digest(of: data)
                if let expected = file.baselineDiskHash, hash != expected {
                    staleFiles.append(file.relativePath)
                }
            }
        }
        if !staleFiles.isEmpty {
            let err = RefactorPreflightError.stalePreview(changedFiles: staleFiles)
            statusMessage = err.localizedDescription
            return RefactorExecutionReport(
                succeeded: false,
                modifiedFiles: [],
                rolledBackFiles: [],
                unmodifiedFiles: plan.files.map(\.relativePath),
                needsManualRecoveryFiles: [],
                errorMessage: err.localizedDescription
            )
        }

        // Phase 2: Apply edits, recording rollback records.
        struct RollbackEntry {
            let file: RefactorPlanFile
            let originalDiskData: Data?
            let writtenDiskHash: Data?
            let tabID: UUID?
        }

        let writer = diskWriter ?? { data, url, perms in
            try SafeTextFileIO.writeAtomicallyPreservingPermissions(data: data, to: url, posixPermissions: perms)
        }

        var completedRollbacks: [RollbackEntry] = []
        var modifiedPaths: [String] = []
        var failureMessage: String?

        for file in plan.files {
            let url = file.url.standardized
            if !DocumentPolicy.identical(file.originalText, file.updatedText) {
                fileHistory?.capture(file.originalText, for: url)
            }
            if let tabIdx = editableTabIndex(for: url) {
                let tab = openTabs[tabIdx]
                var appliedInEditor = false
                for pane in [focusedEditorPane, focusedEditorPane == .primary ? .secondary : .primary] {
                    if let applyHandler = handlers(for: pane)?.applyTextEdits,
                       applyHandler(tab.id, file.edits) {
                        appliedInEditor = true
                        break
                    }
                }
                if !appliedInEditor {
                    _ = openTabs[tabIdx].updateBufferContent(file.updatedText)
                    openTabs[tabIdx].externalReloadRevision += 1
                    for pane in [EditorPane.primary, .secondary] {
                        handlers(for: pane)?.syncBufferExternally?(tab.id, file.updatedText)
                    }
                }
                if isProductionDefaults {
                    LSPManager.shared.notifyDocumentChanged(
                        url: url,
                        language: tab.language,
                        content: file.updatedText,
                        workspaceRoot: rootURL
                    )
                }
                syncMarkdownPreviewIfOpen(forSourceURL: url, content: file.updatedText)
                completedRollbacks.append(RollbackEntry(file: file, originalDiskData: nil, writtenDiskHash: nil, tabID: tab.id))
                modifiedPaths.append(file.relativePath)
            } else {
                guard SafeTextFileIO.isInsideWorkspace(url, rootURL: rootURL),
                      Self.isWithinEditableFileSizeLimit(url),
                      let originalData = try? Data(contentsOf: url),
                      Self.sha256Digest(of: originalData) == file.baselineDiskHash,
                      let encoded = SafeTextFileIO.encodePreservingBOM(
                          file.updatedText,
                          encoding: file.originalEncoding,
                          hadUTF8BOM: file.hadUTF8BOM
                      ) else {
                    failureMessage = L10n("refactor.writeFailed", file.relativePath)
                    break
                }
                do {
                    try writer(encoded, url, SafeTextFileIO.readPOSIXPermissions(at: url))
                    let writtenHash = Self.sha256Digest(of: encoded)
                    completedRollbacks.append(RollbackEntry(file: file, originalDiskData: originalData, writtenDiskHash: writtenHash, tabID: nil))
                    modifiedPaths.append(file.relativePath)
                } catch {
                    failureMessage = "\(file.relativePath): \(error.localizedDescription)"
                    break
                }
            }
        }

        if let failureMessage {
            // Safe conditional rollback: ONLY roll back files that haven't been changed since we wrote them.
            var rolledBack: [String] = []
            var needsManual: [String] = []
            var keptModified: [String] = []

            for entry in completedRollbacks.reversed() {
                let url = entry.file.url.standardized
                if let tabID = entry.tabID {
                    if let idx = openTabs.firstIndex(where: { $0.id == tabID }) {
                        if DocumentPolicy.identical(openTabs[idx].content, entry.file.updatedText) {
                            _ = openTabs[idx].updateBufferContent(entry.file.originalText)
                            openTabs[idx].externalReloadRevision += 1
                            for pane in [EditorPane.primary, .secondary] {
                                handlers(for: pane)?.syncBufferExternally?(tabID, entry.file.originalText)
                            }
                            if isProductionDefaults {
                                LSPManager.shared.notifyDocumentChanged(
                                    url: url,
                                    language: openTabs[idx].language,
                                    content: entry.file.originalText,
                                    workspaceRoot: rootURL
                                )
                            }
                            syncMarkdownPreviewIfOpen(forSourceURL: url, content: entry.file.originalText)
                            rolledBack.append(entry.file.relativePath)
                        } else {
                            needsManual.append(entry.file.relativePath)
                            keptModified.append(entry.file.relativePath)
                        }
                    } else {
                        needsManual.append(entry.file.relativePath)
                    }
                } else if let originalData = entry.originalDiskData, let expectedWrittenHash = entry.writtenDiskHash {
                    if let currentData = try? Data(contentsOf: url),
                       Self.sha256Digest(of: currentData) == expectedWrittenHash {
                        do {
                            try SafeTextFileIO.writeAtomicallyPreservingPermissions(
                                data: originalData,
                                to: url,
                                posixPermissions: entry.file.originalPOSIXPermissions
                            )
                            rolledBack.append(entry.file.relativePath)
                        } catch {
                            needsManual.append(entry.file.relativePath)
                            keptModified.append(entry.file.relativePath)
                        }
                    } else {
                        // External modification occurred after our write; do NOT clobber it!
                        needsManual.append(entry.file.relativePath)
                        keptModified.append(entry.file.relativePath)
                    }
                }
            }

            let touchedSet = Set(modifiedPaths)
            let unmodified = plan.files.map(\.relativePath).filter { !touchedSet.contains($0) }
            statusMessage = L10n("lsp.refactor.failedRollbackFormat", failureMessage)
            refreshGitMetadata()
            return RefactorExecutionReport(
                succeeded: false,
                modifiedFiles: keptModified,
                rolledBackFiles: rolledBack,
                unmodifiedFiles: unmodified,
                needsManualRecoveryFiles: needsManual,
                errorMessage: failureMessage
            )
        }

        statusMessage = L10n("lsp.edit.appliedNamedFormat", plan.title, modifiedPaths.count)
        reloadWorkspace(refreshGit: true)
        return RefactorExecutionReport(
            succeeded: true,
            modifiedFiles: modifiedPaths,
            rolledBackFiles: [],
            unmodifiedFiles: [],
            needsManualRecoveryFiles: [],
            errorMessage: nil
        )
    }

    /// Convenience entrypoint that preflights a `WorkspaceEdit` and presents `RefactorPreviewSheetView`
    /// for cross-file or interdependent edits (zero writes if cancelled).
    func presentRefactorPreview(for edit: LSPWorkspaceEdit, title: String) {
        switch preflightWorkspaceEdit(edit, title: title) {
        case .success(let plan):
            pendingRefactorPlan = plan
        case .failure(let error):
            statusMessage = error.localizedDescription
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L10n("common.done"))
            alert.runModal()
        }
    }
}
