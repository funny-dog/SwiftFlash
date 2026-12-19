import SwiftUI

struct EditorBehaviorSettings: View {
    @ObservedObject private var theme = ThemeManager.shared
    @State private var excluded = ThemeManager.shared.editing.excluded

    private func option(_ key: String, _ value: Binding<Bool>, note: String? = nil) -> some View {
        SettingsRow(L10n(key), subtitle: note) { SettingsSwitch(label: L10n(key), isOn: value) }
    }

    var body: some View {
        SettingsSection(L10n("editing.behavior")) {
            SettingsCard {
                option("editing.wrap", $theme.editing.wrap)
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
                    SettingsSegmentedPicker(label: L10n("editing.indentation"), selection: $theme.editing.useTabs,
                        options: [(false, L10n("editing.spaces")), (true, "Tab")], isCompact: true)
                }
                SettingsDivider()
                SettingsRow(L10n("editing.width")) {
                    SettingsSegmentedPicker(label: L10n("editing.width"), selection: $theme.editing.width,
                        options: [(2,"2"), (4,"4"), (8,"8")], isCompact: true)
                }
                SettingsDivider()
                SettingsRow(L10n("editing.ending")) {
                    SettingsSegmentedPicker(label: L10n("editing.ending"), selection: $theme.editing.crlf,
                        options: [(false,"LF"), (true,"CRLF")], isCompact: true)
                }
                SettingsDivider()
                option("editing.trim", $theme.editing.trim, note: L10n("editing.trimNote"))
                SettingsDivider()
                option("editing.final", $theme.editing.finalNewline)
                SettingsDivider()
                option("editing.config", $theme.editing.editorConfig, note: L10n("editing.configNote"))
            }
        }
        SettingsSection(L10n("sidebar.explorer.title")) {
            SettingsCard {
                option("tree.follow", $theme.editing.followFile)
                SettingsDivider()
                option("tree.showHidden", $theme.editing.showHidden)
                SettingsDivider()
                SettingsRow(L10n("tree.exclude"), subtitle: L10n("tree.excludeNote")) {
                    TextField("*.tmp, dist, logs/**", text: $excluded)
                        .frame(maxWidth: 180)
                        .onSubmit { theme.editing.excluded = excluded }
                        .onDisappear { theme.editing.excluded = excluded }
                    Button(L10n("common.reset")) {
                        excluded = ""
                        theme.editing.excluded = ""
                        theme.editing.showHidden = true
                    }
                }
            }
        }
    }
}
