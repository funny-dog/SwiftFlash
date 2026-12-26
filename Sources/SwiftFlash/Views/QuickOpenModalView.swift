import AppKit
import SwiftUI

struct QuickOpenIndexedFile: Equatable, Sendable {
    let url: URL
    let path: String
    let relativePath: String
}

struct QuickOpenMatchEntry: Identifiable, Equatable, Sendable {
    var id: URL { url }
    let url: URL
    let relativePath: String
    let score: Int
}

enum QuickOpenMatcher {
    nonisolated static func relativePath(forPath path: String, url: URL, rootPrefix: String) -> String {
        if path.hasPrefix(rootPrefix) {
            return String(path.dropFirst(rootPrefix.count))
        }
        return url.lastPathComponent
    }

    nonisolated static func buildIndex(urls: [URL], rootPath: String) -> [QuickOpenIndexedFile] {
        let rootPrefix = rootPath + "/"
        var entries: [QuickOpenIndexedFile] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let path = url.path
            let rel = relativePath(forPath: path, url: url, rootPrefix: rootPrefix)
            entries.append(QuickOpenIndexedFile(url: url, path: path, relativePath: rel))
        }
        return entries
    }

    /// Selects up to `limit` best matches while preserving exact stable tie-breaking order
    /// (identical to `mapped.sorted { $0.score > $1.score }.prefix(limit)`) and recent-file priority
    /// when `query` is empty.
    nonisolated static func filter(
        indexedWorkspaceFiles: [QuickOpenIndexedFile],
        recentFiles: [URL],
        hasWorkspaceOpen: Bool,
        query: String,
        rootPath: String,
        limit: Int = 40
    ) -> [QuickOpenMatchEntry] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates: [QuickOpenIndexedFile] = hasWorkspaceOpen
            ? indexedWorkspaceFiles
            : buildIndex(urls: recentFiles, rootPath: rootPath)

        if trimmed.isEmpty {
            let rootPrefix = rootPath + "/"
            var results: [QuickOpenMatchEntry] = []
            results.reserveCapacity(min(limit, candidates.count))

            if hasWorkspaceOpen {
                var byPath: [String: QuickOpenIndexedFile] = [:]
                byPath.reserveCapacity(candidates.count)
                for entry in candidates {
                    if byPath[entry.path] == nil {
                        byPath[entry.path] = entry
                    }
                }
                var seen = Set<String>()
                seen.reserveCapacity(min(limit, recentFiles.count))
                for recentURL in recentFiles {
                    let path = recentURL.path
                    guard let indexedEntry = byPath[path] else { continue }
                    seen.insert(path)
                    if results.count < limit {
                        results.append(QuickOpenMatchEntry(
                            url: recentURL,
                            relativePath: indexedEntry.relativePath,
                            score: 1
                        ))
                    }
                }
                if results.count < limit {
                    for entry in candidates where !seen.contains(entry.path) {
                        results.append(QuickOpenMatchEntry(
                            url: entry.url,
                            relativePath: entry.relativePath,
                            score: 1
                        ))
                        if results.count >= limit { break }
                    }
                }
            } else {
                for url in recentFiles.prefix(limit) {
                    let path = url.path
                    results.append(QuickOpenMatchEntry(
                        url: url,
                        relativePath: relativePath(forPath: path, url: url, rootPrefix: rootPrefix),
                        score: 1
                    ))
                }
            }
            return results
        }

        let qLower = trimmed.lowercased()
        let qChars = Array(qLower)
        guard !qChars.isEmpty else { return [] }
        let qASCIIBytes: [UInt8]? = qLower.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x0D })
            ? Array(qLower.utf8)
            : nil

        // Bounded top-K array maintained in strict (score DESC, originalIndex ASC) order.
        // Because we scan candidates in index order, a later candidate with score <= top[limit-1].score
        // can never displace any existing top-K entry, guaranteeing identical stability to Swift's Timsort.
        var top: [QuickOpenMatchEntry] = []
        top.reserveCapacity(limit + 1)

        for entry in candidates {
            guard let score = scorePrepared(
                qLower: qLower,
                qChars: qChars,
                qASCIIBytes: qASCIIBytes,
                candidate: entry.relativePath
            ) else {
                continue
            }
            if top.count == limit && score <= top[limit - 1].score {
                continue
            }
            // Binary search for the first element with strictly smaller score (preserves FIFO tie order).
            var lo = 0
            var hi = top.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if top[mid].score >= score {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            top.insert(
                QuickOpenMatchEntry(url: entry.url, relativePath: entry.relativePath, score: score),
                at: lo
            )
            if top.count > limit {
                top.removeLast()
            }
        }
        return top
    }

    nonisolated static func fuzzyScore(query: String, candidate: String) -> Int? {
        let qLower = query.lowercased()
        let qChars = Array(qLower)
        guard !qChars.isEmpty else { return 1 }
        let qASCIIBytes: [UInt8]? = qLower.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x0D })
            ? Array(qLower.utf8)
            : nil
        return scorePrepared(qLower: qLower, qChars: qChars, qASCIIBytes: qASCIIBytes, candidate: candidate)
    }

    private nonisolated static func scorePrepared(
        qLower: String,
        qChars: [Character],
        qASCIIBytes: [UInt8]?,
        candidate: String
    ) -> Int? {
        if let qBytes = qASCIIBytes,
           let asciiResult = scoreASCIIFastPath(qLower: qLower, qBytes: qBytes, candidate: candidate) {
            return asciiResult
        }
        return scoreUnicodeFallback(qLower: qLower, qChars: qChars, candidate: candidate)
    }

    /// Returns `Optional<Int?>` where outer `nil` means "non-ASCII encountered; fall back to Unicode path",
    /// `.some(nil)` means "ASCII candidate did not match", and `.some(score)` means matched with exact score.
    private nonisolated static func scoreASCIIFastPath(
        qLower: String,
        qBytes: [UInt8],
        candidate: String
    ) -> Int?? {
        let qCount = qBytes.count
        var qi = 0
        var score = 0
        var consecutive = 0
        var ci = 0
        var prevByte: UInt8 = 0
        var lastSlashOffset = -1
        var lastByte: UInt8 = 0

        for byte in candidate.utf8 {
            if byte >= 0x80 || byte == 0x0D {
                return nil
            }
            if byte == 0x2F { // '/'
                lastSlashOffset = ci
            }
            lastByte = byte

            let isUpper = byte >= 0x41 && byte <= 0x5A
            let lowerByte = isUpper ? (byte &+ 32) : byte
            if qi < qCount && lowerByte == qBytes[qi] {
                qi += 1
                consecutive += 1
                score += 10 + consecutive * 6
                let isBoundary = ci == 0
                    || prevByte == 0x2F // '/'
                    || prevByte == 0x5F // '_'
                    || prevByte == 0x2D // '-'
                    || isUpper
                if isBoundary {
                    score += 15
                }
            } else {
                consecutive = 0
            }

            prevByte = byte
            ci += 1
        }

        guard qi == qCount else { return .some(nil) }

        if ci > 0 && lastByte != 0x2F {
            let nameStart = lastSlashOffset + 1
            if containsASCIICaseInsensitive(candidateUTF8: candidate.utf8, startOffset: nameStart, needleLower: qBytes) {
                score += 40
            }
        } else {
            let fileName = (candidate as NSString).lastPathComponent.lowercased()
            if fileName.contains(qLower) {
                score += 40
            }
        }
        score -= ci / 6
        return .some(score)
    }

    private nonisolated static func containsASCIICaseInsensitive(
        candidateUTF8: String.UTF8View,
        startOffset: Int,
        needleLower: [UInt8]
    ) -> Bool {
        let needleCount = needleLower.count
        guard needleCount > 0 else { return true }
        let startIdx = candidateUTF8.index(candidateUTF8.startIndex, offsetBy: startOffset)
        let hayCount = candidateUTF8.distance(from: startIdx, to: candidateUTF8.endIndex)
        guard hayCount >= needleCount else { return false }

        let firstNeedle = needleLower[0]
        var cur = startIdx
        let maxStarts = hayCount - needleCount
        for _ in 0...maxStarts {
            let b0 = candidateUTF8[cur]
            let l0 = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 &+ 32) : b0
            if l0 == firstNeedle {
                var matched = true
                var h = candidateUTF8.index(after: cur)
                var j = 1
                while j < needleCount {
                    let b = candidateUTF8[h]
                    let l = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                    if l != needleLower[j] {
                        matched = false
                        break
                    }
                    h = candidateUTF8.index(after: h)
                    j += 1
                }
                if matched { return true }
            }
            cur = candidateUTF8.index(after: cur)
        }
        return false
    }

    private nonisolated static func scoreUnicodeFallback(
        qLower: String,
        qChars: [Character],
        candidate: String
    ) -> Int? {
        let origChars = Array(candidate)
        var qi = 0
        var score = 0
        var consecutive = 0

        for ci in 0..<origChars.count {
            let origChar = origChars[ci]
            let loweredSegment = origChar.lowercased()
            var matched = false
            if qi < qChars.count {
                // Handle both 1-to-1 and rare 1-to-N Unicode lowercase expansions safely.
                let segChars = Array(loweredSegment)
                if segChars.count == 1 {
                    if segChars[0] == qChars[qi] {
                        matched = true
                        qi += 1
                    }
                } else if qi + segChars.count <= qChars.count
                            && Array(qChars[qi..<(qi + segChars.count)]) == segChars {
                    matched = true
                    qi += segChars.count
                }
            }

            if matched {
                consecutive += 1
                score += 10 + consecutive * 6
                let isBoundary = ci == 0
                    || origChars[ci - 1] == "/"
                    || origChars[ci - 1] == "_"
                    || origChars[ci - 1] == "-"
                    || origChar.isUppercase
                if isBoundary {
                    score += 15
                }
            } else {
                consecutive = 0
            }
        }

        guard qi == qChars.count else { return nil }
        let fileName = (candidate as NSString).lastPathComponent.lowercased()
        if fileName.contains(qLower) {
            score += 40
        }
        score -= origChars.count / 6
        return score
    }
}

struct QuickOpenModalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var cachedResults: [QuickOpenMatchEntry] = []
    @State private var countBox = SwitcherCountBox()
    @State private var eventMonitor: Any?
    @FocusState private var isInputFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(ZedTheme.isDark ? 0.42 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    dismiss()
                }

            VStack(spacing: 0) {
                // Search Input
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.function))

                    TextField(L10n("quickOpen.placeholder"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .focused($isInputFocused)
                        .onSubmit {
                            openSelected()
                        }
                        .onChange(of: query) { _, _ in
                            recomputeFilteredFiles()
                        }

                    Text("ESC")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(nsColor: ZedTheme.background))
                        .cornerRadius(4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider()
                    .overlay(Color(nsColor: ZedTheme.border))

                // Results List
                if cachedResults.isEmpty {
                    VStack(spacing: 6) {
                        Text(L10n("quickOpen.empty"))
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(cachedResults.enumerated()), id: \.offset) { idx, item in
                                    let lang = CodeLanguage.detect(from: item.url)
                                    let isSelected = idx == selectedIndex
                                    Button {
                                        workspace.openFile(url: item.url)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: lang.iconName)
                                                .font(.system(size: 14))
                                                .foregroundColor(Color(nsColor: lang.iconColor))
                                                .frame(width: 16)

                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(item.url.lastPathComponent)
                                                    .font(.system(size: 13, weight: .medium))
                                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                                Text(item.relativePath)
                                                    .font(.system(size: 11))
                                                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }

                                            Spacer()

                                            if isSelected {
                                                Text("↵")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(isSelected ? Color(nsColor: ZedTheme.selectionBackground) : Color.clear)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 340)
                        .onChange(of: selectedIndex) { _, newIdx in
                            proxy.scrollTo(newIdx, anchor: .center)
                        }
                    }
                }
            }
            .frame(width: 580)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: ZedTheme.border), lineWidth: 1)
            )
            .shadow(color: .black.opacity(ZedTheme.isDark ? 0.55 : 0.2), radius: 28, y: 12)
            .padding(.top, 70)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            query = ""
            selectedIndex = 0
            recomputeFilteredFiles()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                isInputFocused = true
            }
            installKeyMonitor()
        }
        .onChange(of: workspace.allWorkspaceFiles) { _, _ in
            recomputeFilteredFiles()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    private func recomputeFilteredFiles() {
        let computed = QuickOpenMatcher.filter(
            indexedWorkspaceFiles: workspace.hasWorkspaceOpen ? workspace.quickOpenIndexedWorkspaceFiles() : [],
            recentFiles: workspace.recentFiles,
            hasWorkspaceOpen: workspace.hasWorkspaceOpen,
            query: query,
            rootPath: workspace.rootURL.path,
            limit: 40
        )
        cachedResults = computed
        countBox.count = computed.count
        selectedIndex = 0
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        let box = countBox
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Respect IME composition and only capture events targeting this workspace's key window.
            guard let hostWindow = workspace.hostWindow,
                  event.window === hostWindow,
                  hostWindow.isKeyWindow,
                  !SwitcherKeyboardSupport.hasActiveMarkedText() else {
                return event
            }
            switch Int(event.keyCode) {
            case 53: // Escape
                dismiss()
                return nil
            case 125: // Down Arrow
                let count = box.count
                if count > 0 {
                    selectedIndex = min(selectedIndex + 1, count - 1)
                }
                return nil
            case 126: // Up Arrow
                if box.count > 0 {
                    selectedIndex = max(selectedIndex - 1, 0)
                }
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func openSelected() {
        guard !cachedResults.isEmpty else { return }
        let idx = min(max(0, selectedIndex), cachedResults.count - 1)
        workspace.openFile(url: cachedResults[idx].url)
        dismiss()
    }

    private func dismiss() {
        workspace.dismissOverlay()
    }

    /// Unicode-safe fuzzy file matcher operating strictly on original character indices
    /// (never mixes indices from `candidate` and `candidate.lowercased()`).
    nonisolated static func fuzzyScore(query: String, candidate: String) -> Int? {
        QuickOpenMatcher.fuzzyScore(query: query, candidate: candidate)
    }
}
