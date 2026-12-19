import AppKit

/// One ordered disk writer. Save/discard always queues after any already submitted snapshot.
@MainActor
final class DraftRecovery {
    private static let writer = DispatchQueue(label: "dev.swiftflash.recovery", qos: .utility)
    private var firstEdit: [UUID: ContinuousClock.Instant] = [:]
    private var pending: [UUID: Task<Void, Never>] = [:]
    private struct Revision: Equatable {
        let version: UInt64
        let path: String?
        let encoding: UInt
    }
    private var tracked: [UUID: Revision] = [:]
    private var originals: [UUID: URL] = [:]

    func record(_ tab: EditorTab, in workspace: WorkspaceState, replacing original: URL? = nil) {
        guard workspace.isProductionDefaults, tab.virtualKey == nil else { return }
        let id = tab.id
        if let original { originals[id] = original }
        guard tab.isDirty else { clear(id); return }
        let revision = Revision(version: tab.contentVersion, path: tab.url?.path, encoding: tab.encoding.rawValue)
        guard tracked[id] != revision || original != nil else { return }
        let draft = RecoveryDraft(title: tab.title, path: tab.url?.path,
                                  project: workspace.hasWorkspaceOpen ? workspace.rootURL.path : nil,
                                  text: tab.content, language: tab.language.rawValue,
                                  encoding: tab.encoding.rawValue, date: Date(), hadUTF8BOM: tab.hadUTF8BOM)
        tracked[id] = revision
        pending[id]?.cancel()
        let start = firstEdit[id] ?? .now
        firstEdit[id] = start
        let deadline = min(start.advanced(by: .seconds(5)), ContinuousClock.now.advanced(by: .milliseconds(650)))
        pending[id] = Task { [weak self, weak workspace] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.firstEdit[id] = nil
            self.pending[id] = nil
            let old = self.originals[id]
            Self.writer.async { [weak workspace] in
                do {
                    try RecoveryStore.local.write(draft, id: id)
                    if let old { try? FileManager.default.removeItem(at: old) }
                } catch {
                    DispatchQueue.main.async { [weak workspace] in
                        guard workspace?.recovery.tracked[id] == revision else { return }
                        workspace?.statusMessage = L10n("recovery.failed")
                    }
                }
            }
        }
    }

    func clear(_ id: UUID) {
        guard tracked.removeValue(forKey: id) != nil else { return }
        firstEdit[id] = nil
        pending.removeValue(forKey: id)?.cancel()
        let old = originals.removeValue(forKey: id)
        Self.writer.async {
            try? FileManager.default.removeItem(at: RecoveryStore.local.location(id))
            if let old { try? FileManager.default.removeItem(at: old) }
        }
    }

    func finish() {
        for id in Array(tracked.keys) { clear(id) }
        Self.writer.sync {}
    }

    static func offer(to workspace: WorkspaceState) async {
        do {
            let files = try await Task.detached(priority: .utility) { try RecoveryStore.local.candidates() }.value
            for file in files {
                guard workspace.hostWindow != nil else { return }
                let draft: RecoveryDraft
                do {
                    draft = try await Task.detached(priority: .utility) { try RecoveryStore.read(file) }.value
                } catch {
                    workspace.statusMessage = L10n("recovery.failed")
                    continue
                }
                guard workspace.hostWindow?.isVisible == true else { return }
                let alert = NSAlert()
                alert.messageText = L10n("recovery.title")
                alert.informativeText = [draft.path ?? draft.title, draft.project ?? "", draft.date.formatted(),
                                         L10n("recovery.detail")].joined(separator: "\n")
                alert.addButton(withTitle: L10n("recovery.copy"))
                alert.addButton(withTitle: L10n("recovery.later")).keyEquivalent = "\u{1b}"
                alert.addButton(withTitle: L10n("common.discard"))
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    workspace.createNewUntitledFile()
                    guard let index = workspace.openTabs.indices.last else { continue }
                    var copy = workspace.openTabs[index]
                    copy.title = L10n("recovery.name", draft.title)
                    copy.language = CodeLanguage(rawValue: draft.language) ?? .plainText
                    copy.encoding = String.Encoding.supportedFlashEncodings.first {
                        $0.encoding.rawValue == draft.encoding
                    }?.encoding ?? .utf8
                    copy.hadUTF8BOM = draft.hadUTF8BOM ?? false
                    copy.manualEncoding = true
                    copy.lineEnding = .detect(in: draft.text)
                    copy.indentStyle = .detect(in: draft.text)
                    _ = copy.updateBufferContent(draft.text)
                    copy.isDirty = true
                    copy.externalReloadRevision += 1
                    workspace.openTabs[index] = copy
                    workspace.recovery.record(copy, in: workspace, replacing: file)
                case .alertThirdButtonReturn:
                    try FileManager.default.removeItem(at: file)
                default: return
                }
            }
        } catch {
            workspace.statusMessage = L10n("recovery.failed")
        }
    }
}
