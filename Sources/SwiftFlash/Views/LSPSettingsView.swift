import AppKit
import SwiftUI

struct LSPSettingsView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var lspManager = LSPManager.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var copiedServerID: String?

    private var matchedServerIDForActiveTab: String? {
        guard let tab = workspace.focusedTab else { return nil }
        return lspManager.serverDefinition(for: tab.language, url: tab.url)?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n("settings.lsp.storageHintFormat", LSPStorage.rootDirectory.path))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button {
                    lspManager.refreshStatuses()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(L10n("settings.lsp.rescan"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(Color(nsColor: SettingsPalette.dropdownFill)))
                    .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if let err = lspManager.lastErrorMessage {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: ZedTheme.background))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: ZedTheme.attribute).opacity(0.55), lineWidth: 1)
                    )
            }

            ForEach(lspManager.allConfiguredServerDefinitions()) { def in
                serverRow(def)
            }
        }
        .onAppear {
            lspManager.refreshStatuses()
        }
    }

    private func serverRow(_ def: LSPServerDefinition) -> some View {
        let status = lspManager.status(for: def.id)
        let runtime = lspManager.runtimeState(forServerID: def.id, workspaceRoot: workspace.rootURL)
        let isEnabled = lspManager.isServerEnabled(id: def.id, workspaceRoot: workspace.rootURL)
        let isMatched = matchedServerIDForActiveTab == def.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(def.displayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))

                        Text(def.languageSummary)
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color(nsColor: ZedTheme.sidebarBackground))
                            .cornerRadius(4)

                        if isMatched {
                            Text(L10n("settings.lsp.currentFile"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.function))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color(nsColor: ZedTheme.function).opacity(0.14))
                                .cornerRadius(4)
                        }

                        runtimeBadge(runtime: runtime, installStatus: status)
                    }

                    statusSubtitle(status: status, runtime: runtime, def: def)
                }

                Spacer()

                actionControls(status: status, runtime: runtime, isEnabled: isEnabled, def: def)
            }

            if status.isReady {
                HStack(spacing: 8) {
                    if isEnabled {
                        if runtime.isReady {
                            compactButton(title: L10n("settings.lsp.stop"), icon: "stop.circle") {
                                lspManager.stopServer(id: def.id, workspaceRoot: workspace.rootURL)
                            }
                            compactButton(title: L10n("settings.lsp.restart"), icon: "arrow.triangle.2.circlepath") {
                                Task { await lspManager.restartServer(id: def.id, workspaceRoot: workspace.rootURL) }
                            }
                        } else {
                            compactButton(title: L10n("settings.lsp.start"), icon: "play.circle") {
                                Task { await lspManager.startServer(id: def.id, workspaceRoot: workspace.rootURL) }
                            }
                        }
                        compactButton(title: L10n("settings.lsp.disable"), icon: "pause.circle") {
                            lspManager.setServerEnabled(id: def.id, enabled: false, workspaceRoot: workspace.rootURL)
                        }
                    } else {
                        compactButton(title: L10n("settings.lsp.enable"), icon: "checkmark.circle") {
                            lspManager.setServerEnabled(id: def.id, enabled: true, workspaceRoot: workspace.rootURL)
                        }
                    }

                    Spacer()

                    compactButton(
                        title: copiedServerID == def.id ? L10n("common.copied") : L10n("settings.lsp.copyDiagnostics"),
                        icon: copiedServerID == def.id ? "checkmark" : "doc.on.clipboard"
                    ) {
                        let report = lspManager.sanitizedDiagnosticsReport(for: def.id, workspaceRoot: workspace.rootURL)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copiedServerID = def.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedServerID == def.id {
                                copiedServerID = nil
                            }
                        }
                    }
                }
            }

            if case .installing(let progress) = status {
                VStack(alignment: .leading, spacing: 5) {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(Color(nsColor: ZedTheme.function))
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(Color(nsColor: ZedTheme.function))
                    }

                    HStack(spacing: 8) {
                        Text(progress.message)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        Spacer()
                        if let detail = progress.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: SettingsPalette.card))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color(nsColor: isMatched ? SettingsPalette.accent.withAlphaComponent(0.65) : SettingsPalette.border),
                    lineWidth: isMatched ? 1.5 : 1
                )
        )
        .shadow(color: Color(nsColor: SettingsPalette.cardShadow), radius: 3, y: 1)
    }

    @ViewBuilder
    private func runtimeBadge(runtime: LSPRuntimeState, installStatus: LSPServerStatus) -> some View {
        let (label, color): (String, NSColor) = {
            switch runtime {
            case .ready:
                return (L10n("settings.lsp.state.ready"), ZedTheme.string)
            case .starting:
                return (installStatus.isReady ? L10n("settings.lsp.state.idle") : L10n("settings.lsp.state.notInstalled"), ZedTheme.typeName)
            case .disabled:
                return (L10n("settings.lsp.state.disabled"), ZedTheme.mutedText)
            case .failed:
                return (L10n("settings.lsp.state.failed"), ZedTheme.attribute)
            case .notInstalled:
                return (L10n("settings.lsp.state.notInstalled"), ZedTheme.mutedText)
            }
        }()
        if runtime != .notInstalled || !installStatus.isReady {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Color(nsColor: color))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color(nsColor: color).opacity(0.14))
                .cornerRadius(4)
        }
    }

    private func compactButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(5)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func statusSubtitle(status: LSPServerStatus, runtime: LSPRuntimeState, def: LSPServerDefinition) -> some View {
        if case .failed(let message) = runtime {
            Text(message)
                .font(.system(size: 10.5))
                .foregroundColor(Color(nsColor: ZedTheme.attribute))
                .lineLimit(2)
        } else {
            switch status {
            case .detected(let path):
                Text("\(L10n("settings.lsp.detected")): \(path)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.string))
                    .lineLimit(1)
                    .truncationMode(.middle)
            case .installed(let path):
                Text("\(L10n("settings.lsp.installed")): \(path)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.function))
                    .lineLimit(1)
                    .truncationMode(.middle)
            case .installing(let progress):
                if let detail = progress.detail, !detail.isEmpty {
                    Text("\(progress.message) • \(detail)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(progress.message)
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                }
            case .failed(let message):
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                    .lineLimit(2)
            case .notInstalled:
                Text("\(L10n("settings.lsp.notInstalled")) • \(def.manualInstallHint)")
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func actionControls(status: LSPServerStatus, runtime: LSPRuntimeState, isEnabled: Bool, def: LSPServerDefinition) -> some View {
        switch status {
        case .installing(let progress):
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
                    .frame(width: 12, height: 12)
                if let fraction = progress.fraction {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                } else {
                    Text(L10n("settings.lsp.installingBadge"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.typeName))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color(nsColor: ZedTheme.sidebarBackground))
            .cornerRadius(5)
        case .installed:
            HStack(spacing: 6) {
                Button {
                    Task { await lspManager.installServer(id: def.id) }
                } label: {
                    Text(L10n("settings.lsp.update"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: ZedTheme.sidebarBackground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)

                Button {
                    lspManager.uninstallServer(id: def.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                        .frame(width: 24, height: 24)
                        .background(Color(nsColor: ZedTheme.sidebarBackground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .help(L10n("settings.lsp.uninstallHelp"))
            }
        case .detected:
            Text(L10n(isEnabled ? "settings.lsp.readyBadge" : "settings.lsp.state.disabled"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(Color(nsColor: isEnabled ? ZedTheme.string : ZedTheme.mutedText))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color(nsColor: isEnabled ? ZedTheme.string : ZedTheme.mutedText).opacity(0.14))
                .cornerRadius(5)
        case .notInstalled, .failed:
            Button {
                Task { await lspManager.installServer(id: def.id) }
            } label: {
                Text(installButtonLabel(for: def))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: SettingsPalette.accentText))
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(Capsule().fill(Color(nsColor: SettingsPalette.selectionFill)))
                    .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.accent.withAlphaComponent(0.32)), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private func installButtonLabel(for def: LSPServerDefinition) -> String {
        if case .systemToolchain = def.installStrategy {
            return L10n("settings.lsp.detectButton")
        }
        return L10n("settings.lsp.installButton")
    }
}
