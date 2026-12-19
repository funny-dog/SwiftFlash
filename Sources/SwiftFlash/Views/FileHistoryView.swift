import SwiftUI

struct FileHistoryView: View {
    @ObservedObject var workspace: WorkspaceState
    let target: HistoryTarget
    let store: LocalFileHistory
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [LocalFileHistory.Entry]?
    @State private var selection: String?
    @State private var preview: LocalFileHistory.Preview?
    @State private var error: String?
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L10n("history.title"), systemImage: "clock.arrow.circlepath").font(.headline)
                Text(target.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }.padding()
            Divider()
            HStack(spacing: 0) {
                List(entries ?? [], selection: $selection) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.date.formatted(date: .abbreviated, time: .omitted))
                        Text(entry.date.formatted(date: .omitted, time: .standard))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }.padding(.vertical, 3)
                }.frame(width: 174)
                Divider()
                Group {
                    if let error {
                        Text(error).padding()
                    } else if entries?.isEmpty == true {
                        Text(L10n("history.empty")).foregroundStyle(.secondary).padding()
                    } else if let preview, preview.id == selection {
                        if preview.identical {
                            Text(L10n("history.identical")).foregroundStyle(.secondary)
                        } else {
                            changes(preview)
                        }
                    } else if entries != nil && selection == nil {
                        Text(L10n("history.select")).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer()
                Button(L10n("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n("history.restore")) { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(preview == nil || preview?.id != selection || preview?.identical == true || error != nil)
            }.padding()
        }
        .frame(width: 740, height: 460)
        .alert(L10n("history.restore"), isPresented: $confirming) {
            Button(L10n("common.cancel"), role: .cancel) {}
            Button(L10n("history.restore")) {
                guard let preview, preview.id == selection, workspace.restoreHistory(preview.text, to: target)
                else { error = L10n("history.stale"); return }
                dismiss()
            }
        } message: { Text(L10n("history.confirm")) }
        .task {
            do {
                entries = try await store.versions(for: target.url)
                selection = entries?.first?.id
            } catch { self.error = L10n("history.unavailable") }
        }
        .task(id: selection) {
            guard let entry = entries?.first(where: { $0.id == selection }) else { return }
            preview = nil
            error = nil
            do {
                let result = try await store.preview(entry, for: target)
                if !Task.isCancelled { preview = result }
            } catch {
                if !Task.isCancelled { self.error = L10n("history.unavailable") }
            }
        }
    }

    private func changes(_ preview: LocalFileHistory.Preview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n("history.legend")).font(.caption).foregroundStyle(.secondary).padding(10)
            if preview.truncated { Text(L10n("history.truncated")).font(.caption).padding(.horizontal, 10) }
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(preview.lines.indices, id: \.self) { index in
                        let line = preview.lines[index]
                        Text(verbatim: line)
                            .foregroundStyle(line.hasPrefix("+") ? Color(nsColor: ZedTheme.string)
                                : line.hasPrefix("-") ? Color(nsColor: ZedTheme.attribute) : Color(nsColor: ZedTheme.primaryText))
                    }
                }.font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding(10)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: ZedTheme.background))
        }
    }
}
