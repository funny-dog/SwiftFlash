import AppKit
@preconcurrency import CodeEditTextView
import CryptoKit
import Foundation

// MARK: - External URL Parsing, File CRUD, Save, Termination Guard & Find/Replace

extension WorkspaceState {
    /// Files above 5 MB enter Large File Mode (disabling full regex/symbols/LSP while keeping B-Tree viewport fast).
    nonisolated static let largeFileModeThresholdBytes = DocumentPolicy.byteLimit
    /// Hard ceiling (50 MB) preventing OOM on huge binary dumps or minified blobs.
    nonisolated static let maxEditableFileSizeBytes = 50 * 1024 * 1024

    // MARK: - Binary File Detection

    nonisolated static func isLikelyBinaryData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        // Only treat UTF-16 BOM as text if byte count is even, decodes cleanly as UTF-16,
        // and does not contain excessive control/NUL characters (prevents MP3/binary false negatives).
        if let utf16Info = detectValidUTF16WithBOM(data) {
            _ = utf16Info
            return false
        }
        let sampleLen = min(data.count, 8192)
        var suspiciousControlCount = 0
        for offset in 0..<sampleLen {
            let byte = data[data.index(data.startIndex, offsetBy: offset)]
            if byte == 0x00 {
                return true
            }
            if byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C && byte != 0x1B {
                suspiciousControlCount += 1
            }
        }
        return sampleLen >= 16 && Double(suspiciousControlCount) / Double(sampleLen) > 0.30
    }

    private nonisolated static func detectValidUTF16WithBOM(_ data: Data) -> (text: String, encoding: String.Encoding)? {
        guard data.count >= 2, data.count % 2 == 0 else { return nil }
        let b0 = data[data.startIndex]
        let b1 = data[data.index(after: data.startIndex)]
        let encoding: String.Encoding
        if b0 == 0xFF && b1 == 0xFE {
            encoding = .utf16LittleEndian
        } else if b0 == 0xFE && b1 == 0xFF {
            encoding = .utf16BigEndian
        } else {
            return nil
        }
        // Decode with UTF-16 (which strips the BOM automatically when using .utf16, or drop 2-byte BOM for explicit endianness)
        let payload = data.dropFirst(2)
        guard let decoded = String(data: payload, encoding: encoding) else { return nil }
        let sampleScalars = decoded.unicodeScalars.prefix(4096)
        var total = 0
        var suspicious = 0
        for scalar in sampleScalars {
            total += 1
            let v = scalar.value
            if v == 0 {
                return nil
            }
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D && v != 0x0C {
                suspicious += 1
            }
        }
        if total >= 8 && Double(suspicious) / Double(total) > 0.15 {
            return nil
        }
        return (decoded, encoding)
    }

    nonisolated static func decodeTextFileWithEncoding(_ data: Data) -> (text: String, encoding: String.Encoding)? {
        if data.isEmpty {
            return ("", .utf8)
        }
        if let utf16 = detectValidUTF16WithBOM(data) {
            return utf16
        }
        guard !isLikelyBinaryData(data) else { return nil }
        // Older macOS Foundation versions keep U+FEFF when decoding UTF-8 BOM, while callers track hadUTF8BOM separately.
        if data.starts(with: SafeTextFileIO.utf8BOM),
           let utf8 = String(data: data.dropFirst(SafeTextFileIO.utf8BOM.count), encoding: .utf8) {
            return (utf8, .utf8)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, .utf8)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return (latin1, .isoLatin1)
        }
        return nil
    }

    /// Strict text decoder for automated batch replacement (no blind ISO-Latin-1 fallback).
    nonisolated static func decodeTextFileStrict(_ data: Data) -> (text: String, encoding: String.Encoding)? {
        if data.isEmpty {
            return ("", .utf8)
        }
        if let utf16 = detectValidUTF16WithBOM(data) {
            return utf16
        }
        guard !isLikelyBinaryData(data) else { return nil }
        // Older macOS Foundation versions keep U+FEFF when decoding UTF-8 BOM, while callers track hadUTF8BOM separately.
        if data.starts(with: SafeTextFileIO.utf8BOM),
           let utf8 = String(data: data.dropFirst(SafeTextFileIO.utf8BOM.count), encoding: .utf8) {
            return (utf8, .utf8)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, .utf8)
        }
        return nil
    }

    nonisolated static func decodeTextFile(_ data: Data) -> String? {
        decodeTextFileWithEncoding(data)?.text
    }

    nonisolated static func encodeText(_ text: String, encoding: String.Encoding) -> Data? {
        if encoding == .utf16LittleEndian {
            var out = Data([0xFF, 0xFE])
            guard let body = text.data(using: .utf16LittleEndian) else { return nil }
            out.append(body)
            return out
        }
        if encoding == .utf16BigEndian {
            var out = Data([0xFE, 0xFF])
            guard let body = text.data(using: .utf16BigEndian) else { return nil }
            out.append(body)
            return out
        }
        return text.data(using: encoding)
    }

    // MARK: - External URL Opening

    nonisolated static func parseExternalURL(_ url: URL) -> ExternalOpenTarget? {
        if url.isFileURL {
            return ExternalOpenTarget(url: url.standardized, line: nil)
        }
        guard url.scheme?.lowercased() == "swiftflash",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        switch components.host?.lowercased() {
        case "file":
            let rawPath = components.path
            guard !rawPath.isEmpty, rawPath != "/" else { return nil }
            let (resolvedPath, line, column) = resolvePathAndLineSuffix(rawPath)
            guard !resolvedPath.isEmpty, resolvedPath != "/" else { return nil }
            return ExternalOpenTarget(url: URL(fileURLWithPath: resolvedPath).standardized, line: line, column: column)

        case "open":
            guard let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
                  !path.isEmpty else {
                return nil
            }
            let line: Int?
            if let lineRaw = components.queryItems?.first(where: { $0.name == "line" })?.value,
               let parsedLine = Int(lineRaw), parsedLine > 0 {
                line = parsedLine
            } else {
                line = nil
            }
            let column: Int?
            if let colRaw = components.queryItems?.first(where: { $0.name == "column" })?.value,
               let parsedCol = Int(colRaw), parsedCol > 0 {
                column = parsedCol
            } else {
                column = nil
            }
            return ExternalOpenTarget(url: URL(fileURLWithPath: path).standardized, line: line, column: column)

        default:
            return nil
        }
    }

    nonisolated static func resolvePathAndLineSuffix(_ rawPath: String) -> (path: String, line: Int?, column: Int?) {
        let fm = FileManager.default
        if fm.fileExists(atPath: rawPath) {
            return (rawPath, nil, nil)
        }
        guard let first = stripTrailingPositiveInt(rawPath) else {
            return (rawPath, nil, nil)
        }
        if fm.fileExists(atPath: first.prefix) {
            return (first.prefix, first.number, nil)
        }
        if let second = stripTrailingPositiveInt(first.prefix) {
            return (second.prefix, second.number, first.number)
        }
        return (first.prefix, first.number, nil)
    }

    private nonisolated static func stripTrailingPositiveInt(_ value: String) -> (prefix: String, number: Int)? {
        guard let colonIndex = value.lastIndex(of: ":") else { return nil }
        let suffix = value[value.index(after: colonIndex)...]
        guard !suffix.isEmpty,
              suffix.allSatisfy({ $0.isASCII && $0 >= "0" && $0 <= "9" }),
              let number = Int(suffix),
              number > 0 else {
            return nil
        }
        let prefix = String(value[..<colonIndex])
        guard !prefix.isEmpty, prefix != "/" else { return nil }
        return (prefix, number)
    }

    func openExternalURLs(_ urls: [URL]) {
        var directories: [URL] = []
        var seenDirectoryPaths = Set<String>()
        var files: [ExternalOpenTarget] = []
        var seenFileKeys = Set<String>()

        for url in urls {
            guard let target = Self.parseExternalURL(url) else { continue }
            let stdURL = target.url.standardized
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: stdURL.path, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                if seenDirectoryPaths.insert(stdURL.path).inserted {
                    directories.append(stdURL)
                }
            } else {
                let dedupeKey = "\(stdURL.path)#\(target.line.map(String.init) ?? ""):\(target.column.map(String.init) ?? "")"
                if seenFileKeys.insert(dedupeKey).inserted {
                    files.append(ExternalOpenTarget(url: stdURL, line: target.line, column: target.column))
                }
            }
        }

        if let primaryDir = directories.first {
            for extraDir in directories.dropFirst() {
                if !windowProjects.contains(where: { $0.standardized.path == extraDir.path }) {
                    windowProjects.append(extraDir)
                }
                recordRecentProject(extraDir)
            }
            if !hasWorkspaceOpen || rootURL.standardized.path != primaryDir.path {
                switchProject(to: primaryDir)
                guard hasWorkspaceOpen, rootURL.standardized.path == primaryDir.path else { return }
            }
        }

        for fileTarget in files {
            openFile(url: fileTarget.url, atLine: fileTarget.line, atColumn: fileTarget.column)
        }
    }

    nonisolated static func sha256Digest(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    enum DiskWriteCheckResult: Equatable {
        case ok(snapshot: FileDiskSnapshot?, hash: Data?)
        case deleted
        case conflict(snapshot: FileDiskSnapshot?, hash: Data?)
        case unreadable(String)
    }

    func checkDiskStateBeforeWrite(
        at url: URL,
        baselineSnapshot: FileDiskSnapshot?,
        baselineHash: Data?,
        baselineText: String,
        encoding: String.Encoding,
        hasExternalConflict: Bool,
        isDeletedOnDisk: Bool
    ) -> DiskWriteCheckResult {
        let stdURL = url.standardized
        let fm = FileManager.default
        guard fm.fileExists(atPath: stdURL.path) else {
            return .deleted
        }
        let currentMeta = FileDiskSnapshot.capture(at: stdURL)
        // A same-size external edit can preserve the inode and modification date.
        guard Self.isWithinEditableFileSizeLimit(stdURL) else {
            return .unreadable(CocoaError(.fileReadUnknown).localizedDescription)
        }
        let diskData: Data
        do {
            diskData = try Data(contentsOf: stdURL)
        } catch {
            return .unreadable(error.localizedDescription)
        }
        let diskHash = Self.sha256Digest(of: diskData)
        if let baselineHash {
            if diskHash == baselineHash && !hasExternalConflict && !isDeletedOnDisk {
                return .ok(snapshot: currentMeta, hash: diskHash)
            }
            if diskHash == baselineHash && hasExternalConflict {
                return .ok(snapshot: currentMeta, hash: diskHash)
            }
            return .conflict(snapshot: currentMeta, hash: diskHash)
        }
        // Legacy fallback when a tab was constructed without a raw byte hash.
        if let decoded = Self.decodeTextFileWithEncoding(diskData),
           DocumentPolicy.identical(decoded.text, baselineText),
           decoded.encoding == encoding,
           !hasExternalConflict,
           !isDeletedOnDisk {
            return .ok(snapshot: currentMeta, hash: diskHash)
        }
        return .conflict(snapshot: currentMeta, hash: diskHash)
    }

    func promptExternalConflictOverwrite(title: String, isDeleted: Bool) -> Bool {
        let alertTitle = L10n("alert.externalConflict.titleFormat", title)
        let alertMessage = isDeleted
            ? L10n("alert.externalConflict.deletedMessage")
            : L10n("alert.externalConflict.overwriteMessage")
        if let handler = externalConflictPromptHandler {
            return handler(alertTitle, alertMessage, isDeleted)
        }
        let alert = NSAlert()
        alert.messageText = alertTitle
        alert.informativeText = alertMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n(isDeleted ? "alert.externalConflict.recreateButton" : "alert.externalConflict.overwriteButton"))
        alert.addButton(withTitle: L10n("common.cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Open, Create, Rename, Duplicate, Delete Files

    func openFile(
        url: URL,
        atLine line: Int? = nil,
        atColumn column: Int? = nil,
        matchLength: Int? = nil,
        recordHistory: Bool = true,
        targetPane: EditorPane? = nil,
        closed: ClosedFile? = nil
    ) {
        let targetURL = url.standardized
        lastOpenRequest = targetURL
        openTasks.removeValue(forKey: targetURL)?.cancel()
        let resolvedPane = targetPane ?? (isSplitEditorActive ? focusedEditorPane : .primary)
        let leavingTabID = focusedTabID

        if recordHistory {
            recordCurrentNavigationLocation()
        }

        if let existingIdx = openTabs.firstIndex(where: { $0.url?.standardized.path == targetURL.path }) {
            let targetID = openTabs[existingIdx].id
            autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: targetID)
            let alreadyShowingInPane: Bool
            if resolvedPane == .secondary && isSplitEditorActive {
                alreadyShowingInPane = (secondaryTabID == targetID)
                secondaryTabID = targetID
                focusedEditorPane = .secondary
            } else {
                alreadyShowingInPane = (activeTabID == targetID)
                activeTabID = targetID
                focusedEditorPane = .primary
            }

            if let line {
                let effectiveLength = (matchLength ?? 0) > 0 ? matchLength : nil
                if alreadyShowingInPane {
                    if let jumpToMatch = handlers(for: resolvedPane)?.jumpToMatch {
                        jumpToMatch(line, column, effectiveLength)
                    } else {
                        handlers(for: resolvedPane)?.jumpToLocation?(line, column)
                    }
                } else {
                    openTabs[existingIdx].pendingJumpLine = line
                    openTabs[existingIdx].pendingJumpColumn = column
                    openTabs[existingIdx].pendingJumpLength = effectiveLength
                }
            }
            syncFindStateAfterTabOrFocusChange()
            refreshTasksForCurrentContext()
            refreshActiveDocumentSymbols()
            handlers(for: resolvedPane)?.focusEditor?()
            persistCurrentProjectSession()
            return
        }

        if !Self.isWithinEditableFileSizeLimit(targetURL) {
            guard let fileSize = FileDiskSnapshot.capture(at: targetURL.resolvingSymlinksInPath())?.fileSize,
                  fileSize > Self.maxEditableFileSizeBytes else {
                statusMessage = L10n("status.failedOpenFileFormat", targetURL.lastPathComponent,
                                     CocoaError(.fileReadUnknown).localizedDescription)
                return
            }
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
            statusMessage = L10n("status.fileTooLargeFormat", formatted, targetURL.lastPathComponent)
            return
        }

        let startTime = DispatchTime.now().uptimeNanoseconds
        func finish(_ result: Result<RestoredDocument?, Error>) {
            let payload: RestoredDocument
            do {
                guard let loaded = try result.get() else {
                    statusMessage = L10n("status.binaryFileFormat", targetURL.lastPathComponent)
                    return
                }
                payload = loaded
            } catch {
                statusMessage = L10n("status.failedOpenFileFormat", targetURL.lastPathComponent, error.localizedDescription)
                return
            }
            guard !openTabs.contains(where: { $0.url == targetURL }),
                  FileDiskSnapshot.capture(at: targetURL.resolvingSymlinksInPath()) == payload.snapshot else { return }
            var tab = restoredTab(payload)
            tab.pendingJumpLine = line
            tab.pendingJumpColumn = column
            tab.pendingJumpLength = (matchLength ?? 0) > 0 ? matchLength : nil
            if let closed {
                tab.isPinned = closed.pinned
                tabViewStates[tab.id] = closed.state
            }
            let focus = lastOpenRequest == targetURL && focusedTabID == leavingTabID
            if focus { autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: tab.id) }
            let position = closed?.index ?? openTabs.count
            let index = tab.isPinned ? min(position, pinnedCount) : max(position, pinnedCount)
            openTabs.insert(tab, at: min(index, openTabs.count))
            guard focus else {
                persistCurrentProjectSession()
                return
            }
            if closed?.secondary == true && activeTabID != nil { isSplitEditorActive = true }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000.0
            if resolvedPane == .secondary && isSplitEditorActive {
                secondaryTabID = tab.id
                focusedEditorPane = .secondary
            } else {
                activeTabID = tab.id
                focusedEditorPane = .primary
            }
            syncFindStateAfterTabOrFocusChange()
            updateRenderLatency(elapsedMs)
            statusMessage = L10n("status.openedFileFormat", targetURL.lastPathComponent, elapsedMs)
            refreshTasksForCurrentContext()
            connectTabToLSP(tab)
            refreshActiveDocumentSymbols()
            handlers(for: resolvedPane)?.focusEditor?()
            persistCurrentProjectSession()
        }

        if !Self.shouldLoadInBackground(targetURL) {
            finish(Result { try Self.readDocument(targetURL) })
            return
        }
        let root = rootURL
        openTasks[targetURL] = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Self.readDocument(targetURL) }
            }.value
            guard !Task.isCancelled else { return }
            openTasks[targetURL] = nil
            guard rootURL == root, !isTornDown else { return }
            finish(result)
        }
    }

    func createNewUntitledFile() {
        let leavingTabID = focusedTabID
        let count = openTabs.filter { $0.url == nil && $0.virtualKey == nil }.count + 1
        var tab = EditorTab(
            id: UUID(),
            url: nil,
            title: count == 1 ? "Untitled.swift" : "Untitled-\(count).swift",
            content: "",
            savedContent: "",
            language: .swift
        )
        configureEditor(&tab)
        autoSaveTabIfLeavingOnFocusChange(from: leavingTabID, to: tab.id)
        openTabs.append(tab)
        if isSplitEditorActive && focusedEditorPane == .secondary {
            secondaryTabID = tab.id
            handlers(for: .secondary)?.focusEditor?()
        } else {
            activeTabID = tab.id
            focusedEditorPane = .primary
            handlers(for: .primary)?.focusEditor?()
        }
        syncFindStateAfterTabOrFocusChange()
        trackFocusedFile()
        statusMessage = L10n("status.createdBuffer")
    }

    func validatedRelativeURL(named rawName: String, inside baseDir: URL) -> URL? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\0") else {
            return nil
        }
        let segments = trimmed.split(separator: "/")
        guard !segments.isEmpty,
              segments.allSatisfy({ $0 != "." && $0 != ".." }) else {
            return nil
        }
        let resolvedBase = baseDir.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = resolvedBase.path == "/" ? "/" : resolvedBase.path + "/"
        let candidate = resolvedBase.appendingPathComponent(trimmed).standardizedFileURL
        guard candidate.path.hasPrefix(basePrefix) else {
            return nil
        }
        // Resolve the deepest existing ancestor (and candidate itself if present) to block symlink escapes.
        var probe = candidate
        var trailing: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) && probe.path != resolvedBase.path && probe.path != "/" {
            trailing.append(probe.lastPathComponent)
            probe = probe.deletingLastPathComponent()
        }
        let resolvedProbe = probe.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedProbe.path == resolvedBase.path || resolvedProbe.path.hasPrefix(basePrefix) else {
            return nil
        }
        var finalURL = resolvedProbe
        for part in trailing.reversed() {
            finalURL.appendPathComponent(part)
        }
        guard finalURL.path.hasPrefix(basePrefix) else {
            return nil
        }
        return candidate
    }

    func createFileInWorkspace(named fileName: String, inside directory: URL? = nil) {
        let baseDir = (directory ?? rootURL).standardizedFileURL
        guard let targetURL = validatedRelativeURL(named: fileName, inside: baseDir) else {
            statusMessage = L10n("status.invalidPath")
            return
        }
        let parentDir = targetURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: targetURL.path) {
                try "".write(to: targetURL, atomically: true, encoding: .utf8)
                reloadWorkspace(ensuringExpanded: [baseDir, parentDir])
                statusMessage = L10n("status.createdFileFormat", targetURL.lastPathComponent)
            }
            openFile(url: targetURL)
        } catch {
            statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
        }
    }

    // MARK: - Explorer Context Menu File Operations

    func promptNewFile(inside directory: URL) {
        let targetDir = directory.standardizedFileURL
        let folderDisplay = targetDir.path == rootURL.standardized.path ? rootURL.lastPathComponent : targetDir.lastPathComponent
        guard let name = promptForName(
            title: L10n("explorer.dialog.newFileTitle"),
            message: L10n("explorer.dialog.newFileMessage", folderDisplay),
            defaultValue: "",
            placeholder: L10n("explorer.dialog.newFilePlaceholder"),
            confirmTitle: L10n("explorer.dialog.create")
        ) else { return }

        guard let targetURL = validatedRelativeURL(named: name, inside: targetDir) else {
            statusMessage = L10n("status.invalidPath")
            return
        }

        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir) {
            if isDir.boolValue {
                statusMessage = L10n("status.itemExistsFormat", targetURL.lastPathComponent)
            } else {
                openFile(url: targetURL)
            }
            return
        }

        createFileInWorkspace(named: name, inside: targetDir)
    }

    func promptNewFolder(inside directory: URL) {
        let targetDir = directory.standardizedFileURL
        let folderDisplay = targetDir.path == rootURL.standardized.path ? rootURL.lastPathComponent : targetDir.lastPathComponent
        guard let name = promptForName(
            title: L10n("explorer.dialog.newFolderTitle"),
            message: L10n("explorer.dialog.newFolderMessage", folderDisplay),
            defaultValue: "",
            placeholder: L10n("explorer.dialog.newFolderPlaceholder"),
            confirmTitle: L10n("explorer.dialog.create")
        ) else { return }

        guard let targetURL = validatedRelativeURL(named: name, inside: targetDir) else {
            statusMessage = L10n("status.invalidPath")
            return
        }
        if FileManager.default.fileExists(atPath: targetURL.path) {
            statusMessage = L10n("status.itemExistsFormat", targetURL.lastPathComponent)
            return
        }

        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            reloadWorkspace(ensuringExpanded: [targetDir, targetURL])
            statusMessage = L10n("status.createdFolderFormat", targetURL.lastPathComponent)
        } catch {
            statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
        }
    }

    func promptRenameItem(at url: URL, isDirectory: Bool) {
        let sourceURL = url.standardized
        let oldName = sourceURL.lastPathComponent
        guard let newName = promptForName(
            title: L10n("explorer.dialog.renameTitle", oldName),
            message: L10n("explorer.dialog.renameMessage"),
            defaultValue: oldName,
            placeholder: oldName,
            confirmTitle: L10n("explorer.dialog.renameConfirm"),
            selectStemOnly: !isDirectory
        ) else { return }

        guard newName != oldName else { return }
        guard !isDirectory || !containsProjectRoot(sourceURL) else { statusMessage = L10n("status.invalidPath"); return }
        guard !newName.contains("/"), !newName.contains("\0"), newName != ".", newName != ".." else {
            statusMessage = L10n("status.invalidPath")
            return
        }

        let destURL = sourceURL.deletingLastPathComponent().appendingPathComponent(newName).standardized
        let isCaseOnlyRename = oldName.caseInsensitiveCompare(newName) == .orderedSame
        if !isCaseOnlyRename && FileManager.default.fileExists(atPath: destURL.path) {
            statusMessage = L10n("status.itemExistsFormat", newName)
            return
        }

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destURL)
            for ws in liveWorkspaces { ws.updateOpenTabsForRenamedItem(from: sourceURL, to: destURL, isDirectory: isDirectory) }
            reloadWorkspace(replacingExpandedPrefix: isDirectory ? (sourceURL, destURL) : nil)
            statusMessage = L10n("status.renamedFormat", newName)
        } catch {
            statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
        }
    }

    func duplicateItem(at url: URL, isDirectory: Bool) {
        let sourceURL = url.standardized
        let parentDir = sourceURL.deletingLastPathComponent()
        let fm = FileManager.default

        let ext = isDirectory ? "" : sourceURL.pathExtension
        let stem = isDirectory ? sourceURL.lastPathComponent : (sourceURL.lastPathComponent as NSString).deletingPathExtension

        func candidateName(index: Int) -> String {
            let suffix = index == 1 ? " copy" : " copy \(index)"
            return ext.isEmpty ? "\(stem)\(suffix)" : "\(stem)\(suffix).\(ext)"
        }

        var copyIndex = 1
        var destURL = parentDir.appendingPathComponent(candidateName(index: copyIndex)).standardized
        while fm.fileExists(atPath: destURL.path) {
            copyIndex += 1
            destURL = parentDir.appendingPathComponent(candidateName(index: copyIndex)).standardized
        }

        do {
            try fm.copyItem(at: sourceURL, to: destURL)
            reloadWorkspace(ensuringExpanded: [parentDir])
            if !isDirectory {
                openFile(url: destURL)
            }
            statusMessage = L10n("status.duplicatedFormat", destURL.lastPathComponent)
        } catch {
            statusMessage = L10n("status.fileOpFailedFormat", error.localizedDescription)
        }
    }

    func promptDeleteItem(at url: URL, isDirectory: Bool) {
        trashFiles([url])
    }

    func copyPathToPasteboard(_ url: URL, relative: Bool) {
        let value = relative ? relativePath(for: url.standardized) : url.standardized.path
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        statusMessage = L10n("status.copiedPathFormat", value)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url.standardized])
    }

    private func promptForName(
        title: String,
        message: String,
        defaultValue: String,
        placeholder: String,
        confirmTitle: String,
        selectStemOnly: Bool = false
    ) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: L10n("common.cancel"))

        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
        inputField.stringValue = defaultValue
        inputField.placeholderString = placeholder
        inputField.bezelStyle = .roundedBezel
        inputField.usesSingleLineMode = true
        inputField.lineBreakMode = .byTruncatingHead
        alert.accessoryView = inputField
        alert.window.initialFirstResponder = inputField

        DispatchQueue.main.async {
            alert.window.makeFirstResponder(inputField)
            if selectStemOnly && !defaultValue.isEmpty, let editor = inputField.currentEditor() {
                let stemLength = (defaultValue as NSString).deletingPathExtension.count
                if stemLength > 0 && !defaultValue.hasPrefix(".") && stemLength < defaultValue.count {
                    editor.selectedRange = NSRange(location: 0, length: stemLength)
                } else {
                    editor.selectAll(nil)
                }
            }
        }

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let trimmed = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func updateOpenTabsForRenamedItem(from oldURL: URL, to newURL: URL, isDirectory: Bool) {
        let oldPath = oldURL.standardized.path
        navigationHistory.relocate(from: oldURL, to: newURL)
        recentFiles = (userDefaults.stringArray(forKey: "swiftflash.recentFiles") ?? []).map {
            URL(fileURLWithPath: $0).relocated(from: oldURL, to: newURL)
        }
        for key in Array(closedFiles.keys) {
            closedFiles[key] = closedFiles[key]?.map { item in
                var changed = item
                changed.url = item.url.relocated(from: oldURL, to: newURL)
                return changed
            }
        }
        for preview in Array(markdownPreviewSources.values) {
            guard let url = preview.sourceURL else { continue }
            let destination = url.relocated(from: oldURL, to: newURL)
            if destination != url { relocatePreview(from: url.path, to: destination) }
        }

        // Remove stale diagnostics for old path(s).
        var diagChanged = false
        for diagPath in Array(diagnosticsByFile.keys) {
            if diagPath == oldPath || (isDirectory && diagPath.hasPrefix(oldPath + "/")) {
                diagnosticsByFile.removeValue(forKey: diagPath)
                diagChanged = true
            }
        }
        if diagChanged {
            onDiagnosticsUpdated?()
        }

        func relocated(_ tab: EditorTab) -> EditorTab? {
            guard let url = tab.url else { return nil }
            let target = url.relocated(from: oldURL, to: newURL)
            guard target != url else { return nil }
            var updated = tab
            updated.url = target
            updated.title = target.lastPathComponent
            updated.language = CodeLanguage.detect(from: target, content: tab.content)
            if updated.language != tab.language { updated.externalReloadRevision += 1 }
            // Preserve the last saved hash and force a disk comparison after a move.
            updated.savedDiskSnapshot = nil
            updated.isDeletedOnDisk = false
            configureEditor(&updated)
            return updated
        }
        for idx in openTabs.indices {
            let old = openTabs[idx]
            guard let updated = relocated(old) else { continue }
            if isProductionDefaults, let url = old.url {
                LSPManager.shared.notifyDocumentClosed(url: url, language: old.language, workspaceRoot: rootURL, ownerID: old.id)
            }
            openTabs[idx] = updated
            connectTabToLSP(updated)
            if updated.isDirty { scheduleAutoSave(for: updated.id) }
        }
        for (key, var snapshot) in projectSessions where key != rootURL.path {
            snapshot.openTabs = snapshot.openTabs.map { relocated($0) ?? $0 }
            projectSessions[key] = snapshot
        }
        explorerSelection = Set(explorerSelection.map { $0.relocated(from: oldURL, to: newURL) })
        persistCurrentProjectSession()
    }

    func closeOpenTabsForDeletedItem(at deletedURL: URL, isDirectory: Bool) {
        let deletedPath = deletedURL.standardized.path

        var diagChanged = false
        for diagPath in Array(diagnosticsByFile.keys) {
            if diagPath == deletedPath || (isDirectory && diagPath.hasPrefix(deletedPath + "/")) {
                diagnosticsByFile.removeValue(forKey: diagPath)
                diagChanged = true
            }
        }
        if diagChanged {
            onDiagnosticsUpdated?()
        }

        func affected(_ tab: EditorTab) -> Bool {
            guard let path = tab.url?.standardized.path else { return false }
            return path == deletedPath || (isDirectory && path.hasPrefix(deletedPath + "/"))
        }
        for (key, var snapshot) in projectSessions where key != rootURL.path {
            for i in snapshot.openTabs.indices where affected(snapshot.openTabs[i]) {
                snapshot.openTabs[i].isDeletedOnDisk = true
            }
            projectSessions[key] = snapshot
        }
        for i in openTabs.indices where openTabs[i].isDirty && affected(openTabs[i]) {
            cancelAutoSave(for: openTabs[i].id)
            openTabs[i].isDeletedOnDisk = true
        }
        let affectedTabs = openTabs.filter { tab in
            guard !tab.isDirty, let tabPath = tab.url?.standardized.path else { return false }
            return tabPath == deletedPath || (isDirectory && tabPath.hasPrefix(deletedPath + "/"))
        }
        for tab in affectedTabs {
            if let tabURL = tab.url, isProductionDefaults {
                LSPManager.shared.notifyDocumentClosed(
                    url: tabURL,
                    language: tab.language,
                    workspaceRoot: rootURL,
                    ownerID: tab.id
                )
            }
            tabViewStates.removeValue(forKey: tab.id)
        }

        openTabs.removeAll { tab in
            guard !tab.isDirty, let tabPath = tab.url?.standardized.path else { return false }
            return tabPath == deletedPath || (isDirectory && tabPath.hasPrefix(deletedPath + "/"))
        }
        if let activeTabID, !openTabs.contains(where: { $0.id == activeTabID }) {
            self.activeTabID = openTabs.last?.id
        }
        if let secID = secondaryTabID, !openTabs.contains(where: { $0.id == secID }) {
            if let fallback = openTabs.first(where: { $0.id != activeTabID }) {
                self.secondaryTabID = fallback.id
            } else {
                self.secondaryTabID = nil
                self.isSplitEditorActive = false
                self.focusedEditorPane = .primary
            }
        }
    }

    // MARK: - Encoding, Line Ending & Indentation Switching

    func setIndentStyle(_ style: IndentStyle, for tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        openTabs[idx].manualIndent = true
        openTabs[idx].indentStyle = style
        statusMessage = L10n("status.indentChangedFormat", style.displayLabel)
    }

    func convertLineEnding(to target: LineEnding, for tabID: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              openTabs[idx].virtualKey == nil else { return }
        let current = openTabs[idx].content
        let normalizedLF = current
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let converted = target == .lineFeed
            ? normalizedLF
            : normalizedLF.replacingOccurrences(of: "\n", with: target.rawValue)

        openTabs[idx].manualEnding = true
        openTabs[idx].lineEnding = target
        if converted != current {
            _ = openTabs[idx].updateBufferContent(converted)
            for pane in [EditorPane.primary, .secondary] {
                handlers(for: pane)?.syncBufferExternally?(tabID, converted)
            }
            if let url = openTabs[idx].url, isProductionDefaults {
                LSPManager.shared.notifyDocumentChanged(
                    url: url,
                    language: openTabs[idx].language,
                    content: converted,
                    workspaceRoot: rootURL
                )
            }
        }
        statusMessage = L10n("status.lineEndingChangedFormat", target.shortLabel)
    }

    func reopenTab(id tabID: UUID, withEncoding encoding: String.Encoding) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              let url = openTabs[idx].url else { return }
        if openTabs[idx].isDirty {
            let decision = promptUnsavedDecision(
                title: L10n("alert.saveChanges.titleFormat", openTabs[idx].title),
                message: L10n("alert.saveChanges.message")
            )
            switch decision {
            case .save:
                guard saveTab(at: idx) else { return }
            case .dontSave:
                break
            case .cancel:
                return
            }
        }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size <= Self.maxEditableFileSizeBytes,
              let data = try? Data(contentsOf: url) else { return }

        let decoded: String?
        if encoding == .utf16LittleEndian {
            let body = (data.count >= 2 && data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xFE)
                ? data.dropFirst(2) : data
            decoded = String(data: body, encoding: .utf16LittleEndian)
        } else if encoding == .utf16BigEndian {
            let body = (data.count >= 2 && data[data.startIndex] == 0xFE && data[data.index(after: data.startIndex)] == 0xFF)
                ? data.dropFirst(2) : data
            decoded = String(data: body, encoding: .utf16BigEndian)
        } else {
            decoded = String(data: data, encoding: encoding)
        }

        guard let text = decoded else {
            statusMessage = L10n("status.encodingFailedFormat", encoding.flashDisplayName)
            return
        }
        let diskMeta = FileDiskSnapshot.capture(at: url)
        let diskHash = Self.sha256Digest(of: data)
        openTabs[idx].manualEncoding = true
        openTabs[idx].encoding = encoding
        openTabs[idx].hadUTF8BOM = encoding == .utf8 && data.starts(with: SafeTextFileIO.utf8BOM)
        openTabs[idx].lineEnding = LineEnding.detect(in: text)
        openTabs[idx].replaceBufferAndMarkSaved(text, diskSnapshot: diskMeta, diskContentHash: diskHash)
        openTabs[idx].externalReloadRevision += 1
        syncFindStateAfterTabOrFocusChange()
        if isProductionDefaults {
            LSPManager.shared.notifyDocumentChanged(
                url: url,
                language: openTabs[idx].language,
                content: text,
                workspaceRoot: rootURL
            )
        }
        statusMessage = L10n("status.reopenedEncodingFormat", openTabs[idx].title, encoding.flashDisplayName)
    }

    @discardableResult
    func saveTabWithEncoding(_ encoding: String.Encoding, for tabID: UUID) -> Bool {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }),
              openTabs[idx].virtualKey == nil else { return false }
        let previous = openTabs[idx]
        openTabs[idx].manualEncoding = true
        openTabs[idx].encoding = encoding
        if encoding != .utf8 { openTabs[idx].hadUTF8BOM = false }
        if saveTab(id: tabID) { return true }
        if let index = openTabs.firstIndex(where: { $0.id == tabID }) {
            openTabs[index].encoding = previous.encoding
            openTabs[index].hadUTF8BOM = previous.hadUTF8BOM
            openTabs[index].manualEncoding = previous.manualEncoding
        }
        return false
    }

    // MARK: - Save & Application Termination Guard

    @discardableResult
    func saveTab(id: UUID) -> Bool {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return false }
        return saveTab(at: idx)
    }

    @discardableResult
    func saveActiveTab() -> Bool {
        guard let targetID = focusedTabID else { return false }
        return saveTab(id: targetID)
    }

    func saveActiveTabWithOptionalFormatting() {
        guard let tab = focusedTab else { return }
        let targetID = tab.id
        guard tab.virtualKey == nil else {
            _ = saveTab(id: targetID)
            return
        }
        if effectiveFormatOnSave && isProductionDefaults {
            formatActiveDocument { [weak self] in
                _ = self?.saveTab(id: targetID)
            }
        } else {
            _ = saveTab(id: targetID)
        }
    }

    func revertFile(_ tab: EditorTab) {
        guard tab.virtualKey == nil, let url = tab.url else { return }
        if tab.isDirty {
            let alert = NSAlert()
            alert.messageText = L10n("file.revertWarning", tab.title)
            alert.addButton(withTitle: L10n("common.cancel"))
            alert.addButton(withTitle: L10n("file.revert"))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            statusMessage = L10n("status.externalFileDeletedFormat", tab.title)
            return
        }
        reloadConflictedTab(id: tab.id)
    }

    func saveAs() {
        guard let tab = focusedTab, tab.virtualKey == nil else { return }
        let panel = NSSavePanel()
        panel.directoryURL = tab.url?.deletingLastPathComponent() ?? rootURL
        panel.nameFieldStringValue = tab.title
        isChoosingSaveLocation = true
        defer { isChoosingSaveLocation = false }
        cancelAutoSave(for: tab.id)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = saveAs(id: tab.id, to: url)
    }

    @discardableResult
    func saveAs(id: UUID, to url: URL) -> Bool {
        guard let i = openTabs.firstIndex(where: { $0.id == id }) else { return false }
        return saveTab(at: i, destination: url.standardized)
    }

    func saveAll() async {
        let root = rootURL
        var count = 0
        for id in openTabs.filter({ $0.isDirty && $0.virtualKey == nil }).map(\.id) {
            guard rootURL == root, let tab = openTabs.first(where: { $0.id == id }) else { return }
            if effectiveFormatOnSave && isProductionDefaults {
                await withCheckedContinuation { continuation in
                    formatActiveDocument(target: tab) { continuation.resume() }
                }
            }
            guard rootURL == root else { return }
            statusMessage = ""
            guard saveTab(id: id) else {
                statusMessage = L10n("file.saveStopped", count, tab.title, statusMessage)
                return
            }
            count += 1
        }
        statusMessage = L10n("file.savedCount", count)
    }

    private func isEligibleForAutoSave(_ tab: EditorTab) -> Bool {
        guard tab.virtualKey == nil,
              tab.url != nil,
              tab.isDirty,
              !tab.hasExternalConflict,
              !tab.isDeletedOnDisk else {
            return false
        }
        return true
    }

    func cancelAutoSave(for tabID: UUID) {
        autoSaveTasks[tabID]?.cancel()
        autoSaveTasks.removeValue(forKey: tabID)
    }

    func cancelAllAutoSaves() {
        for task in autoSaveTasks.values {
            task.cancel()
        }
        autoSaveTasks.removeAll()
    }

    func scheduleAutoSave(for tabID: UUID, overrideDelay: Double? = nil) {
        cancelAutoSave(for: tabID)
        guard ThemeManager.shared.autoSaveMode == .afterDelay,
              let tab = openTabs.first(where: { $0.id == tabID }),
              isEligibleForAutoSave(tab) else {
            return
        }
        let delay = min(86_400, max(0.05, overrideDelay ?? ThemeManager.shared.autoSaveDelay))
        let nanoseconds = UInt64(delay * 1_000_000_000)
        autoSaveTasks[tabID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !Task.isCancelled else { return }
            self.autoSaveTasks.removeValue(forKey: tabID)
            guard ThemeManager.shared.autoSaveMode == .afterDelay else { return }
            self.autoSaveTabIfNeeded(id: tabID)
        }
    }

    @discardableResult
    func autoSaveTabIfNeeded(id: UUID) -> Bool {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }),
              isEligibleForAutoSave(openTabs[idx]) else {
            return false
        }
        return saveTab(at: idx, silent: true)
    }

    func autoSaveAllDirtyTabs() {
        let eligibleIDs = openTabs.filter(isEligibleForAutoSave).map(\.id)
        for tabID in eligibleIDs {
            autoSaveTabIfNeeded(id: tabID)
        }
    }

    func handleWindowFocusLost() {
        guard !isChoosingSaveLocation, ThemeManager.shared.autoSaveMode == .onFocusChange else { return }
        autoSaveAllDirtyTabs()
    }

    private func preparedContent(_ tab: inout EditorTab, at url: URL, newDocument: Bool, project: URL? = nil) -> String {
        let rules = editingRules(for: url)
        if newDocument {
            if !tab.manualEncoding, let encoding = rules.charset { tab.encoding = encoding }
            configureEditor(&tab)
        }
        if !tab.manualEnding, let ending = rules.ending { tab.lineEnding = ending }
        var settings = hasWorkspaceOpen ? projectSettings : nil
        if let project {
            var cache = ProjectSettingsCache()
            settings = cache.load(for: project).settings
        }
        return rules.cleaned(tab.content, preferences: preferences, markdown: tab.language == .markdown,
                             lineEnding: tab.lineEnding, manualEnding: tab.manualEnding,
                             projectSettings: settings)
    }

    @discardableResult
    private func saveTab(at idx: Int, silent: Bool = false, destination: URL? = nil) -> Bool {
        guard !isTornDown, openTabs.indices.contains(idx) else { return false }
        var tab = openTabs[idx]
        if silent && tab.id == focusedTabID && (hostWindow?.firstResponder as? FlashTextView)?.hasMarkedText() == true { return false }
        cancelAutoSave(for: tab.id)
        if tab.virtualKey != nil {
            if !silent {
                statusMessage = L10n(tab.isMarkdownPreview ? "editor.markdown.previewReadOnly" : "status.diffReadOnly")
            }
            return false
        }
        if silent {
            guard isEligibleForAutoSave(tab), let url = tab.url, !hasUnsavedEditElsewhere(for: url) else {
                return false
            }
        }

        let expectedVersion = tab.contentVersion
        let oldLanguage = tab.language
        let oldURL = tab.url
        var chosen = destination ?? oldURL
        if chosen == nil {
            let panel = NSSavePanel()
            panel.directoryURL = rootURL
            panel.nameFieldStringValue = tab.title
            isChoosingSaveLocation = true
            defer { isChoosingSaveLocation = false }
            guard panel.runModal() == .OK, let url = panel.url else { return false }
            chosen = url.standardized
        }
        guard let targetURL = chosen, openTabs.indices.contains(idx), openTabs[idx].id == tab.id else { return false }
        let wasNewFile = oldURL?.standardized.path != targetURL.path
        let targetBeforePrompt = FileDiskSnapshot.capture(at: targetURL.resolvingSymlinksInPath())
        if wasNewFile {
            guard !isFileInUse(targetURL, excluding: tab.id) else {
                statusMessage = L10n("file.inUse", targetURL.lastPathComponent)
                return false
            }
            tab.url = targetURL
            tab.title = targetURL.lastPathComponent
            tab.language = CodeLanguage.detect(from: targetURL, content: tab.content)
        }
        if !wasNewFile {
            let diskCheck = checkDiskStateBeforeWrite(
                at: targetURL,
                baselineSnapshot: tab.savedDiskSnapshot,
                baselineHash: tab.savedDiskContentHash,
                baselineText: tab.savedContent,
                encoding: tab.encoding,
                hasExternalConflict: tab.hasExternalConflict,
                isDeletedOnDisk: tab.isDeletedOnDisk
            )
            switch diskCheck {
            case .ok:
                break
            case .deleted:
                openTabs[idx].isDeletedOnDisk = true
                if silent {
                    statusMessage = L10n("status.externalFileDeletedFormat", tab.title)
                    return false
                }
                guard promptExternalConflictOverwrite(title: tab.title, isDeleted: true) else {
                    statusMessage = L10n("status.externalFileDeletedFormat", tab.title)
                    return false
                }
            case .conflict:
                openTabs[idx].hasExternalConflict = true
                if silent {
                    statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                    return false
                }
                guard promptExternalConflictOverwrite(title: tab.title, isDeleted: false) else {
                    statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                    return false
                }
            case .unreadable(let errMsg):
                statusMessage = L10n("status.saveFailedFormat", errMsg)
                return false
            }
        }

        guard targetBeforePrompt == FileDiskSnapshot.capture(at: targetURL.resolvingSymlinksInPath()),
              openTabs.indices.contains(idx), openTabs[idx].id == tab.id,
              openTabs[idx].url == oldURL, openTabs[idx].contentVersion == expectedVersion else {
            statusMessage = L10n("status.externalFileChangedFormat", tab.title)
            return false
        }
        if wasNewFile && oldURL != nil { configureEditor(&tab) }
        let cleaned = preparedContent(&tab, at: targetURL, newDocument: oldURL == nil)
        guard let encoded = SafeTextFileIO.encodePreservingBOM(cleaned, encoding: tab.encoding, hadUTF8BOM: tab.hadUTF8BOM) else {
            statusMessage = L10n("status.encodingFailedFormat", tab.encoding.flashDisplayName)
            return false
        }
        do {
            let startTime = DispatchTime.now().uptimeNanoseconds
            guard targetBeforePrompt == FileDiskSnapshot.capture(at: targetURL.resolvingSymlinksInPath()) else {
                statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                return false
            }
            try SafeTextFileIO.writeDocument(encoded, to: targetURL)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000.0
            let savedMeta = FileDiskSnapshot.capture(at: targetURL)
            let savedHash = Self.sha256Digest(of: encoded)
            if !DocumentPolicy.identical(cleaned, tab.content) {
                let mounted = [EditorPane.primary, .secondary].contains { pane in
                    handlers(for: pane)?.applySaveCleanup?(tab.id, cleaned) == true
                }
                if !mounted { tab.externalReloadRevision += 1 }
                cancelAutoSave(for: tab.id)
                syncMarkdownPreviewIfOpen(forSourceURL: targetURL, content: cleaned)
            }
            let changedOnDisk = tab.savedDiskContentHash != savedHash
            if !wasNewFile, changedOnDisk, !tab.hasRecordedEdit {
                fileHistory?.capture(tab.savedContent, for: targetURL)
            }
            if !silent, changedOnDisk || tab.pendingSavedHistory {
                fileHistory?.capture(cleaned, for: targetURL)
            }
            let pending = silent && (changedOnDisk || tab.pendingSavedHistory)
            tab.replaceBufferAndMarkSaved(cleaned, diskSnapshot: savedMeta, diskContentHash: savedHash)
            tab.pendingSavedHistory = pending
            openTabs[idx] = tab
            if tab.id == focusedTabID && findState.isFindBarVisible { recomputeFindMatches() }
            statusMessage = silent
                ? L10n("status.autoSavedFileFormat", tab.title)
                : L10n("status.savedFileFormat", tab.title, elapsedMs)
            if wasNewFile {
                relocatePreview(from: oldURL?.path ?? tab.id.uuidString, to: targetURL)
                persistCurrentProjectSession()
                refreshTasksForCurrentContext()
                refreshActiveDocumentSymbols()
            }
            if isProductionDefaults {
                if wasNewFile {
                    if let oldURL {
                        LSPManager.shared.notifyDocumentClosed(url: oldURL, language: oldLanguage, workspaceRoot: rootURL, ownerID: tab.id)
                    }
                    connectTabToLSP(tab)
                } else if !tab.isLargeFileMode {
                    LSPManager.shared.recordOwnerBufferContent(url: targetURL, ownerID: tab.id, content: tab.content)
                    LSPManager.shared.notifyDocumentSaved(
                        url: targetURL,
                        language: tab.language,
                        content: tab.content,
                        workspaceRoot: rootURL
                    )
                }
            }
            if wasNewFile && hasWorkspaceOpen {
                reloadWorkspace(ensuringExpanded: [targetURL.deletingLastPathComponent()])
            } else {
                // Fast path: overwriting an existing file only needs Git status refresh,
                // not a full 8,000-file index and FileItem tree rebuild.
                refreshGitMetadata()
            }
            return true
        } catch {
            statusMessage = L10n("status.saveFailedFormat", error.localizedDescription)
            return false
        }
    }

    func dirtyTabCountAcrossAllSessions() -> Int {
        var count = openTabs.filter(\.isDirty).count
        let currentKey = rootURL.standardized.path
        for (key, snapshot) in projectSessions where key != currentKey {
            count += snapshot.openTabs.filter(\.isDirty).count
        }
        return count
    }

    /// Saves all dirty tabs in the active workspace and background project snapshots while enforcing
    /// identical external-conflict and deletion guards on every file.
    func saveAllDirtyTabsAcrossSessions() -> Bool {
        // Save all dirty tabs in the current workspace first.
        for id in openTabs.filter(\.isDirty).map(\.id) {
            if !saveTab(id: id) {
                return false
            }
        }
        // Save any dirty tabs stored in cached background project sessions.
        let currentKey = rootURL.standardized.path
        for (sessionKey, var snapshot) in projectSessions where sessionKey != currentKey {
            for idx in snapshot.openTabs.indices where snapshot.openTabs[idx].isDirty {
                var tab = snapshot.openTabs[idx]
                let wasNewFile = (tab.url == nil)
                if tab.url == nil {
                    let panel = NSSavePanel()
                    panel.directoryURL = URL(fileURLWithPath: sessionKey)
                    panel.nameFieldStringValue = tab.title
                    guard panel.runModal() == .OK, let chosen = panel.url else {
                        return false
                    }
                    guard !isFileInUse(chosen, excluding: tab.id) else {
                        statusMessage = L10n("file.inUse", chosen.lastPathComponent)
                        return false
                    }
                    tab.url = chosen.standardized
                    tab.title = chosen.lastPathComponent
                    tab.language = CodeLanguage.detect(from: chosen, content: tab.content)
                }
                guard let url = tab.url else { return false }
                let before = FileDiskSnapshot.capture(at: url.resolvingSymlinksInPath())
                if !wasNewFile {
                    let diskCheck = checkDiskStateBeforeWrite(
                        at: url,
                        baselineSnapshot: tab.savedDiskSnapshot,
                        baselineHash: tab.savedDiskContentHash,
                        baselineText: tab.savedContent,
                        encoding: tab.encoding,
                        hasExternalConflict: tab.hasExternalConflict,
                        isDeletedOnDisk: tab.isDeletedOnDisk
                    )
                    switch diskCheck {
                    case .ok:
                        break
                    case .deleted:
                        tab.isDeletedOnDisk = true
                        snapshot.openTabs[idx] = tab
                        projectSessions[sessionKey] = snapshot
                        guard promptExternalConflictOverwrite(title: tab.title, isDeleted: true) else {
                            statusMessage = L10n("status.externalFileDeletedFormat", tab.title)
                            return false
                        }
                    case .conflict:
                        tab.hasExternalConflict = true
                        snapshot.openTabs[idx] = tab
                        projectSessions[sessionKey] = snapshot
                        guard promptExternalConflictOverwrite(title: tab.title, isDeleted: false) else {
                            statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                            return false
                        }
                    case .unreadable(let errMsg):
                        statusMessage = L10n("status.saveFailedFormat", errMsg)
                        return false
                    }
                }
                let cleaned = preparedContent(&tab, at: url, newDocument: wasNewFile, project: URL(fileURLWithPath: sessionKey))
                guard let encoded = SafeTextFileIO.encodePreservingBOM(cleaned, encoding: tab.encoding, hadUTF8BOM: tab.hadUTF8BOM) else {
                    statusMessage = L10n("status.encodingFailedFormat", tab.encoding.flashDisplayName)
                    return false
                }
                do {
                    guard before == FileDiskSnapshot.capture(at: url.resolvingSymlinksInPath()) else {
                        statusMessage = L10n("status.externalFileChangedFormat", tab.title)
                        return false
                    }
                    try SafeTextFileIO.writeDocument(encoded, to: url)
                    let savedMeta = FileDiskSnapshot.capture(at: url)
                    let savedHash = Self.sha256Digest(of: encoded)
                    if !DocumentPolicy.identical(cleaned, tab.content) { tab.externalReloadRevision += 1 }
                    if !wasNewFile, !tab.hasRecordedEdit { fileHistory?.capture(tab.savedContent, for: url) }
                    fileHistory?.capture(cleaned, for: url)
                    tab.replaceBufferAndMarkSaved(cleaned, diskSnapshot: savedMeta, diskContentHash: savedHash)
                    snapshot.openTabs[idx] = tab
                    recovery.clear(tab.id)
                    // Persist each saved background tab immediately so later cancel/failure does not lose URLs.
                    projectSessions[sessionKey] = snapshot
                } catch {
                    statusMessage = L10n("status.saveFailedFormat", error.localizedDescription)
                    return false
                }
            }
            projectSessions[sessionKey] = snapshot
        }
        return true
    }

    /// Prompts the user before quitting if any tab (including background project snapshots) has unsaved changes.
    /// Returns `true` if termination may proceed, or `false` if cancelled.
    func confirmTerminationWithUnsavedChanges() -> Bool {
        let dirtyCount = dirtyTabCountAcrossAllSessions()
        guard dirtyCount > 0 else { return true }

        let alert = NSAlert()
        alert.messageText = L10n("alert.unsavedQuit.titleFormat", dirtyCount)
        alert.informativeText = L10n("alert.unsavedQuit.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n("alert.unsavedQuit.saveAll"))
        alert.addButton(withTitle: L10n("alert.unsavedQuit.quitWithoutSaving"))
        alert.addButton(withTitle: L10n("common.cancel"))

        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            return true
        }
        if response == .alertThirdButtonReturn {
            return false
        }

        return saveAllDirtyTabsAcrossSessions()
    }

    // MARK: - In-File Find & Replace + Go to Line

    func presentFindBar(replace: Bool) {
        guard let tab = focusedTab else { return }
        findState.isGoToLineVisible = false
        findState.isFindBarVisible = true
        if replace {
            findState.isReplaceExpanded = true
        }
        let selRange = selectedRange(for: tab.id)
        if selRange.length > 0 {
            let ns = tab.content as NSString
            if selRange.location >= 0 && selRange.location + selRange.length <= ns.length {
                let selected = ns.substring(with: selRange)
                if !selected.contains("\n"), !selected.isEmpty {
                    findState.findQuery = selected
                }
            }
        }
        findState.focusRequestNonce &+= 1
        recomputeFindMatches()
    }

    func presentGoToLine() {
        guard focusedTab != nil else { return }
        findState.isFindBarVisible = false
        findState.isGoToLineVisible = true
        findState.goToLineInput = ""
        findState.focusRequestNonce &+= 1
    }

    func closeFindAndGoToLine() {
        findState.scope = nil
        findState.isFindBarVisible = false
        findState.isGoToLineVisible = false
        onFindMatchesChanged?()
        onFocusEditorRequested?()
    }

    func syncFindStateAfterTabOrFocusChange() {
        if findState.matchesTabID != focusedTabID { findState.scope = nil }
        if findState.isFindBarVisible {
            recomputeFindMatches()
        } else {
            findState.invalidateMatches()
            onFindMatchesChanged?()
        }
    }

    func recomputeFindMatches(fromCursor overrideCursor: Int? = nil) {
        guard let tab = focusedTab else {
            findState.invalidateMatches()
            onFindMatchesChanged?()
            return
        }
        let cursor = overrideCursor ?? selectedRange(for: tab.id).location
        findState.recomputeMatches(
            in: tab.content,
            tabID: tab.id,
            contentVersion: tab.contentVersion,
            cursorLocation: cursor
        )
        onFindMatchesChanged?()
    }

    func findNextInActiveFile() {
        findState.recordHistory()
        guard let tab = focusedTab else { return }
        if !findState.isMatchesValid(for: tab) && !findState.findQuery.isEmpty {
            recomputeFindMatches()
        }
        guard findState.isMatchesValid(for: tab) else { return }
        let sel = selectedRange(for: tab.id)
        if let range = findState.stepMatch(forward: true, cursorLocation: sel.location + sel.length) {
            onHighlightRangeRequested?(range)
            onFindMatchesChanged?()
        }
    }

    func findPreviousInActiveFile() {
        findState.recordHistory()
        guard let tab = focusedTab else { return }
        if !findState.isMatchesValid(for: tab) && !findState.findQuery.isEmpty {
            recomputeFindMatches()
        }
        guard findState.isMatchesValid(for: tab) else { return }
        let sel = selectedRange(for: tab.id)
        if let range = findState.stepMatch(forward: false, cursorLocation: sel.location) {
            onHighlightRangeRequested?(range)
            onFindMatchesChanged?()
        }
    }

    func replaceCurrentInActiveFile() {
        guard let tab = focusedTab,
              tab.virtualKey == nil,
              !tab.isMarkdownPreview,
              !findState.findQuery.isEmpty else {
            return
        }
        if !findState.isMatchesValid(for: tab) {
            recomputeFindMatches()
            return
        }
        guard !findState.matches.isEmpty else { return }
        let idx = (findState.currentMatchIndex >= 0 && findState.currentMatchIndex < findState.matches.count)
            ? findState.currentMatchIndex
            : 0
        let targetRange = findState.matches[idx]
        guard let expandedReplacement = EditorFindEngine.validatedReplacementString(
            in: tab.content,
            matchRange: targetRange,
            query: findState.findQuery,
            replacement: findState.replaceQuery,
            isCaseSensitive: findState.isCaseSensitive,
            isRegex: findState.isRegex, wholeWord: findState.wholeWord
        ) else {
            recomputeFindMatches()
            return
        }
        let advanceCursorTo = targetRange.location + (expandedReplacement as NSString).length
        findState.recordHistory(replacing: true)
        if let scope = findState.scope {
            guard NSIntersectionRange(scope, targetRange) == targetRange else { return }
        }
        onReplaceTextInActiveEditor?(targetRange, expandedReplacement)
        // Advance past the inserted text so replacements containing the query (e.g. `foo` -> `foobar`) never loop in place.
        recomputeFindMatches(fromCursor: advanceCursorTo)
        if let nextRange = findState.matches.indices.contains(findState.currentMatchIndex)
            ? findState.matches[findState.currentMatchIndex]
            : findState.matches.first {
            onHighlightRangeRequested?(nextRange)
        }
    }

    func replaceAllInActiveFile() {
        guard let tab = focusedTab,
              tab.virtualKey == nil,
              !tab.isMarkdownPreview,
              !findState.findQuery.isEmpty else {
            return
        }
        if findState.scope != nil && !findState.isMatchesValid(for: tab) { recomputeFindMatches(); return }
        findState.recordHistory(replacing: true)
        let result = EditorFindEngine.replaceAll(
            in: tab.content,
            query: findState.findQuery,
            replacement: findState.replaceQuery,
            isCaseSensitive: findState.isCaseSensitive,
            isRegex: findState.isRegex, wholeWord: findState.wholeWord, scope: findState.scope
        )
        guard result.count > 0 else { return }
        if let url = tab.url, !DocumentPolicy.identical(result.updatedText, tab.content) {
            fileHistory?.capture(tab.content, for: url)
        }
        if let scope = findState.scope {
            let length = scope.length + result.updatedText.utf16.count - tab.content.utf16.count
            let updatedScope = NSRange(location: scope.location, length: length)
            onReplaceTextInActiveEditor?(scope, (result.updatedText as NSString).substring(with: updatedScope))
        } else {
            onReplaceAllTextInActiveEditor?(result.updatedText)
        }
        recomputeFindMatches()
        statusMessage = L10n("find.replacedAllCountFormat", result.count)
    }

    func commitGoToLine() {
        let trimmed = findState.goToLineInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let line = Int(trimmed), line > 0 {
            recordCurrentNavigationLocation()
            onJumpToLocationRequested?(line, nil)
        }
        findState.isGoToLineVisible = false
        findState.goToLineInput = ""
        onFocusEditorRequested?()
    }
}
