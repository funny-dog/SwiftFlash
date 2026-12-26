import AppKit
import SwiftUI

// MARK: - Settings Visual Tokens (Derived Dynamically from Active Theme)

@MainActor
enum SettingsPalette {
    static var sidebar: NSColor { ZedTheme.sidebarBackground }

    static var canvas: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.background
        }
        // Softly recess pure-white editor themes so elevated white cards stay crisp.
        let bg = ZedTheme.background.usingColorSpace(.sRGB) ?? ZedTheme.background
        let lum = 0.2126 * bg.redComponent + 0.7152 * bg.greenComponent + 0.0722 * bg.blueComponent
        if lum > 0.99 {
            return ZedTheme.background.blended(withFraction: 0.45, of: ZedTheme.sidebarBackground) ?? ZedTheme.background
        }
        return ZedTheme.background
    }

    static var card: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.activeTabBackground
        }
        let bg = ZedTheme.background.usingColorSpace(.sRGB) ?? ZedTheme.background
        let active = ZedTheme.activeTabBackground.usingColorSpace(.sRGB) ?? ZedTheme.activeTabBackground
        let activeLum = 0.2126 * active.redComponent + 0.7152 * active.greenComponent + 0.0722 * active.blueComponent
        let bgLum = 0.2126 * bg.redComponent + 0.7152 * bg.greenComponent + 0.0722 * bg.blueComponent
        if activeLum > bgLum + 0.008 {
            return ZedTheme.activeTabBackground
        }
        return ZedTheme.background.blended(withFraction: 0.65, of: .white) ?? .white
    }

    static var border: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.085)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.095)
    }

    static var hover: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.06)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.05)
    }

    static var field: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.055)
        }
        return .white
    }

    static var fieldBorder: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.14)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.16)
    }

    static var segmentedTrack: NSColor {
        if ZedTheme.isDark {
            return NSColor.black.withAlphaComponent(0.26)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.055)
    }

    static var segmentedTrackBorder: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.09)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.09)
    }

    static var segmentedThumb: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.15)
        }
        return .white
    }

    static var segmentedThumbBorder: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.16)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.10)
    }

    static var switchOffTrack: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.22)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.18)
    }

    static var switchOffKnob: NSColor {
        if ZedTheme.isDark {
            return ZedTheme.primaryText.withAlphaComponent(0.90)
        }
        return .white
    }

    static var dropdownFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.075)
        }
        return card
    }

    static var dropdownHoverFill: NSColor {
        if ZedTheme.isDark {
            return NSColor.white.withAlphaComponent(0.115)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.045)
    }

    static var cardShadow: NSColor {
        if ZedTheme.isDark {
            return NSColor.black.withAlphaComponent(0.24)
        }
        return ZedTheme.primaryText.withAlphaComponent(0.045)
    }

    static var accent: NSColor { ZedTheme.cursor }
    static var accentText: NSColor { ZedTheme.pillText }

    static var selectionFill: NSColor {
        accent.withAlphaComponent(ZedTheme.isDark ? 0.17 : 0.12)
    }

    static var onAccent: NSColor {
        let c = accent.usingColorSpace(.sRGB) ?? accent
        let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        return lum > 0.62 ? NSColor(hex: 0x1A1816) : .white
    }
}

// MARK: - Reusable Settings Layout & Control Primitives

struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                }
                .padding(.trailing, 34)

                content
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

struct SettingsSection<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder let content: Content

    init(_ title: String, trailing: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.trailing = trailing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.leading, 4)
                Spacer(minLength: 8)
                if let trailing {
                    trailing
                }
            }
            content
        }
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: SettingsPalette.card))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
        )
        .shadow(color: Color(nsColor: SettingsPalette.cardShadow), radius: 3, y: 1)
    }
}

struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: SettingsPalette.border))
            .frame(height: 1)
    }
}

struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let trailing: Trailing

    init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
    }
}

struct SettingsSwitch: View {
    let label: String
    @Binding var isOn: Bool
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activeHover = isHovering && isEnabled
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.15)) {
                    isOn.toggle()
                }
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(Color(nsColor: isOn ? SettingsPalette.accent : SettingsPalette.switchOffTrack))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                activeHover ? Color(nsColor: SettingsPalette.accentText).opacity(0.45) : Color.clear,
                                lineWidth: 1
                            )
                    )
                Circle()
                    .fill(Color(nsColor: isOn ? SettingsPalette.onAccent : SettingsPalette.switchOffKnob))
                    .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                    .padding(2)
            }
            .frame(width: 38, height: 22)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityRepresentation {
            Toggle(label, isOn: $isOn)
        }
    }
}

struct SettingsSegmentedPicker<Selection: Hashable>: View {
    let label: String
    @Binding var selection: Selection
    let options: [(value: Selection, title: String)]
    var isCompact: Bool = false

    @State private var hovered: Selection?
    @Namespace private var thumbNamespace
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = selection == option.value
                let isHovered = hovered == option.value
                Button {
                    if reduceMotion {
                        selection = option.value
                    } else {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selection = option.value
                        }
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: isCompact ? 11.5 : 12, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(Color(nsColor: isSelected ? SettingsPalette.accentText : (isHovered ? ZedTheme.primaryText.withAlphaComponent(0.9) : ZedTheme.mutedText)))
                        .lineLimit(1)
                        .padding(.horizontal, isCompact ? 9 : 11)
                        .padding(.vertical, isCompact ? 4 : 5)
                        .background {
                            if isSelected {
                                selectedThumb
                            } else if isHovered {
                                Capsule().fill(Color(nsColor: SettingsPalette.hover))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hovered = option.value
                    } else if hovered == option.value {
                        hovered = nil
                    }
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(isCompact ? 2.5 : 3)
        .background(Capsule().fill(Color(nsColor: SettingsPalette.segmentedTrack)))
        .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.segmentedTrackBorder), lineWidth: 1))
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(label))
    }

    @ViewBuilder
    private var selectedThumb: some View {
        let base = Capsule()
            .fill(Color(nsColor: SettingsPalette.segmentedThumb))
            .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.segmentedThumbBorder), lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
        if reduceMotion {
            base
        } else {
            base.matchedGeometryEffect(id: "settings-thumb", in: thumbNamespace)
        }
    }
}

struct SettingsCapsulePicker<Selection: Hashable, Content: View>: View {
    let label: String
    let title: String
    var leadingIcon: String? = nil
    var isLoading: Bool = false
    var minWidth: CGFloat = 156
    @Binding var selection: Selection
    @ViewBuilder let content: Content

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activeHover = isHovering && isEnabled
        Menu {
            Picker(label, selection: $selection) {
                content
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 7) {
                if let leadingIcon {
                    Image(systemName: leadingIcon)
                        .font(.system(size: ThemeManager.iconSize(forFontSize: 12, ratio: 1.15, minimum: 13)))
                        .foregroundColor(Color(nsColor: SettingsPalette.accentText))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)
                Spacer(minLength: 6)
                ZStack {
                    Circle()
                        .fill(Color(nsColor: activeHover ? SettingsPalette.selectionFill : SettingsPalette.segmentedTrack))
                        .frame(width: 18, height: 18)
                    if isLoading {
                        ProgressView()
                            .scaleEffect(0.38)
                            .frame(width: 10, height: 10)
                    } else {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Color(nsColor: activeHover ? SettingsPalette.accentText : ZedTheme.mutedText))
                    }
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 5)
            .frame(minWidth: minWidth, idealWidth: 200, maxWidth: 230, minHeight: 28, maxHeight: 28)
            .background(Capsule().fill(Color(nsColor: activeHover ? SettingsPalette.dropdownHoverFill : SettingsPalette.dropdownFill)))
            .overlay(
                Capsule().strokeBorder(
                    activeHover ? Color(nsColor: SettingsPalette.accentText).opacity(0.42) : Color(nsColor: SettingsPalette.fieldBorder),
                    lineWidth: 1
                )
            )
            .shadow(color: .black.opacity(0.05), radius: 2, y: 1)
            .contentShape(Capsule())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: true)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
        .accessibilityLabel(Text(label))
    }
}

private struct SettingsSmallActionButton: View {
    let title: String?
    let systemImage: String?
    var tint: NSColor? = nil
    var isPrimary: Bool = false
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: ThemeManager.iconSize(forFontSize: 11.5, ratio: 1.15, minimum: 12), weight: .semibold))
                }
                if let title {
                    Text(title)
                        .font(.system(size: 11.5, weight: isPrimary ? .semibold : .medium))
                }
            }
            .foregroundColor(Color(nsColor: isPrimary ? SettingsPalette.accentText : (tint ?? (isHovering ? ZedTheme.primaryText : ZedTheme.secondaryText))))
            .padding(.horizontal, title == nil ? 7 : 10)
            .frame(height: 26)
            .background(
                Capsule().fill(
                    Color(nsColor: isPrimary
                          ? SettingsPalette.selectionFill
                          : (isHovering ? SettingsPalette.dropdownHoverFill : SettingsPalette.dropdownFill))
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    Color(nsColor: isPrimary ? SettingsPalette.accent.withAlphaComponent(0.32) : SettingsPalette.fieldBorder),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .opacity(isEnabled ? 1 : 0.45)
    }
}

private struct SettingsSidebarItem: View {
    let section: WorkspaceState.SettingsSection
    let title: String
    let icon: String
    let isSelected: Bool
    var showBadgeDot: Bool = false
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: ThemeManager.iconSize(forFontSize: 13, ratio: 1.15, minimum: 14)))
                    .frame(width: 20)
                    .foregroundColor(Color(nsColor: isSelected ? SettingsPalette.accentText : ZedTheme.mutedText))
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(Color(nsColor: isSelected ? ZedTheme.primaryText : ZedTheme.secondaryText))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if showBadgeDot {
                    Circle()
                        .fill(Color(nsColor: ZedTheme.function))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: isSelected ? SettingsPalette.selectionFill : (isHovering ? SettingsPalette.hover : .clear)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color(nsColor: SettingsPalette.accent).opacity(0.20) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Main Settings Modal (Sidebar + Card Pages)

struct ThemeAndFontSettingsModalView: View {
    @ObservedObject var workspace: WorkspaceState
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var localizationManager = LocalizationManager.shared
    @ObservedObject private var commitSettings = CommitMessageSettingsStore.shared
    @ObservedObject private var aiAssistant = AIAssistantSettings.shared
    @ObservedObject private var autoUpdater = AutoUpdateManager.shared
    @State private var escapeMonitor: Any?
    @State private var pendingInstallEntry: RemotePluginEntry?
    @State private var isCloseHovered = false
    @State private var apiKeyDraft = ""
    @State private var apiKeySaveFeedback: String? = nil

    private var activeLineHeightPreset: EditorLineHeightPreset? {
        EditorLineHeightPreset.matching(multiplier: themeManager.lineHeightMultiplier)
    }

    private func lineHeightPresetTitle(_ preset: EditorLineHeightPreset) -> String {
        switch preset {
        case .standard: return L10n("settings.lineHeight.standard")
        case .comfortable: return L10n("settings.lineHeight.comfortable")
        case .relaxed: return L10n("settings.lineHeight.relaxed")
        }
    }

    private func fontWeightTitle(_ weight: EditorFontWeight) -> String {
        switch weight {
        case .light: return L10n("settings.fontWeight.light")
        case .regular: return L10n("settings.fontWeight.regular")
        case .medium: return L10n("settings.fontWeight.medium")
        }
    }

    private struct SidebarGroup: Identifiable {
        let id: String
        let titleKey: String
        let sections: [WorkspaceState.SettingsSection]
    }

    private let sidebarGroups: [SidebarGroup] = [
        SidebarGroup(id: "general", titleKey: "settings.group.general", sections: [.appearance, .editor, .typography, .shortcuts, .updates]),
        SidebarGroup(id: "intelligence", titleKey: "settings.group.intelligence", sections: [.commitAI, .languageServers])
    ]

    private var appVersion: String {
        autoUpdater.currentVersionString
    }

    private var appBuild: String {
        autoUpdater.currentBuildString
    }

    private func navTitle(for section: WorkspaceState.SettingsSection) -> String {
        switch section {
        case .appearance: return L10n("settings.nav.appearance")
        case .shortcuts: return L10n("keys.title")
        case .editor: return L10n("settings.nav.editor")
        case .typography: return L10n("settings.nav.typography")
        case .updates: return L10n("settings.nav.updates")
        case .commitAI: return L10n("settings.nav.commitAI")
        case .languageServers: return L10n("settings.nav.languageServers")
        }
    }

    private func navIcon(for section: WorkspaceState.SettingsSection) -> String {
        switch section {
        case .appearance: return "paintbrush"
        case .shortcuts: return "keyboard"
        case .editor: return "slider.horizontal.3"
        case .typography: return "textformat.size"
        case .updates: return "arrow.triangle.2.circlepath"
        case .commitAI: return "sparkles"
        case .languageServers: return "server.rack"
        }
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        HStack(spacing: 0) {
            settingsSidebar

            Rectangle()
                .fill(Color(nsColor: SettingsPalette.border))
                .frame(width: 1)

            ZStack(alignment: .topTrailing) {
                pageContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: SettingsPalette.canvas))

                Button {
                    workspace.dismissOverlay()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: ThemeManager.iconSize(forFontSize: 13, ratio: 1.08, minimum: 13), weight: .semibold))
                        .foregroundColor(Color(nsColor: isCloseHovered ? ZedTheme.primaryText : ZedTheme.mutedText))
                        .frame(width: 28, height: 28)
                        .background(
                            Circle().fill(Color(nsColor: isCloseHovered ? SettingsPalette.hover : SettingsPalette.dropdownFill))
                        )
                        .overlay(
                            Circle().strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .onHover { isCloseHovered = $0 }
                .help(L10n("settings.closeHint"))
                .padding(.top, 16)
                .padding(.trailing, 18)
            }
        }
        .background(Color(nsColor: SettingsPalette.canvas))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
        )
        .shadow(color: .black.opacity(ZedTheme.isDark ? 0.52 : 0.22), radius: 30, y: 14)
        .onAppear {
            commitSettings.reloadZedConfig()
            if pluginManager.remotePlugins.isEmpty && !pluginManager.isFetchingRegistry {
                Task {
                    await pluginManager.fetchRemoteRegistry()
                }
            }
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard let hostWindow = workspace.hostWindow,
                      event.window === hostWindow,
                      hostWindow.isKeyWindow,
                      !SwitcherKeyboardSupport.hasActiveMarkedText() else {
                    return event
                }
                if ShortcutStore.shared.capture(event, in: hostWindow) { return nil }
                if Int(event.keyCode) == 53 {
                    workspace.dismissOverlay()
                    return nil
                }
                return event
            }
        }
        .onDisappear {
            ShortcutStore.shared.cancelRecording()
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }
        }
    }

    // MARK: - Sidebar

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "SwiftFlash")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    Text(L10n("settings.title"))
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
            }
            .padding(.top, 20)
            .padding(.horizontal, 16)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sidebarGroups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n(group.titleKey))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText).opacity(0.85))
                                .padding(.horizontal, 10)
                                .padding(.bottom, 4)

                            ForEach(group.sections, id: \.self) { section in
                                SettingsSidebarItem(
                                    section: section,
                                    title: navTitle(for: section),
                                    icon: navIcon(for: section),
                                    isSelected: workspace.preferredSettingsSection == section,
                                    showBadgeDot: section == .updates && autoUpdater.readyRelease != nil
                                ) {
                                    workspace.preferredSettingsSection = section
                                }
                            }
                        }
                    }
                }
                .padding(.top, 22)
                .padding(.horizontal, 10)
            }

            Spacer(minLength: 0)

            SettingsDivider()
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            HStack {
                Button {
                    workspace.preferredSettingsSection = .updates
                } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: "v\(appVersion)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                        if autoUpdater.readyRelease != nil {
                            Circle()
                                .fill(Color(nsColor: ZedTheme.function))
                                .frame(width: 5.5, height: 5.5)
                        }
                    }
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                Spacer()
                Text(verbatim: "ESC")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: SettingsPalette.segmentedTrack))
                    )
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .frame(width: 204)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: SettingsPalette.sidebar))
    }

    // MARK: - Active Page Router

    @ViewBuilder
    private var pageContent: some View {
        switch workspace.preferredSettingsSection {
        case .appearance:
            appearancePage
        case .shortcuts:
            ShortcutSettingsView()
        case .editor:
            editorPage
        case .typography:
            typographyPage
        case .updates:
            updatesPage
        case .commitAI:
            commitAIPage
        case .languageServers:
            SettingsPage(
                title: L10n("settings.nav.languageServers"),
                subtitle: L10n("settings.page.languageServers.subtitle")
            ) {
                LSPSettingsView(workspace: workspace)
            }
        }
    }

    // MARK: - Page: Updates

    private var updatesPage: some View {
        SettingsPage(
            title: L10n("settings.nav.updates"),
            subtitle: L10n("settings.page.updates.subtitle")
        ) {
            SettingsSection(L10n("settings.section.updates")) {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: autoUpdater.readyRelease != nil ? "arrow.triangle.2.circlepath.circle.fill" : "checkmark.seal")
                                .font(.system(size: 20))
                                .foregroundColor(Color(nsColor: autoUpdater.readyRelease != nil ? ZedTheme.function : ZedTheme.mutedText))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(L10n("update.status.currentVersionFormat", appVersion, appBuild))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                Text(updateStatusSubtitle)
                                    .font(.system(size: 12))
                                    .foregroundColor(Color(nsColor: updateStatusColor))
                            }

                            Spacer(minLength: 8)

                            updatePrimaryActionButton
                        }

                        if case .downloading(_, let progress) = autoUpdater.state {
                            if let progress {
                                ProgressView(value: min(max(progress, 0), 1))
                                    .progressViewStyle(.linear)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                            }
                        }

                        if let release = autoUpdater.readyRelease {
                            SettingsDivider()
                            VStack(alignment: .leading, spacing: 8) {
                                let notes = release.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !notes.isEmpty {
                                    Text(notes)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                        .lineLimit(8)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack {
                                    Spacer()
                                    SettingsSmallActionButton(
                                        title: L10n("update.viewReleaseNotes"),
                                        systemImage: "arrow.up.right.square"
                                    ) {
                                        autoUpdater.openReleaseNotes()
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }

            SettingsSection(L10n("settings.nav.updates")) {
                SettingsCard {
                    SettingsRow(
                        L10n("settings.updates.autoCheck"),
                        subtitle: L10n("settings.updates.autoCheckDesc")
                    ) {
                        SettingsSwitch(
                            label: L10n("settings.updates.autoCheck"),
                            isOn: $autoUpdater.automaticallyCheckForUpdates
                        )
                    }
                }
            }
        }
    }

    private var updateStatusSubtitle: String {
        switch autoUpdater.state {
        case .idle:
            if let checked = autoUpdater.lastCheckedAt {
                return DateFormatter.localizedString(from: checked, dateStyle: .short, timeStyle: .short)
            }
            return L10n("update.status.upToDateFormat", appVersion)
        case .checking:
            return L10n("update.checking")
        case .downloading(let version, let progress):
            if let progress {
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                return L10n("update.downloadingPercentFormat", version, pct)
            }
            return L10n("update.downloadingShortFormat", version)
        case .readyToRestart(let release):
            return L10n("update.status.readyFormat", release.version)
        case .upToDate:
            return L10n("update.status.upToDateFormat", appVersion)
        case .failed(let message):
            return L10n("update.status.failedFormat", message)
        }
    }

    private var updateStatusColor: NSColor {
        switch autoUpdater.state {
        case .readyToRestart:
            return ZedTheme.function
        case .failed:
            return ZedTheme.attribute
        default:
            return ZedTheme.mutedText
        }
    }

    @ViewBuilder
    private var updatePrimaryActionButton: some View {
        switch autoUpdater.state {
        case .readyToRestart:
            SettingsSmallActionButton(
                title: L10n("update.restartToUpdate"),
                systemImage: "arrow.triangle.2.circlepath",
                isPrimary: true
            ) {
                autoUpdater.restartAndApplyUpdate()
            }
        case .checking:
            SettingsSmallActionButton(
                title: L10n("update.checking"),
                systemImage: nil
            ) {}
            .disabled(true)
        case .downloading(let version, _):
            SettingsSmallActionButton(
                title: L10n("update.downloadingShortFormat", version),
                systemImage: nil
            ) {}
            .disabled(true)
        default:
            SettingsSmallActionButton(
                title: L10n("update.checkNow"),
                systemImage: "arrow.triangle.2.circlepath",
                isPrimary: true
            ) {
                Task {
                    await autoUpdater.checkForUpdates(userInitiated: true)
                }
            }
        }
    }

    // MARK: - Page 1: Appearance

    private var appearancePage: some View {
        SettingsPage(
            title: L10n("settings.nav.appearance"),
            subtitle: L10n("settings.page.appearance.subtitle")
        ) {
            languageAndPluginsSection
            windowLayoutSection
            themeSelectionSection
        }
    }

    private var windowLayoutSection: some View {
        SettingsSection(L10n("settings.section.layout")) {
            SettingsCard {
                HStack(spacing: 10) {
                    layoutStyleCard(
                        style: .floatingIslands,
                        title: L10n("settings.layout.floatingIslands"),
                        description: L10n("settings.layout.floatingIslandsDesc")
                    )
                    layoutStyleCard(
                        style: .classic,
                        title: L10n("settings.layout.classic"),
                        description: L10n("settings.layout.classicDesc")
                    )
                    layoutStyleCard(
                        style: .compact,
                        title: L10n("settings.layout.compact"),
                        description: L10n("settings.layout.compactDesc")
                    )
                }
                .padding(12)
            }
        }
    }

    private var themeSelectionSection: some View {
        let uninstalledRemoteThemes = pluginManager.remoteThemePlugins.filter { remote in
            !themeManager.installedPluginThemes.contains(where: { $0.id == remote.id })
        }
        return SettingsSection(L10n("settings.section.theme")) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsRow(
                        L10n("settings.theme.appearanceMode"),
                        subtitle: L10n("settings.theme.appearanceModeDesc")
                    ) {
                        SettingsSegmentedPicker(
                            label: L10n("settings.theme.appearanceMode"),
                            selection: Binding(
                                get: { themeManager.appearanceMode },
                                set: { themeManager.setAppearanceMode($0) }
                            ),
                            options: [
                                (.system, L10n("settings.theme.followSystem")),
                                (.light, L10n("settings.theme.light")),
                                (.dark, L10n("settings.theme.dark"))
                            ],
                            isCompact: true
                        )
                    }

                    SettingsDivider()

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(ThemeFamily.allCases) { family in
                            themeFamilyCard(for: family)
                        }
                        ForEach(themeManager.installedPluginThemes) { pluginTheme in
                            pluginThemeCard(for: pluginTheme)
                        }
                    }

                    if !uninstalledRemoteThemes.isEmpty {
                        SettingsDivider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n("settings.section.communityThemes"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                            ForEach(uninstalledRemoteThemes) { entry in
                                HStack(spacing: 8) {
                                    Text(entry.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                    Spacer()
                                    let isInstalling = pluginManager.installingPluginIDs.contains(entry.id)
                                    SettingsSmallActionButton(
                                        title: isInstalling ? L10n("settings.plugins.downloading") : L10n("settings.lsp.installButton"),
                                        systemImage: isInstalling ? nil : "arrow.down.circle",
                                        isPrimary: true
                                    ) {
                                        Task { _ = await pluginManager.installPlugin(entry) }
                                    }
                                    .disabled(isInstalling)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color(nsColor: SettingsPalette.hover))
                                )
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    // MARK: - Page 2: Editor

    private var editorPage: some View {
        SettingsPage(
            title: L10n("settings.nav.editor"),
            subtitle: L10n("settings.page.editor.subtitle")
        ) {
            EditorBehaviorSettings(project: workspace.projectSettings)
            SettingsSection(L10n("settings.section.saving")) {
                SettingsCard {
                    SettingsRow(
                        L10n("settings.autoSave"),
                        subtitle: L10n("settings.autoSave.desc")
                    ) {
                        SettingsSegmentedPicker(
                            label: L10n("settings.autoSave"),
                            selection: $themeManager.autoSaveMode,
                            options: [
                                (AutoSaveMode.off, L10n("settings.autoSave.off")),
                                (AutoSaveMode.afterDelay, L10n("settings.autoSave.afterDelay")),
                                (AutoSaveMode.onFocusChange, L10n("settings.autoSave.onFocusChange"))
                            ],
                            isCompact: true
                        )
                    }

                    if themeManager.autoSaveMode == .afterDelay {
                        SettingsDivider()
                        SettingsRow(
                            L10n("settings.autoSave.delay"),
                            subtitle: L10n("settings.autoSave.delayDesc")
                        ) {
                            stepperControls(
                                valueText: String(format: "%.1f s", themeManager.autoSaveDelay),
                                onMinus: { themeManager.autoSaveDelay = max(0.5, themeManager.autoSaveDelay - 0.5) },
                                onPlus: { themeManager.autoSaveDelay = min(30.0, themeManager.autoSaveDelay + 0.5) },
                                onReset: { themeManager.autoSaveDelay = 1.0 }
                            )
                        }
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.formatOnSave"),
                        subtitle: L10n("settings.formatOnSave.desc")
                    ) {
                        let override = workspace.projectSettings.formatOnSave
                        SettingsSwitch(label: L10n("settings.formatOnSave"),
                                       isOn: override.map { .constant($0) } ?? $themeManager.formatOnSave)
                            .disabled(override != nil)
                    }
                }
            }

            SettingsSection(L10n("settings.section.display")) {
                SettingsCard {
                    SettingsRow(
                        L10n("settings.showInvisibles"),
                        subtitle: L10n("settings.showInvisibles.desc")
                    ) {
                        SettingsSwitch(label: L10n("settings.showInvisibles"), isOn: $themeManager.showInvisibleCharacters)
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.showBreadcrumbs"),
                        subtitle: L10n("settings.showBreadcrumbs.desc")
                    ) {
                        SettingsSwitch(label: L10n("settings.showBreadcrumbs"), isOn: $themeManager.showBreadcrumbs)
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.showPerformanceStats"),
                        subtitle: L10n("settings.showPerformanceStats.desc")
                    ) {
                        SettingsSwitch(label: L10n("settings.showPerformanceStats"), isOn: $themeManager.showPerformanceStats)
                    }
                }
            }
        }
    }

    // MARK: - Page 3: Typography

    private var typographyPage: some View {
        SettingsPage(
            title: L10n("settings.nav.typography"),
            subtitle: L10n("settings.page.typography.subtitle")
        ) {
            SettingsSection(L10n("settings.section.fontFamily")) {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n("settings.section.fontFamily"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            Spacer()
                            SettingsCapsulePicker(
                                label: L10n("settings.section.fontFamily"),
                                title: themeManager.editorFontFamily,
                                selection: $themeManager.editorFontFamily
                            ) {
                                ForEach(themeManager.availableMonospacedFonts, id: \.self) { family in
                                    Text(family).tag(family)
                                }
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(themeManager.availableMonospacedFonts.prefix(6), id: \.self) { family in
                                    fontChip(title: family, isSelected: themeManager.editorFontFamily == family) {
                                        themeManager.editorFontFamily = family
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    SettingsDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n("settings.section.uiFontFamily"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            Spacer()
                            let uiDisplay = themeManager.uiFontFamily == ThemeManager.systemUIDisplayName
                                ? L10n("settings.font.systemUI")
                                : themeManager.uiFontFamily
                            SettingsCapsulePicker(
                                label: L10n("settings.section.uiFontFamily"),
                                title: uiDisplay,
                                selection: $themeManager.uiFontFamily
                            ) {
                                ForEach(themeManager.availableUIFonts, id: \.self) { family in
                                    Text(family == ThemeManager.systemUIDisplayName ? L10n("settings.font.systemUI") : family)
                                        .tag(family)
                                }
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(themeManager.availableUIFonts.prefix(6), id: \.self) { family in
                                    let label = family == ThemeManager.systemUIDisplayName ? L10n("settings.font.systemUI") : family
                                    fontChip(title: label, isSelected: themeManager.uiFontFamily == family) {
                                        themeManager.uiFontFamily = family
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    SettingsDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n("settings.aiChatFontFamily"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            Spacer()
                            let aiFontDisplay = themeManager.aiChatFontFamily == ThemeManager.systemUIDisplayName
                                ? L10n("settings.font.systemUI")
                                : themeManager.aiChatFontFamily
                            SettingsCapsulePicker(
                                label: L10n("settings.aiChatFontFamily"),
                                title: aiFontDisplay,
                                selection: $themeManager.aiChatFontFamily
                            ) {
                                ForEach(themeManager.availableUIFonts, id: \.self) { family in
                                    Text(family == ThemeManager.systemUIDisplayName ? L10n("settings.font.systemUI") : family)
                                        .tag(family)
                                }
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(themeManager.availableUIFonts.prefix(6), id: \.self) { family in
                                    let label = family == ThemeManager.systemUIDisplayName ? L10n("settings.font.systemUI") : family
                                    fontChip(title: label, isSelected: themeManager.aiChatFontFamily == family) {
                                        themeManager.aiChatFontFamily = family
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            SettingsSection(L10n("settings.section.sizeSpacing")) {
                SettingsCard {
                    SettingsRow(L10n("settings.fontSize")) {
                        stepperControls(
                            valueText: "\(Int(themeManager.editorFontSize)) pt",
                            onMinus: { themeManager.decreaseFontSize() },
                            onPlus: { themeManager.increaseFontSize() },
                            onReset: { themeManager.resetFontSize() }
                        )
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.fontWeight"),
                        subtitle: L10n("settings.fontWeight.desc")
                    ) {
                        SettingsSegmentedPicker(
                            label: L10n("settings.fontWeight"),
                            selection: $themeManager.editorFontWeight,
                            options: EditorFontWeight.allCases.map { ($0, fontWeightTitle($0)) },
                            isCompact: true
                        )
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.fontLigatures"),
                        subtitle: L10n("settings.fontLigatures.desc")
                    ) {
                        SettingsSwitch(
                            label: L10n("settings.fontLigatures"),
                            isOn: $themeManager.enableFontLigatures
                        )
                    }

                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.italicComments"),
                        subtitle: L10n("settings.italicComments.desc")
                    ) {
                        SettingsSwitch(
                            label: L10n("settings.italicComments"),
                            isOn: $themeManager.italicComments
                        )
                    }

                    SettingsDivider()
                    SettingsRow(L10n("settings.terminalFontSize")) {
                        stepperControls(
                            valueText: "\(Int(themeManager.terminalFontSize)) pt",
                            onMinus: { themeManager.decreaseTerminalFontSize() },
                            onPlus: { themeManager.increaseTerminalFontSize() },
                            onReset: { themeManager.resetTerminalFontSize() }
                        )
                    }

                    SettingsDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        let resolvedPx = Int(themeManager.computedLineHeight().rounded())
                        SettingsRow(
                            L10n("settings.lineHeight"),
                            subtitle: L10n("settings.lineHeight.descFormat", String(format: "%.2f", themeManager.lineHeightMultiplier), resolvedPx)
                        ) {
                            stepperControls(
                                valueText: String(format: "%.2fx", themeManager.lineHeightMultiplier),
                                onMinus: { themeManager.decreaseLineHeight() },
                                onPlus: { themeManager.increaseLineHeight() },
                                onReset: { themeManager.resetLineHeight() }
                            )
                        }

                        HStack(spacing: 6) {
                            ForEach(EditorLineHeightPreset.allCases) { preset in
                                let isSelected = activeLineHeightPreset == preset
                                fontChip(
                                    title: "\(lineHeightPresetTitle(preset)) (\(String(format: "%.2f", preset.multiplier)))",
                                    isSelected: isSelected
                                ) {
                                    themeManager.lineHeightMultiplier = preset.multiplier
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    }

                    SettingsDivider()
                    SettingsRow(L10n("settings.uiFontSize")) {
                        stepperControls(
                            valueText: String(format: "%.1f pt", themeManager.uiFontSize),
                            onMinus: { themeManager.uiFontSize = max(11, themeManager.uiFontSize - 0.5) },
                            onPlus: { themeManager.uiFontSize = min(16, themeManager.uiFontSize + 0.5) },
                            onReset: nil
                        )
                    }

                    SettingsDivider()
                    SettingsRow(L10n("settings.aiChatFontSize")) {
                        stepperControls(
                            valueText: "\(Int(themeManager.aiChatFontSize)) pt",
                            onMinus: { themeManager.decreaseAIChatFontSize() },
                            onPlus: { themeManager.increaseAIChatFontSize() },
                            onReset: { themeManager.resetAIChatFontSize() }
                        )
                    }
                }
            }

            SettingsSection(L10n("settings.section.preview")) {
                SettingsCard {
                    let rowHeight = themeManager.computedLineHeight()
                    VStack(alignment: .leading, spacing: 0) {
                        previewCodeRow(lineNumber: 1, isActive: false, rowHeight: rowHeight) {
                            HStack(spacing: 0) {
                                Text("func ").foregroundColor(Color(nsColor: ZedTheme.keyword))
                                Text("renderFrame").foregroundColor(Color(nsColor: ZedTheme.function))
                                Text("(size: ").foregroundColor(Color(nsColor: ZedTheme.plainText))
                                Text("CGFloat").foregroundColor(Color(nsColor: ZedTheme.typeName))
                                Text(") -> ").foregroundColor(Color(nsColor: ZedTheme.operatorColor))
                                Text("Bool").foregroundColor(Color(nsColor: ZedTheme.typeName))
                                Text(" {").foregroundColor(Color(nsColor: ZedTheme.plainText))
                            }
                        }
                        previewCodeRow(lineNumber: 2, isActive: true, rowHeight: rowHeight) {
                            HStack(spacing: 0) {
                                Text("    let ").foregroundColor(Color(nsColor: ZedTheme.keyword))
                                Text("ready = size != ").foregroundColor(Color(nsColor: ZedTheme.plainText))
                                Text("0").foregroundColor(Color(nsColor: ZedTheme.number))
                                RoundedRectangle(cornerRadius: 1, style: .continuous)
                                    .fill(Color(nsColor: ZedTheme.cursor))
                                    .frame(width: 2, height: max(12, rowHeight - 4))
                                    .padding(.leading, 1)
                            }
                        }
                        previewCodeRow(lineNumber: 3, isActive: false, rowHeight: rowHeight) {
                            let commentFont: Font = {
                                if themeManager.italicComments, let italic = themeManager.editorItalicFont() {
                                    return Font(italic)
                                }
                                return Font(themeManager.editorFont)
                            }()
                            Text(L10n("settings.preview.comment"))
                                .font(commentFont)
                                .foregroundColor(Color(nsColor: ZedTheme.comment))
                        }
                        previewCodeRow(lineNumber: 4, isActive: false, rowHeight: rowHeight) {
                            HStack(spacing: 0) {
                                Text("    return ").foregroundColor(Color(nsColor: ZedTheme.keyword))
                                Text("ready ").foregroundColor(Color(nsColor: ZedTheme.plainText))
                                Text("&& ").foregroundColor(Color(nsColor: ZedTheme.operatorColor))
                                Text("\"SwiftFlash\"").foregroundColor(Color(nsColor: ZedTheme.string))
                                Text(".isEmpty == ").foregroundColor(Color(nsColor: ZedTheme.plainText))
                                Text("false").foregroundColor(Color(nsColor: ZedTheme.keyword))
                            }
                        }
                        previewCodeRow(lineNumber: 5, isActive: false, rowHeight: rowHeight) {
                            Text("}")
                                .foregroundColor(Color(nsColor: ZedTheme.plainText))
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: ZedTheme.background))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
                    )
                    .padding(12)
                }
            }
        }
    }

    // MARK: - Page 4: Commit AI

    private var commitAIPage: some View {
        SettingsPage(
            title: L10n("settings.nav.commitAI"),
            subtitle: L10n("settings.page.commitAI.subtitle")
        ) {
            aiFeaturesSection
            commitAISection
        }
    }

    private var aiFeaturesSection: some View {
        SettingsSection(L10n("settings.section.aiFeatures")) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsRow(
                        L10n("settings.aiFeature.commit"),
                        subtitle: L10n("settings.aiFeature.commitHelp")
                    ) {
                        SettingsSwitch(label: L10n("settings.aiFeature.commit"), isOn: $aiAssistant.commitEnabled)
                    }
                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.aiInline.enable"),
                        subtitle: L10n("settings.aiInline.enableHelp")
                    ) {
                        SettingsSwitch(label: L10n("settings.aiInline.enable"), isOn: $aiAssistant.inlineCompletionEnabled)
                    }
                    if aiAssistant.inlineCompletionEnabled {
                        commitAIFieldRow(
                            label: L10n("settings.aiInline.model"),
                            placeholder: L10n("settings.aiInline.modelPlaceholder"),
                            text: $aiAssistant.inlineCompletionModel
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }
                    SettingsDivider()
                    SettingsRow(
                        L10n("settings.aiFeature.chat"),
                        subtitle: L10n("settings.aiFeature.chatHelp")
                    ) {
                        SettingsSwitch(label: L10n("settings.aiFeature.chat"), isOn: $aiAssistant.chatEnabled)
                    }
                    if aiAssistant.chatEnabled {
                        commitAIFieldRow(
                            label: L10n("settings.aiInline.chatModel"),
                            placeholder: L10n("settings.aiInline.modelPlaceholder"),
                            text: $aiAssistant.chatModel
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
    }

    private var commitAISection: some View {
        let resolved = commitSettings.resolvedConfig()
        let activeSource = commitSettings.activeSource
        let isLocalEndpoint = resolved.map {
            CommitMessageGenerator.isLoopbackHost(CommitMessageGenerator.completionsEndpointURL(from: $0.apiURL)?.host)
        } ?? false

        let trailingActions = AnyView(
            HStack(spacing: 6) {
                if activeSource.preset != nil {
                    SettingsSmallActionButton(title: L10n("common.reset"), systemImage: nil) {
                        commitSettings.resetActivePresetToDefault()
                        apiKeyDraft = ""
                        apiKeySaveFeedback = nil
                    }
                } else {
                    SettingsSmallActionButton(title: L10n("settings.commitAI.reloadZed"), systemImage: "arrow.clockwise") {
                        commitSettings.reloadZedConfig()
                    }
                    SettingsSmallActionButton(title: L10n("settings.commitAI.clearOverride"), systemImage: nil) {
                        commitSettings.clearActiveSource()
                        apiKeyDraft = ""
                        apiKeySaveFeedback = nil
                    }
                }
            }
        )

        return VStack(alignment: .leading, spacing: 18) {
            SettingsSection(L10n("settings.section.commitAI"), trailing: trailingActions) {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 12) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(CommitMessageSourceMode.allCases) { mode in
                                    let isSelected = activeSource == mode
                                    let label = mode == .custom ? L10n("settings.commitAI.sourceCustom") : mode.displayName
                                    fontChip(title: label, isSelected: isSelected) {
                                        commitSettings.selectSource(mode)
                                        apiKeyDraft = ""
                                        apiKeySaveFeedback = nil
                                    }
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Image(systemName: resolved == nil ? "exclamationmark.circle" : "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundColor(Color(nsColor: resolved == nil ? ZedTheme.mutedText : ZedTheme.string))
                            if let resolved {
                                Text(L10n("settings.commitAI.detectedFormat", resolved.sourceLabel, resolved.model))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                    .lineLimit(1)
                            } else {
                                Text(L10n("settings.commitAI.notConfigured"))
                                    .font(.system(size: 12.5))
                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            }
                            Spacer()
                            if let resolved {
                                let keyBadge: String = {
                                    if commitSettings.hasStoredAPIKey {
                                        return L10n("settings.commitAI.keyBadgeKeychain")
                                    }
                                    if isLocalEndpoint && resolved.apiKeyEnvVar.isEmpty {
                                        return L10n("settings.commitAI.keyBadgeLocal")
                                    }
                                    return resolved.apiKeyEnvVar.isEmpty
                                        ? L10n("settings.commitAI.keyBadgeNone")
                                        : L10n("settings.commitAI.keyBadgeEnv")
                                }()
                                Text(keyBadge)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundColor(Color(nsColor: SettingsPalette.accentText))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color(nsColor: SettingsPalette.selectionFill)))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: SettingsPalette.hover))
                        )
                    }
                    .padding(14)

                    SettingsDivider()

                    VStack(alignment: .leading, spacing: 10) {
                        commitAIFieldRow(
                            label: L10n("settings.commitAI.apiURL"),
                            placeholder: activeSource.preset?.apiURL ?? "https://api.openai.com/v1",
                            text: $commitSettings.activeAPIURL
                        )
                        commitAIFieldRow(
                            label: L10n("settings.commitAI.model"),
                            placeholder: activeSource.preset?.defaultModel ?? "gpt-4o-mini",
                            text: $commitSettings.activeModel
                        )
                        HStack(spacing: 10) {
                            Text(L10n("settings.commitAI.apiKey"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                                .frame(width: 140, alignment: .leading)
                            SecureField(
                                commitSettings.hasStoredAPIKey
                                    ? L10n("settings.commitAI.apiKeySavedPlaceholder")
                                    : L10n("settings.commitAI.apiKeyPlaceholder"),
                                text: $apiKeyDraft
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: SettingsPalette.field)))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))
                            .onSubmit {
                                saveAPIKeyDraft()
                            }

                            SettingsSmallActionButton(title: L10n("common.save"), systemImage: nil, isPrimary: true) {
                                saveAPIKeyDraft()
                            }
                            .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            if commitSettings.hasStoredAPIKey {
                                SettingsSmallActionButton(title: L10n("settings.commitAI.clearKey"), systemImage: nil) {
                                    commitSettings.deleteActiveAPIKey()
                                    apiKeySaveFeedback = nil
                                }
                            }
                        }
                        commitAIFieldRow(
                            label: L10n("settings.commitAI.envVar"),
                            placeholder: activeSource.preset?.defaultEnvVar ?? "OPENAI_API_KEY",
                            text: $commitSettings.activeAPIKeyEnvVar
                        )
                    }
                    .padding(16)
                }

                Text(apiKeySaveFeedback ?? L10n("settings.commitAI.privacyNote"))
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.horizontal, 4)
            }

            commitAIPromptSection
        }
    }

    private var commitAIPromptSection: some View {
        let preferredLocale = LocalizationManager.shared.loadedLanguagePluginID.lowercased().contains("zh")
            ? "zh-CN"
            : "en"
        let hasCustomPrompt = !commitSettings.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let trailingActions = AnyView(
            HStack(spacing: 6) {
                SettingsSmallActionButton(title: L10n("settings.commitAI.insertDefaultPrompt"), systemImage: nil) {
                    commitSettings.customPrompt = CommitMessageGenerator.defaultSystemPrompt(
                        for: commitSettings.commitStyle,
                        preferredLocale: preferredLocale
                    )
                }
                SettingsSmallActionButton(title: L10n("common.reset"), systemImage: nil) {
                    commitSettings.customPrompt = ""
                }
                .disabled(!hasCustomPrompt && commitSettings.customPrompt.isEmpty)
            }
        )

        return SettingsSection(L10n("settings.commitAI.promptSection"), trailing: trailingActions) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(L10n("settings.commitAI.styleLabel"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            .frame(width: 140, alignment: .leading)
                        HStack(spacing: 6) {
                            ForEach(CommitMessageStyle.allCases) { style in
                                let label = style == .concise
                                    ? L10n("settings.commitAI.styleConcise")
                                    : L10n("settings.commitAI.styleDetailed")
                                fontChip(title: label, isSelected: commitSettings.commitStyle == style) {
                                    commitSettings.commitStyle = style
                                }
                            }
                        }
                        Spacer()
                    }
                    Text(
                        commitSettings.commitStyle == .concise
                            ? L10n("settings.commitAI.styleConciseDesc")
                            : L10n("settings.commitAI.styleDetailedDesc")
                    )
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .padding(.leading, 150)
                }
                .padding(16)

                SettingsDivider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L10n("settings.commitAI.customPrompt"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                        Spacer()
                        Text(
                            hasCustomPrompt
                                ? L10n("settings.commitAI.customPromptActive")
                                : L10n("settings.commitAI.customPromptDefault")
                        )
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: hasCustomPrompt ? SettingsPalette.accentText : ZedTheme.mutedText))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule().fill(Color(nsColor: hasCustomPrompt ? SettingsPalette.selectionFill : SettingsPalette.hover))
                        )
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $commitSettings.customPrompt)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .frame(minHeight: 96, maxHeight: 140)
                        if commitSettings.customPrompt.isEmpty {
                            Text(L10n("settings.commitAI.customPromptPlaceholder"))
                                .font(.system(size: 11.5))
                                .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: SettingsPalette.field)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))

                    Text(L10n("settings.commitAI.customPromptNote"))
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                .padding(16)
            }
        }
    }

    private func saveAPIKeyDraft() {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if commitSettings.saveActiveAPIKey(trimmed) {
            apiKeyDraft = ""
            apiKeySaveFeedback = L10n("settings.commitAI.apiKeySaved")
        } else {
            apiKeySaveFeedback = L10n("settings.commitAI.apiKeySaveFailed")
        }
    }

    private func commitAIFieldRow(label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .frame(width: 140, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: SettingsPalette.field)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))
        }
    }

    // MARK: - Language & Plugins Section

    private struct LanguageDropdownOption: Identifiable {
        let id: String
        let displayName: String
        let isInstalled: Bool
        let isEnabled: Bool
        let remoteEntry: RemotePluginEntry?
    }

    private var availableLanguageOptions: [LanguageDropdownOption] {
        var options: [LanguageDropdownOption] = []
        var seenIDs = Set<String>()

        for installed in pluginManager.allInstalledLanguagePlugins {
            let name = installed.manifest.contributes?.localization?.nativeName ?? installed.manifest.name
            let remote = pluginManager.remoteLanguagePlugins.first { $0.id == installed.id }
            options.append(LanguageDropdownOption(
                id: installed.id,
                displayName: name,
                isInstalled: true,
                isEnabled: pluginManager.isPluginEnabled(id: installed.id),
                remoteEntry: remote
            ))
            seenIDs.insert(installed.id)
        }

        for remote in pluginManager.remoteLanguagePlugins where !seenIDs.contains(remote.id) {
            let name = remote.nativeName ?? remote.name
            options.append(LanguageDropdownOption(
                id: remote.id,
                displayName: name,
                isInstalled: false,
                isEnabled: false,
                remoteEntry: remote
            ))
            seenIDs.insert(remote.id)
        }

        return options
    }

    private var currentDropdownDisplayName: String {
        if let pending = pendingInstallEntry {
            return pending.nativeName ?? pending.name
        }
        return pendingTargetLanguageName
    }

    private var pendingTargetLanguageName: String {
        let id = localizationManager.selectedLanguagePluginID
        if id.isEmpty {
            return L10n("settings.language.builtinEnglish")
        }
        if let installed = pluginManager.allInstalledLanguagePlugins.first(where: { $0.id == id }) {
            return installed.manifest.contributes?.localization?.nativeName ?? installed.manifest.name
        }
        return id
    }

    private var languageAndPluginsSection: some View {
        let isInstallingPending = pendingInstallEntry.map { pluginManager.installingPluginIDs.contains($0.id) } ?? false

        return SettingsSection(L10n("settings.section.languagePlugins")) {
            SettingsCard {
                SettingsRow(L10n("settings.language.active")) {
                    HStack(spacing: 8) {
                        Menu {
                            Button {
                                pendingInstallEntry = nil
                                localizationManager.selectLanguagePlugin(id: LocalizationManager.builtInEnglishID)
                            } label: {
                                HStack {
                                    Text(L10n("settings.language.builtinEnglish"))
                                    if localizationManager.selectedLanguagePluginID.isEmpty && pendingInstallEntry == nil {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }

                            if !availableLanguageOptions.isEmpty {
                                Divider()
                            }

                            ForEach(availableLanguageOptions) { option in
                                Button {
                                    if option.isInstalled {
                                        pendingInstallEntry = nil
                                        if !option.isEnabled {
                                            pluginManager.setPluginEnabled(id: option.id, enabled: true)
                                        }
                                        localizationManager.selectLanguagePlugin(id: option.id)
                                    } else if let remote = option.remoteEntry {
                                        pluginManager.registryError = nil
                                        pendingInstallEntry = remote
                                    }
                                } label: {
                                    HStack {
                                        if option.isInstalled {
                                            if option.isEnabled {
                                                Text(option.displayName)
                                                if localizationManager.selectedLanguagePluginID == option.id && pendingInstallEntry == nil {
                                                    Image(systemName: "checkmark")
                                                }
                                            } else {
                                                Text("\(option.displayName) (\(L10n("settings.lsp.state.disabled")))")
                                            }
                                        } else {
                                            Text(L10n("settings.language.installOptionSuffix", option.displayName))
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "globe")
                                    .font(.system(size: ThemeManager.iconSize(forFontSize: 12, ratio: 1.15, minimum: 13)))
                                    .foregroundColor(Color(nsColor: SettingsPalette.accentText))
                                Text(currentDropdownDisplayName)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                ZStack {
                                    Circle()
                                        .fill(Color(nsColor: SettingsPalette.segmentedTrack))
                                        .frame(width: 18, height: 18)
                                    if pluginManager.isFetchingRegistry {
                                        ProgressView()
                                            .scaleEffect(0.38)
                                            .frame(width: 10, height: 10)
                                    } else {
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                                    }
                                }
                            }
                            .padding(.leading, 11)
                            .padding(.trailing, 5)
                            .frame(minWidth: 170, maxWidth: 220, minHeight: 28, maxHeight: 28)
                            .background(Capsule().fill(Color(nsColor: SettingsPalette.dropdownFill)))
                            .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))
                            .shadow(color: .black.opacity(0.05), radius: 2, y: 1)
                        }
                        .menuIndicator(.hidden)
                        .buttonStyle(.plain)
                        .fixedSize()

                        SettingsSmallActionButton(title: nil, systemImage: "arrow.clockwise") {
                            Task {
                                await pluginManager.fetchRemoteRegistry()
                            }
                        }
                        .disabled(pluginManager.isFetchingRegistry)
                        .help(L10n("settings.plugins.refreshHelp"))

                        if !localizationManager.selectedLanguagePluginID.isEmpty,
                           let installed = pluginManager.installedPlugin(id: localizationManager.selectedLanguagePluginID) {
                            let isEnabled = pluginManager.isPluginEnabled(id: installed.id)
                            SettingsSmallActionButton(
                                title: L10n(isEnabled ? "settings.lsp.disable" : "settings.lsp.enable"),
                                systemImage: nil
                            ) {
                                pluginManager.setPluginEnabled(id: installed.id, enabled: !isEnabled)
                            }
                            if let update = pluginManager.hasUpdateAvailable(for: installed) {
                                SettingsSmallActionButton(
                                    title: "\(L10n("settings.lsp.update")) \(update.version)",
                                    systemImage: "arrow.down.circle",
                                    isPrimary: true
                                ) {
                                    Task { _ = await pluginManager.installPlugin(update, activateIfLanguage: true) }
                                }
                            }
                            SettingsSmallActionButton(title: nil, systemImage: "trash", tint: ZedTheme.attribute) {
                                pluginManager.uninstallPlugin(id: installed.id)
                            }
                            .help(L10n("settings.plugins.uninstallHelp"))
                        }
                    }
                }

                if let entry = pendingInstallEntry {
                    SettingsDivider()
                    let langLabel = entry.nativeName ?? entry.name
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(Color(nsColor: SettingsPalette.accent))
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n("settings.language.confirmTitleFormat", langLabel))
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                                Text(L10n("settings.language.confirmBodyFormat", entry.version))
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                            }
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            SettingsSmallActionButton(title: L10n("common.cancel"), systemImage: nil) {
                                pendingInstallEntry = nil
                            }
                            .disabled(isInstallingPending)

                            SettingsSmallActionButton(
                                title: isInstallingPending ? L10n("settings.plugins.downloading") : L10n("settings.language.confirmInstallButton"),
                                systemImage: isInstallingPending ? nil : "arrow.down",
                                isPrimary: true
                            ) {
                                Task {
                                    let success = await pluginManager.installPlugin(entry, activateIfLanguage: true)
                                    if success {
                                        pendingInstallEntry = nil
                                    }
                                }
                            }
                            .disabled(isInstallingPending)
                        }
                    }
                    .padding(14)
                    .background(Color(nsColor: SettingsPalette.selectionFill).opacity(0.45))
                }

                if localizationManager.needsRestartToApply {
                    SettingsDivider()
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Color(nsColor: ZedTheme.typeName))
                        Text(L10n("settings.language.pendingRestartBanner", pendingTargetLanguageName))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        Spacer()
                        SettingsSmallActionButton(title: L10n("settings.language.restartNow"), systemImage: nil, isPrimary: true) {
                            localizationManager.restartApplication()
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(nsColor: ZedTheme.typeName).opacity(0.10))
                }

                if let errorMsg = pluginManager.registryError {
                    SettingsDivider()
                    Text(errorMsg)
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: ZedTheme.attribute))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !pluginManager.pluginErrors.isEmpty {
                    SettingsDivider()
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(pluginManager.pluginErrors.keys.sorted(), id: \.self) { pid in
                            if let err = pluginManager.pluginErrors[pid] {
                                Text("\(pid): \(err)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(Color(nsColor: ZedTheme.attribute))
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Cards & Controls

    private func fontChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundColor(Color(nsColor: isSelected ? SettingsPalette.accentText : ZedTheme.secondaryText))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(Color(nsColor: isSelected ? SettingsPalette.selectionFill : SettingsPalette.segmentedTrack))
                )
                .overlay(
                    Capsule().strokeBorder(
                        Color(nsColor: isSelected ? SettingsPalette.accent.withAlphaComponent(0.35) : SettingsPalette.border),
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private func layoutStyleCard(
        style: WindowLayoutStyle,
        title: String,
        description: String
    ) -> some View {
        let isSelected = themeManager.windowLayoutStyle == style
        return Button {
            themeManager.windowLayoutStyle = style
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                layoutMiniPreview(style: style)
                    .frame(height: 68)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
                    )

                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: isSelected ? SettingsPalette.accentText : ZedTheme.primaryText))
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(Color(nsColor: SettingsPalette.accent))
                    }
                }

                Text(description)
                    .font(.system(size: 11))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: isSelected ? SettingsPalette.selectionFill.withAlphaComponent(ZedTheme.isDark ? 0.55 : 0.65) : SettingsPalette.canvas))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color(nsColor: isSelected ? SettingsPalette.accent : SettingsPalette.border),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func layoutMiniPreview(style: WindowLayoutStyle) -> some View {
        switch style {
        case .classic:
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.tabBarBackground))
                    .frame(height: 10)
                    .overlay(alignment: .leading) {
                        HStack(spacing: 2.5) {
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFF5F57))).frame(width: 4, height: 4)
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFEBC2E))).frame(width: 4, height: 4)
                            Circle().fill(Color(nsColor: NSColor(hex: 0x28C840))).frame(width: 4, height: 4)
                        }
                        .padding(.leading, 5)
                    }
                Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(height: 1)
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(Color(nsColor: ZedTheme.sidebarBackground))
                        .frame(width: 52)
                    Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(width: 1)
                    VStack(spacing: 0) {
                        Rectangle().fill(Color(nsColor: ZedTheme.background))
                        Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(height: 1)
                        Rectangle()
                            .fill(Color(nsColor: ZedTheme.sidebarBackground))
                            .frame(height: 15)
                    }
                }
                Rectangle().fill(Color(nsColor: ZedTheme.border)).frame(height: 1)
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.statusBarBackground))
                    .frame(height: 7)
            }

        case .floatingIslands:
            ZStack {
                LinearGradient(
                    colors: ZedTheme.isDark
                        ? [Color(nsColor: NSColor(hex: 0x263452)), Color(nsColor: NSColor(hex: 0x35294D)), Color(nsColor: NSColor(hex: 0x1D3B46))]
                        : [Color(nsColor: NSColor(hex: 0xD8E6FB)), Color(nsColor: NSColor(hex: 0xEAE2FA)), Color(nsColor: NSColor(hex: 0xD5EFEA))],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                VStack(spacing: 4.5) {
                    HStack(spacing: 4) {
                        HStack(spacing: 2.5) {
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFF5F57))).frame(width: 4, height: 4)
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFEBC2E))).frame(width: 4, height: 4)
                            Circle().fill(Color(nsColor: NSColor(hex: 0x28C840))).frame(width: 4, height: 4)
                        }
                        Spacer()
                        Capsule()
                            .fill(Color(nsColor: ZedTheme.activeTabBackground).opacity(0.85))
                            .frame(width: 78, height: 8)
                            .overlay(Capsule().stroke(Color.white.opacity(ZedTheme.isDark ? 0.25 : 0.7), lineWidth: 0.5))
                        Spacer()
                        Capsule()
                            .fill(Color(nsColor: ZedTheme.activeTabBackground).opacity(0.75))
                            .frame(width: 28, height: 7)
                    }

                    HStack(spacing: 4.5) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: ZedTheme.sidebarBackground).opacity(0.78))
                            .frame(width: 50)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(Color.white.opacity(ZedTheme.isDark ? 0.18 : 0.65), lineWidth: 0.5)
                            )

                        VStack(spacing: 4.5) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color(nsColor: ZedTheme.background).opacity(0.92))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(Color.white.opacity(ZedTheme.isDark ? 0.18 : 0.65), lineWidth: 0.5)
                                )
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color(nsColor: ZedTheme.sidebarBackground).opacity(0.84))
                                .frame(height: 14)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(Color.white.opacity(ZedTheme.isDark ? 0.18 : 0.65), lineWidth: 0.5)
                                )
                        }
                    }
                }
                .padding(6)
            }

        case .compact:
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack(spacing: 2.5) {
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFF5F57))).frame(width: 3.5, height: 3.5)
                            Circle().fill(Color(nsColor: NSColor(hex: 0xFEBC2E))).frame(width: 3.5, height: 3.5)
                            Circle().fill(Color(nsColor: NSColor(hex: 0x28C840))).frame(width: 3.5, height: 3.5)
                            Spacer()
                            RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.6)).frame(width: 4, height: 4)
                            RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.4)).frame(width: 4, height: 4)
                            RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.4)).frame(width: 4, height: 4)
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 11)
                        Rectangle()
                            .fill(Color(nsColor: ZedTheme.border).opacity(0.5))
                            .frame(height: 0.5)
                        HStack {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(Color(nsColor: ZedTheme.secondaryText).opacity(0.45))
                                .frame(width: 24, height: 3.5)
                            Spacer()
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 9)
                        Rectangle()
                            .fill(Color(nsColor: ZedTheme.border).opacity(0.5))
                            .frame(height: 0.5)
                        Spacer()
                    }
                    .frame(width: 50)
                    .background(Color(nsColor: ZedTheme.sidebarBackground))

                    Rectangle()
                        .fill(Color(nsColor: ZedTheme.border).opacity(0.55))
                        .frame(width: 1)

                    VStack(spacing: 0) {
                        HStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: ZedTheme.background)).frame(width: 26, height: 7)
                            RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.25)).frame(width: 22, height: 6)
                            Spacer()
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 11)
                        .background(Color(nsColor: ZedTheme.tabBarBackground))
                        Rectangle()
                            .fill(Color(nsColor: ZedTheme.border).opacity(0.5))
                            .frame(height: 0.5)
                        Rectangle().fill(Color(nsColor: ZedTheme.background))
                    }
                }
                Rectangle()
                    .fill(Color(nsColor: ZedTheme.border).opacity(0.5))
                    .frame(height: 1)
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.5)).frame(width: 34, height: 2.5)
                    Spacer()
                    RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.function).opacity(0.6)).frame(width: 16, height: 2.5)
                    RoundedRectangle(cornerRadius: 1).fill(Color(nsColor: ZedTheme.mutedText).opacity(0.45)).frame(width: 22, height: 2.5)
                }
                .padding(.horizontal, 5)
                .frame(height: 7)
                .background(Color(nsColor: ZedTheme.statusBarBackground))
            }
        }
    }

    private func themeFamilyCard(for family: ThemeFamily) -> some View {
        let lightPalette = ThemePalette.palette(for: family.lightThemeID)
        let darkPalette = ThemePalette.palette(for: family.darkThemeID)
        let isSelected = themeManager.activeThemePluginID == nil && themeManager.currentThemeFamily == family
        let activePalette = ThemePalette.palette(for: family.themeID(isDark: themeManager.resolvedIsDark(for: themeManager.appearanceMode)))
        return Button {
            themeManager.selectThemeFamily(family)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 0) {
                    dualModeMiniPreview(palette: lightPalette)
                    Rectangle()
                        .fill(Color(nsColor: SettingsPalette.border))
                        .frame(width: 1)
                    dualModeMiniPreview(palette: darkPalette)
                }
                .frame(height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
                )

                HStack(spacing: 6) {
                    Text(family.rawValue)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                        .lineLimit(1)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Color(nsColor: SettingsPalette.accent))
                    } else {
                        Text(activePalette.isDark ? L10n("settings.theme.dark") : L10n("settings.theme.light"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    }
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: isSelected ? SettingsPalette.selectionFill.withAlphaComponent(ZedTheme.isDark ? 0.50 : 0.60) : SettingsPalette.canvas))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        Color(nsColor: isSelected ? SettingsPalette.accent : SettingsPalette.border),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func dualModeMiniPreview(palette: ThemePalette) -> some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(Color(nsColor: NSColor(hex: palette.sidebarBackgroundHex)))
                .frame(width: 12)
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color(nsColor: NSColor(hex: palette.backgroundHex)))
                VStack(alignment: .leading, spacing: 3) {
                    Capsule().fill(Color(nsColor: NSColor(hex: palette.keywordHex))).frame(width: 20, height: 3.5)
                    HStack(spacing: 2.5) {
                        Capsule().fill(Color(nsColor: NSColor(hex: palette.functionHex))).frame(width: 24, height: 3.5)
                        Capsule().fill(Color(nsColor: NSColor(hex: palette.stringHex))).frame(width: 14, height: 3.5)
                    }
                }
                .padding(.leading, 6)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func pluginThemeCard(for theme: InstalledPluginTheme) -> some View {
        let isSelected = themeManager.activeThemePluginID == theme.id
        return ZStack(alignment: .bottomTrailing) {
            Button {
                themeManager.selectPluginTheme(pluginID: theme.id)
            } label: {
                themeCardBody(name: theme.displayName, palette: theme.palette, isSelected: isSelected, hasTrailingAction: true)
            }
            .buttonStyle(.plain)

            Button {
                pluginManager.uninstallPlugin(id: theme.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n("settings.theme.uninstallPlugin"))
            .padding(.trailing, 8)
            .padding(.bottom, 7)
        }
    }

    private func themeCardBody(
        name: String,
        palette: ThemePalette,
        isSelected: Bool,
        hasTrailingAction: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Miniature editor swatch strip
            HStack(spacing: 0) {
                Rectangle()
                    .fill(Color(nsColor: NSColor(hex: palette.sidebarBackgroundHex)))
                    .frame(width: 24)
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color(nsColor: NSColor(hex: palette.backgroundHex)))
                    VStack(alignment: .leading, spacing: 3) {
                        Capsule().fill(Color(nsColor: NSColor(hex: palette.keywordHex))).frame(width: 28, height: 3.5)
                        HStack(spacing: 3) {
                            Capsule().fill(Color(nsColor: NSColor(hex: palette.functionHex))).frame(width: 36, height: 3.5)
                            Capsule().fill(Color(nsColor: NSColor(hex: palette.stringHex))).frame(width: 22, height: 3.5)
                        }
                    }
                    .padding(.leading, 8)
                }
            }
            .frame(height: 26)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(nsColor: SettingsPalette.border), lineWidth: 1)
            )

            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .lineLimit(1)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(Color(nsColor: SettingsPalette.accent))
                } else {
                    Text(palette.isDark ? L10n("settings.theme.dark") : L10n("settings.theme.light"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(nsColor: ZedTheme.mutedText))
                }
                if hasTrailingAction {
                    Spacer().frame(width: 20)
                }
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: isSelected ? SettingsPalette.selectionFill.withAlphaComponent(ZedTheme.isDark ? 0.50 : 0.60) : SettingsPalette.canvas))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    Color(nsColor: isSelected ? SettingsPalette.accent : SettingsPalette.border),
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
    }

    private func stepperControls(
        valueText: String,
        onMinus: @escaping () -> Void,
        onPlus: @escaping () -> Void,
        onReset: (() -> Void)?
    ) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                Button(action: onMinus) {
                    Image(systemName: "minus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Rectangle()
                    .fill(Color(nsColor: SettingsPalette.border))
                    .frame(width: 1, height: 14)

                Text(valueText)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                    .frame(minWidth: 54)

                Rectangle()
                    .fill(Color(nsColor: SettingsPalette.border))
                    .frame(width: 1, height: 14)

                Button(action: onPlus) {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(Capsule().fill(Color(nsColor: SettingsPalette.dropdownFill)))
            .overlay(Capsule().strokeBorder(Color(nsColor: SettingsPalette.fieldBorder), lineWidth: 1))

            if let onReset {
                SettingsSmallActionButton(title: L10n("common.reset"), systemImage: nil, action: onReset)
            }
        }
        .foregroundColor(Color(nsColor: ZedTheme.primaryText))
    }

    private func previewCodeRow<Content: View>(
        lineNumber: Int,
        isActive: Bool,
        rowHeight: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let gutterNSFont = themeManager.gutterFont(
            editorSize: themeManager.editorFontSize,
            weight: isActive ? .medium : .regular
        )
        return HStack(spacing: 0) {
            Text("\(lineNumber)")
                .font(Font(gutterNSFont))
                .foregroundColor(Color(nsColor: isActive ? ZedTheme.gutterActiveText : ZedTheme.gutterText.withAlphaComponent(0.82)))
                .frame(width: 38, alignment: .trailing)
                .padding(.trailing, 14)

            content()
                .font(Font(themeManager.editorFont))
                .lineLimit(1)

            Spacer(minLength: 12)
        }
        .frame(height: rowHeight)
        .background(isActive ? Color(nsColor: ZedTheme.activeLineBackground) : Color.clear)
    }
}
