import AppKit
import SwiftUI

// MARK: - Lightweight Chrome Primitives

struct ChromeGhostIconButton: View {
    let icon: String
    var title: String? = nil
    var iconSize: CGFloat? = nil
    var isActive: Bool = false
    var isDisabled: Bool = false
    var accentColor: NSColor? = nil
    let helpText: String
    let action: () -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var foregroundNSColor: NSColor {
        if isDisabled {
            return ZedTheme.mutedText.withAlphaComponent(0.4)
        }
        if isActive {
            return accentColor ?? ZedTheme.primaryText
        }
        if isHovered {
            return accentColor ?? ZedTheme.primaryText
        }
        return accentColor ?? ZedTheme.secondaryText
    }

    private var backgroundColor: Color {
        if isDisabled {
            return .clear
        }
        if isActive {
            return Color(nsColor: ZedTheme.activeTabBackground)
        }
        if isHovered {
            return Color(nsColor: ZedTheme.hoverBackground).opacity(0.85)
        }
        return .clear
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let resolvedFontSize = themeManager.uiCompactFontSize
        let resolvedIconSize = iconSize ?? ThemeManager.iconSize(forFontSize: themeManager.uiHeaderFontSize, ratio: 1.15, minimum: 13)
        let hitWidth = max(26, resolvedIconSize + 11)
        let hitHeight = max(24, resolvedIconSize + 9)
        Button(action: action) {
            Group {
                if let title {
                    HStack(spacing: 4.5) {
                        Image(systemName: icon)
                            .font(.system(size: resolvedIconSize, weight: .medium))
                        Text(title)
                            .font(themeManager.uiSwiftUIFont(size: resolvedFontSize, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3.5)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: resolvedIconSize, weight: .medium))
                        .frame(width: hitWidth, height: hitHeight)
                }
            }
            .foregroundColor(Color(nsColor: foregroundNSColor))
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(backgroundColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(helpText)
    }
}

struct ChromeGhostPillButton<Label: View>: View {
    var isActive: Bool = false
    var subtleFill: Bool = false
    var helpText: String? = nil
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isHovered = false

    private var fillColor: Color {
        if isActive || isHovered {
            return Color(nsColor: ZedTheme.hoverBackground)
        }
        if subtleFill {
            return Color(nsColor: ZedTheme.hoverBackground).opacity(0.65)
        }
        return .clear
    }

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        let button = Button(action: action) {
            label()
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(
                            isActive
                                ? Color(nsColor: ZedTheme.cursor).opacity(0.45)
                                : Color.clear,
                            lineWidth: 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)

        if let helpText {
            button.help(helpText)
        } else {
            button
        }
    }
}

struct ChromeHairline: View {
    enum Axis {
        case horizontal
        case vertical
    }

    var axis: Axis = .horizontal
    var opacity: Double = 0.65

    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        let _ = themeManager.activeThemeCacheKey
        switch axis {
        case .horizontal:
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(opacity))
                .frame(height: 1)
        case .vertical:
            Rectangle()
                .fill(Color(nsColor: ZedTheme.border).opacity(opacity))
                .frame(width: 1)
        }
    }
}
