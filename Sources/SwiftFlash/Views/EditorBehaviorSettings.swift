import SwiftUI

struct EditorBehaviorSettings: View {
    let project: ProjectSettings
    @ObservedObject private var theme = ThemeManager.shared
    @State private var excluded = ThemeManager.shared.editing.excluded

    private func option(_ key: String, _ value: Binding<Bool>, note: String? = nil, override: Bool? = nil) -> some View {
        SettingsRow(L10n(key), subtitle: note) {
            SettingsSwitch(label: L10n(key), isOn: override.map { .constant($0) } ?? value)
                .disabled(override != nil)
        }
    }

    var body: some View {
        SettingsSection(L10n("editing.behavior")) {
            SettingsCard {
                option("editing.wrap", $theme.editing.wrap, override: project.wordWrap)
                SettingsDivider()
                option("editing.guides", $theme.editing.guides)
                SettingsDivider()
                option("editing.pairs", $theme.editing.autoPairs)
                SettingsDivider()
                option("editing.smart", $theme.editing.smartIndent)
                SettingsDivider()
                option("editing.detect", $theme.editing.detectIndent)
                SettingsDivider()
                SettingsRow(L10n("editing.indentation")) {
                    SettingsSegmentedPicker(label: L10n("editing.indentation"), selection: project.useTabs.map { .constant($0) } ?? $theme.editing.useTabs,
                        options: [(false, L10n("editing.spaces")), (true, "Tab")], isCompact: true)
                        .disabled(project.useTabs != nil)
                }
                SettingsDivider()
                SettingsRow(L10n("editing.width")) {
                    if let width = project.tabWidth {
                        Text(String(width))
                    } else {
                        SettingsSegmentedPicker(label: L10n("editing.width"), selection: $theme.editing.width,
                            options: [(2,"2"), (4,"4"), (8,"8")], isCompact: true)
                    }
                }
                SettingsDivider()
                SettingsRow(L10n("editing.ending")) {
                    SettingsSegmentedPicker(label: L10n("editing.ending"), selection: $theme.editing.crlf,
                        options: [(false,"LF"), (true,"CRLF")], isCompact: true)
                }
                SettingsDivider()
                option("editing.trim", $theme.editing.trim, note: L10n("editing.trimNote"), override: project.trimTrailingWhitespace)
                SettingsDivider()
                option("editing.final", $theme.editing.finalNewline, override: project.insertFinalNewline)
                SettingsDivider()
                option("editing.config", $theme.editing.editorConfig, note: L10n("editing.configNote"))
                SettingsDivider()
                option("editor.markdown.syncScroll", $theme.editing.markdownPreviewSyncScroll)
            }
        }
        SettingsSection(L10n("sidebar.explorer.title")) {
            SettingsCard {
                option("tree.follow", $theme.editing.followFile)
                SettingsDivider()
                option("tree.showHidden", $theme.editing.showHidden)
                SettingsDivider()
                option("tree.compactFolders", $theme.editing.compactFolders, note: L10n("tree.compactFoldersNote"))
                SettingsDivider()
                option("tree.previewTabs", $theme.editing.enablePreviewTabs, note: L10n("tree.previewTabsNote"))
                SettingsDivider()
                SettingsRow(L10n("tree.exclude"), subtitle: L10n("tree.excludeNote")) {
                    TextField("*.tmp, dist, logs/**", text: $excluded)
                        .frame(maxWidth: 180)
                        .onSubmit { theme.editing.excluded = excluded }
                        .onDisappear { theme.editing.excluded = excluded }
                    Button(L10n("common.reset")) {
                        excluded = EditingPreferences().excluded
                        theme.editing.excluded = excluded
                    }
                }
            }
        }
    }
}
