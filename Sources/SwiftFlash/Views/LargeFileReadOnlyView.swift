import AppKit
import SwiftUI

// MARK: - Low-Memory Streaming Read-Only Viewer for Oversized Files (> DocumentPolicy.byteLimit)

struct LargeFileReadOnlyView: View {
    @ObservedObject var workspace: WorkspaceState
    let tab: EditorTab
    @ObservedObject private var themeManager = ThemeManager.shared

    @State private var reader: SparseFileReader?
    @State private var snapshot: SparseFileIndexSnapshot?
    @State private var lineJumpInput: String = ""
    @State private var indexTask: Task<Void, Never>?
    @State private var targetScrollLine: Int?
    @State private var reloadToken: Int = 0

    private var lineCount: Int {
        max(1, snapshot?.totalLineCount ?? 1)
    }

    private var formattedSize: String {
        let bytes = Int64(snapshot?.fileSizeBytes ?? UInt64(max(0, tab.streamingFileSizeBytes ?? 0)))
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let font = themeManager.editorFont(size: themeManager.editorFontSize)
        let lineHeight = max(16, themeManager.computedLineHeight(for: font))

        VStack(spacing: 0) {
            banner
            ChromeHairline()

            if let reader {
                ScrollViewReader { proxy in
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(0..<lineCount, id: \.self) { idx in
                                HStack(spacing: 10) {
                                    Text("\(idx + 1)")
                                        .font(.system(size: max(10, themeManager.editorFontSize - 2), design: .monospaced))
                                        .foregroundColor(Color(nsColor: ZedTheme.gutterText))
                                        .frame(width: 68, alignment: .trailing)
                                    Text(verbatim: reader.readLine(at: idx))
                                        .font(Font(font))
                                        .foregroundColor(Color(nsColor: ZedTheme.plainText))
                                        .textSelection(.enabled)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: lineHeight, alignment: .leading)
                                .id(idx)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: targetScrollLine) { _, newLine in
                        guard let newLine else { return }
                        let clamped = max(0, min(lineCount - 1, newLine - 1))
                        proxy.scrollTo(clamped, anchor: .center)
                        targetScrollLine = nil
                    }
                }
                .background(Color(nsColor: ZedTheme.background))
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n("largeFile.readOnly.indexingFormat", formattedSize, 0))
                        .font(.system(size: 12))
                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: ZedTheme.background))
            }
        }
        .onAppear { startIndexing() }
        .onChange(of: tab.url) { _, _ in startIndexing() }
        .onChange(of: reloadToken) { _, _ in startIndexing() }
        .onDisappear {
            indexTask?.cancel()
            indexTask = nil
        }
    }

    private var banner: some View {
        HStack(spacing: 10) {
            Text(L10n("largeFile.readOnly.badge"))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.typeName))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: ZedTheme.typeName).opacity(0.16)))

            if let snap = snapshot, snap.isComplete {
                Text(L10n("largeFile.readOnly.bannerFormat", formattedSize, snap.totalLineCount))
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
            } else {
                let pct = Int(((snapshot?.progress ?? 0) * 100).rounded())
                Text(L10n("largeFile.readOnly.indexingFormat", formattedSize, pct))
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            }

            Spacer()

            HStack(spacing: 4) {
                TextField(L10n("largeFile.readOnly.lineJumpPlaceholder"), text: $lineJumpInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 78)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: ZedTheme.background)))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: ZedTheme.border), lineWidth: 1))
                    .onSubmit { triggerLineJump() }

                Button(L10n("largeFile.readOnly.jump")) {
                    triggerLineJump()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.function))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            }

            Button {
                reloadToken &+= 1
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            }
            .buttonStyle(.plain)
            .help(L10n("file.revert"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: ZedTheme.tabBarBackground))
    }

    private func triggerLineJump() {
        let trimmed = lineJumpInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = Int(trimmed), line >= 1 else { return }
        targetScrollLine = line
    }

    private func startIndexing() {
        indexTask?.cancel()
        guard let url = tab.url else { return }
        let knownSize = tab.streamingFileSizeBytes.map { UInt64(max(0, $0)) }
        let newReader = SparseFileReader(url: url, knownFileSize: knownSize)
        self.reader = newReader
        self.snapshot = newReader.snapshot()

        if let pending = tab.pendingJumpLine {
            self.targetScrollLine = pending
            workspace.clearPendingJump(for: tab.id)
        }

        indexTask = Task.detached(priority: .utility) {
            try? newReader.buildIndex(
                isCancelled: { Task.isCancelled },
                onProgress: { snap in
                    Task { @MainActor in
                        self.snapshot = snap
                    }
                }
            )
            let finalSnap = newReader.snapshot()
            await MainActor.run {
                self.snapshot = finalSnap
                PerformanceBenchmark.sampleFootprint()
                if PerformanceBenchmark.isAutoScrollEnabled && PerformanceBenchmark.claimAutoScrollSlot() {
                    PerformanceBenchmark.markFirstFrame()
                    PerformanceBenchmark.emitReportIfNeeded()
                    if PerformanceBenchmark.shouldExitAfterBench {
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }
}
