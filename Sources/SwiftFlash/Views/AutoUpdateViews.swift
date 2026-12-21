import AppKit
import SwiftUI

// MARK: - Zed-Style Top-Right "Restart to Update" Button

struct TopBarUpdateButton: View {
    enum Style {
        case floatingIslands(height: CGFloat, fontSize: CGFloat)
        case classic(fontSize: CGFloat)
    }

    let style: Style

    @ObservedObject private var autoUpdater = AutoUpdateManager.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var fontSize: CGFloat {
        switch style {
        case .floatingIslands(_, let size): return max(11, size - 0.5)
        case .classic(let size): return max(11, size - 0.5)
        }
    }

    private var iconSize: CGFloat {
        ThemeManager.iconSize(forFontSize: fontSize, ratio: 1.0, minimum: 11.5)
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        if autoUpdater.shouldShowTopRightRestartButton, let release = autoUpdater.readyRelease {
            restartButton(for: release)
        } else if autoUpdater.isManualCheckActive, case .downloading(let version, let progress) = autoUpdater.state {
            downloadingPill(version: version, progress: progress)
        }
    }

    private func restartButton(for release: UpdateRelease) -> some View {
        let fillAlpha: Double = isHovered
            ? (ZedTheme.isDark ? 0.34 : 0.24)
            : (ZedTheme.isDark ? 0.22 : 0.14)
        let strokeAlpha: Double = isHovered ? 0.78 : 0.52

        let content = HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.function))
            Text(L10n("update.restartToUpdate"))
                .font(themeManager.uiSwiftUIFont(size: fontSize, weight: .semibold))
                .foregroundColor(Color(nsColor: ZedTheme.primaryText))
                .lineLimit(1)
        }
        .padding(.horizontal, isFloating ? 10 : 8)
        .frame(height: isFloating ? floatingHeight : 24)
        .background(backgroundShape(fill: Color(nsColor: ZedTheme.function).opacity(fillAlpha)))
        .overlay(borderShape(stroke: Color(nsColor: ZedTheme.function).opacity(strokeAlpha)))

        return Button {
            autoUpdater.restartAndApplyUpdate()
        } label: {
            content
                .contentShape(isFloating ? AnyShape(Capsule()) : AnyShape(RoundedRectangle(cornerRadius: 5, style: .continuous)))
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
        .fixedSize()
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(L10n("update.restartToUpdateHelpFormat", release.version))
        .contextMenu {
            Button(L10n("update.restartToUpdate")) {
                autoUpdater.restartAndApplyUpdate()
            }
            Button(L10n("update.viewReleaseNotes")) {
                autoUpdater.openReleaseNotes()
            }
            Divider()
            Button(L10n("update.dismissForNow")) {
                autoUpdater.dismissTopRightBannerForSession()
            }
        }
    }

    private func downloadingPill(version: String, progress: Double?) -> some View {
        let labelText: String
        if let progress {
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            labelText = L10n("update.downloadingPercentFormat", version, pct)
        } else {
            labelText = L10n("update.downloadingShortFormat", version)
        }

        let fillColor = isFloating
            ? Color(nsColor: IslandGlassPalette.capsuleFill)
            : Color(nsColor: ZedTheme.hoverBackground).opacity(0.65)
        let strokeColor = isFloating
            ? Color(nsColor: IslandGlassPalette.rimStroke)
            : Color(nsColor: ZedTheme.border)

        return HStack(spacing: 5) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.62)
                .frame(width: 12, height: 12)
            Text(labelText)
                .font(themeManager.uiSwiftUIFont(size: fontSize, weight: .medium))
                .foregroundColor(Color(nsColor: ZedTheme.secondaryText))
                .lineLimit(1)
        }
        .padding(.horizontal, isFloating ? 10 : 8)
        .frame(height: isFloating ? floatingHeight : 24)
        .background(backgroundShape(fill: fillColor))
        .overlay(borderShape(stroke: strokeColor))
        .fixedSize()
        .help(L10n("update.status.downloadingFormat", version))
    }

    private var isFloating: Bool {
        if case .floatingIslands = style { return true }
        return false
    }

    private var floatingHeight: CGFloat {
        if case .floatingIslands(let height, _) = style { return height }
        return 30
    }

    @ViewBuilder
    private func backgroundShape(fill: Color) -> some View {
        if isFloating {
            Capsule().fill(fill)
        } else {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(fill)
        }
    }

    @ViewBuilder
    private func borderShape(stroke: Color) -> some View {
        if isFloating {
            Capsule().strokeBorder(stroke, lineWidth: 1)
        } else {
            RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(stroke, lineWidth: 1)
        }
    }
}
