import SwiftUI

struct GitHistoryView: View {
    @ObservedObject var workspace: WorkspaceState
    let scope: GitHistoryScope
    @ObservedObject private var theme = ThemeManager.shared
    @State private var filter = HistoryFilter.message
    @State private var query = ""
    @State private var offset = 0
    @State private var refresh = 0
    @State private var commits: [HistoryCommit] = []
    @State private var lanes: [HistoryLane] = []
    @State private var graphColumns = 1
    @State private var selection: ClosedRange<Int>?
    @State private var selected: String?
    @State private var head: String?
    @State private var more = false
    @State private var busy = false
    @State private var failure: HistoryFailure?

    private struct Request: Equatable {
        let context: GitHistoryContext
        let filter: HistoryFilter
        let query: String
        let refresh: Int
        let sourceVersion: UInt64?
    }

    private var source: EditorTab? {
        guard case .selection(let path, let id, let version, _) = scope,
              let tab = workspace.openTabs.first(where: { $0.id == id }),
              tab.contentVersion == version, workspace.gitHistoryPath(for: tab) == path else { return nil }
        return tab
    }

    private var request: Request {
        Request(context: workspace.historyContext, filter: filter, query: query, refresh: refresh,
                sourceVersion: source?.contentVersion)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GeometryReader { size in
                if size.size.width >= 840 {
                    HSplitView {
                        list.frame(minWidth: 275, idealWidth: 390)
                        details.frame(minWidth: 320)
                    }
                } else {
                    VSplitView {
                        list.frame(minHeight: 80, idealHeight: size.size.height * 0.43)
                        details.frame(minHeight: 70)
                    }
                }
            }
        }
        .background(Color(nsColor: ZedTheme.background))
        .foregroundStyle(Color(nsColor: ZedTheme.primaryText))
        .font(theme.uiSwiftUIFont(size: theme.uiCompactFontSize))
        .task(id: request) {
            offset = 0
            await load(request, skip: 0)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if scope == .repository {
                Picker("", selection: $filter) {
                    ForEach(HistoryFilter.allCases, id: \.self) { item in
                        Text(L10n("git.timeline." + item.rawValue)).tag(item)
                    }
                }
                .labelsHidden().frame(width: 94)
                TextField(L10n(filter == .path ? "git.timeline.pathHint" : "git.timeline.search"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onExitCommand { query = "" }
            } else {
                Text(scopeLabel).lineLimit(1).truncationMode(.middle).help(scopeLabel)
                Spacer()
                Button { workspace.openGitHistory() } label: { Image(systemName: "clock.arrow.circlepath") }
                    .help(L10n("git.timeline.open"))
            }
            if busy { ProgressView().controlSize(.small) }
            Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                .help(L10n("git.timeline.refresh"))
        }
        .buttonStyle(.plain).padding(9)
    }

    private var scopeLabel: String {
        switch scope {
        case .repository: return L10n("git.timeline.title")
        case .selection(let path, _, _, _):
            guard let selection else { return path }
            return path + " · " + L10n("git.timeline.lines", selection.lowerBound, selection.upperBound)
        case .file(let path): return path
        case .commit(let id): return String(id.prefix(12))
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            if let failure {
                Text(L10n(failure.key)).foregroundStyle(Color(nsColor: ZedTheme.secondaryText)).padding(8)
                if case .selection(let path, _, _, _) = scope {
                    Button(L10n("git.timeline.file")) { workspace.openGitHistory(.file(path)) }
                        .padding(.bottom, 8)
                }
            } else if !busy && commits.isEmpty {
                Text(L10n("git.timeline.noResults")).padding()
            }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(commits.indices, id: \.self) { i in
                            let commit = commits[i]
                            Button { selected = commit.id } label: {
                                row(commit, lane: lanes[i])
                            }
                            .buttonStyle(.plain)
                            .id(commit.id)
                            .contextMenu {
                                Button(L10n("git.history.copyHash")) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(commit.id, forType: .string)
                                }
                                Button(L10n("git.timeline.fullDiff")) {
                                    workspace.openGitCommitDiffInEditor(commitHash: commit.id, shortHash: commit.shortID)
                                }
                            }
                        }
                        if more && failure == nil {
                            if commits.count < GitHistoryService.maxCommits {
                                Button(L10n("git.history.loadMore")) { offset = commits.count }
                                    .disabled(busy).padding(8)
                            } else {
                                Text(L10n("git.timeline.narrow")).padding(8)
                            }
                        }
                    }
                }
                .onChange(of: commits.first?.id) { _, id in
                    if let id { reader.scrollTo(id, anchor: .top) }
                }
            }
        }
        .task(id: offset) {
            if offset > 0 && offset == commits.count && more { await load(request, skip: offset) }
        }
    }

    private func row(_ commit: HistoryCommit, lane: HistoryLane) -> some View {
        HStack(spacing: 7) {
            HistoryGraphRow(lane: lane, columns: graphColumns)
                .frame(width: CGFloat(min(8, graphColumns)) * 12 + 4)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if !commit.refs.isEmpty {
                        Text(commit.refs).foregroundStyle(Color(nsColor: ZedTheme.function))
                            .fontWeight(.semibold).lineLimit(1).frame(maxWidth: 126, alignment: .leading)
                    }
                    Text(commit.subject).lineLimit(1).layoutPriority(1)
                }
                HStack(spacing: 7) {
                    Text(commit.shortID).monospaced()
                    Text(commit.author).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(commit.date, style: .date).lineLimit(1)
                }
                .font(theme.uiSwiftUIFont(size: theme.uiMetaFontSize))
                .foregroundStyle(Color(nsColor: ZedTheme.secondaryText))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9).frame(height: 50)
        .background(selected == commit.id ? Color(nsColor: ZedTheme.function).opacity(0.13) : .clear)
        .contentShape(Rectangle())
        .help([commit.subject, commit.refs, commit.id].filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    @ViewBuilder private var details: some View {
        if let selected, let commit = commits.first(where: { $0.id == selected }),
           let repo = workspace.verifiedGitRepoTopLevel() {
            GitHistoryDetails(workspace: workspace, commit: commit, service: GitHistoryService(repo: repo),
                              preferredFile: preferredFile)
                .id(commit.id)
        } else {
            Color.clear
        }
    }

    private var preferredFile: String? {
        switch scope {
        case .selection(let path, _, _, _), .file(let path): return path
        default: return filter == .path ? query : nil
        }
    }

    private func load(_ key: Request, skip: Int) async {
        if skip == 0 {
            selected = nil
            commits = []
            lanes = []
            head = nil
            selection = nil
            more = false
        }
        failure = nil
        busy = true
        defer { if !Task.isCancelled && key == request { busy = false } }
        do {
            guard let repo = key.context.repo else { throw HistoryFailure.unavailable }
            if skip == 0 && !key.query.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let page = try await GitHistoryService(repo: repo).page(scope: scope, text: source?.content,
                filter: key.filter, query: key.query, skip: skip, expectedHead: head)
            guard !Task.isCancelled, key == request, commits.count == skip else { return }
            var known = Set(commits.map(\.id))
            let next = page.commits.filter { known.insert($0.id).inserted }
            guard next.count == page.commits.count else { throw HistoryFailure.stale }
            head = page.head
            selection = page.selection
            commits += next
            lanes = HistoryLane.build(commits, filtered: scope != .repository || !key.query.isEmpty)
            graphColumns = lanes.reduce(1) { width, lane in
                let outgoing = (lane.outgoing.map(\.to).max() ?? 0) + 1
                return max(width, lane.incoming, lane.column + 1, outgoing)
            }
            more = page.hasMore
            if selected == nil { selected = commits.first?.id }
        } catch {
            guard !Task.isCancelled, key == request else { return }
            failure = error as? HistoryFailure ?? .failed
        }
    }
}

private struct HistoryGraphRow: View {
    let lane: HistoryLane
    let columns: Int

    var body: some View {
        Canvas { context, size in
            let colors: [Color] = [Color(nsColor: ZedTheme.function), .orange, .teal, .purple, .pink]
            let step = (size.width - 16) / CGFloat(max(1, columns - 1))
            func point(_ index: Int, _ y: CGFloat) -> CGPoint { CGPoint(x: CGFloat(index) * step + 8, y: y) }
            let middle = size.height / 2
            for index in 0..<lane.incoming {
                var path = Path()
                path.move(to: point(index, 0))
                path.addLine(to: point(index, middle))
                context.stroke(path, with: .color(colors[index % colors.count]), lineWidth: 1.5)
            }
            for edge in lane.outgoing {
                var path = Path()
                path.move(to: point(edge.from, middle))
                path.addCurve(to: point(edge.to, size.height),
                              control1: point(edge.from, middle + 12), control2: point(edge.to, middle + 12))
                context.stroke(path, with: .color(colors[edge.to % colors.count]), lineWidth: 1.5)
            }
            let center = point(lane.column, middle)
            context.fill(Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)),
                         with: .color(colors[lane.column % colors.count]))
        }.clipped()
    }
}

private struct GitHistoryDetails: View {
    @ObservedObject var workspace: WorkspaceState
    let commit: HistoryCommit
    let service: GitHistoryService
    let preferredFile: String?
    @State private var paths: [String] = []
    @State private var path: String?
    @State private var document: GitParsedDiffDocument?
    @State private var failure: HistoryFailure?
    @State private var link = DiffScrollLink()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                Text(commit.subject).fontWeight(.semibold).lineLimit(2).textSelection(.enabled)
                Text("\(commit.shortID) · \(commit.author) · \(commit.date.formatted())")
                    .foregroundStyle(Color(nsColor: ZedTheme.secondaryText)).lineLimit(1)
                HStack {
                    if let path {
                        Menu {
                            ForEach(paths, id: \.self) { item in
                                Button(item) { self.path = item }
                            }
                        } label: {
                            Text("\(paths.count) · \(path)").lineLimit(1).truncationMode(.middle)
                        }
                        .help(path)
                    }
                    Spacer(minLength: 0)
                    Button(L10n("git.timeline.fullDiff")) {
                        workspace.openGitCommitDiffInEditor(commitHash: commit.id, shortHash: commit.shortID)
                    }
                }
            }.padding(.horizontal, 10).padding(.top, 8)
            Divider()
            if let failure {
                Text(L10n(failure.key)).padding()
            } else if let document {
                if document.hasBinaryFiles {
                    Text(L10n("git.timeline.binary")).padding()
                } else {
                    if document.isTruncatedForPerformance { Text(L10n("git.timeline.limit")) }
                    HStack(spacing: 0) {
                        column(document, left: true)
                        Divider()
                        column(document, left: false)
                    }.id(path)
                }
            } else {
                ProgressView().controlSize(.small).padding()
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            do {
                let files = try await service.files(commit.id)
                try Task.checkCancellation()
                guard !files.isEmpty else { throw HistoryFailure.empty }
                paths = files
                path = preferredFile.flatMap { files.contains($0) ? $0 : nil } ?? files.first
            } catch {
                if !Task.isCancelled { failure = error as? HistoryFailure ?? .failed }
            }
        }
        .task(id: path) {
            guard let file = path else { return }
            failure = nil
            document = nil
            do {
                let result = try await service.diff(commit.id, path: file)
                guard !Task.isCancelled, file == path else { return }
                document = result
            } catch {
                if !Task.isCancelled { failure = error as? HistoryFailure ?? .failed }
            }
        }
    }

    private func column(_ doc: GitParsedDiffDocument, left: Bool) -> some View {
        let theme = ThemeManager.shared
        let font = theme.editorFont(size: theme.editorFontSize)
        // The file selector above already shows the path, even for a renamed or deleted file.
        let rows = doc.rows.drop(while: { $0.oldKind == .header && $0.oldText.hasPrefix("diff --git ") })
        return DiffColumn(rows: Array(rows), left: left, font: Font(font),
                   rowHeight: theme.computedLineHeight(for: font), link: link) { _ in
            workspace.openGitCommitDiffInEditor(commitHash: commit.id, shortHash: commit.shortID, filePath: path)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }
}
