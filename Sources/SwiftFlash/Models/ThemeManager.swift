import AppKit
import Combine
import CoreText
import Foundation
import SwiftUI

enum WindowLayoutStyle: String, CaseIterable, Identifiable, Sendable {
    static let defaultStyle: WindowLayoutStyle = .floatingIslands

    case floatingIslands = "floatingIslands"
    case classic = "classic"
    case compact = "compact"

    var id: String { rawValue }

    var isCompact: Bool { self == .compact }

    static func resolve(rawValue: String?) -> WindowLayoutStyle {
        guard let rawValue, let parsed = WindowLayoutStyle(rawValue: rawValue) else {
            return defaultStyle
        }
        return parsed
    }
}

enum AutoSaveMode: String, CaseIterable, Identifiable, Sendable {
    case off = "off"
    case afterDelay = "afterDelay"
    case onFocusChange = "onFocusChange"

    var id: String { rawValue }
}

// MARK: - Appearance Mode & Theme Families

enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }
}

enum ThemeFamily: String, CaseIterable, Identifiable, Sendable {
    case parchment = "Parchment"
    case porcelain = "Porcelain"
    case gruvbox = "Gruvbox"
    case one = "One"
    case tokyoNight = "Tokyo Night"
    case catppuccin = "Catppuccin"
    case github = "GitHub"

    var id: String { rawValue }

    var lightThemeID: ThemeID {
        switch self {
        case .parchment: return .parchmentLight
        case .porcelain: return .porcelainLight
        case .gruvbox: return .zedGruvboxLight
        case .one: return .zedOneLight
        case .tokyoNight: return .tokyoNightLight
        case .catppuccin: return .catppuccinLatte
        case .github: return .githubLight
        }
    }

    var darkThemeID: ThemeID {
        switch self {
        case .parchment: return .terracottaDark
        case .porcelain: return .graphiteDark
        case .gruvbox: return .zedGruvboxDark
        case .one: return .zedOneDark
        case .tokyoNight: return .tokyoNight
        case .catppuccin: return .catppuccinMocha
        case .github: return .githubDarkDimmed
        }
    }

    func themeID(isDark: Bool) -> ThemeID {
        isDark ? darkThemeID : lightThemeID
    }
}

// MARK: - Theme Identifiers

enum ThemeID: String, CaseIterable, Identifiable, Sendable {
    case zedGruvboxDark = "Gruvbox Dark"
    case zedOneDark = "One Dark"
    case zedGruvboxLight = "Gruvbox Light"
    case zedOneLight = "One Light"
    case tokyoNight = "Tokyo Night"
    case tokyoNightLight = "Tokyo Night Light"
    case catppuccinMocha = "Catppuccin Mocha"
    case catppuccinLatte = "Catppuccin Latte"
    case githubDarkDimmed = "GitHub Dark Dimmed"
    case githubLight = "GitHub Light"
    case parchmentLight = "Parchment Light"
    case terracottaDark = "Terracotta Dark"
    case porcelainLight = "Porcelain Light"
    case graphiteDark = "Graphite Dark"

    var id: String { rawValue }

    var family: ThemeFamily {
        switch self {
        case .parchmentLight, .terracottaDark: return .parchment
        case .porcelainLight, .graphiteDark: return .porcelain
        case .zedGruvboxLight, .zedGruvboxDark: return .gruvbox
        case .zedOneLight, .zedOneDark: return .one
        case .tokyoNightLight, .tokyoNight: return .tokyoNight
        case .catppuccinLatte, .catppuccinMocha: return .catppuccin
        case .githubLight, .githubDarkDimmed: return .github
        }
    }

    static func fromPersistedValue(_ raw: String) -> ThemeID? {
        if let exact = ThemeID(rawValue: raw) {
            return exact
        }
        switch raw {
        case "Zed Gruvbox Dark": return .zedGruvboxDark
        case "Zed One Dark": return .zedOneDark
        case "Zed Gruvbox Light": return .zedGruvboxLight
        case "Zed One Light": return .zedOneLight
        default: return nil
        }
    }
}

// MARK: - Theme Palette (Sendable Hex Definition)

struct ThemePalette: Sendable, Equatable {
    let id: ThemeID
    let isDark: Bool

    let backgroundHex: UInt32
    let sidebarBackgroundHex: UInt32
    let tabBarBackgroundHex: UInt32
    let activeTabBackgroundHex: UInt32
    let statusBarBackgroundHex: UInt32
    let gutterBackgroundHex: UInt32
    let borderHex: UInt32

    let activeLineBackgroundHex: UInt32
    let selectionBackgroundHex: UInt32
    let cursorHex: UInt32

    let primaryTextHex: UInt32
    let secondaryTextHex: UInt32
    let mutedTextHex: UInt32
    let hoverBackgroundHex: UInt32
    let pillBackgroundHex: UInt32
    let pillTextHex: UInt32

    let plainTextHex: UInt32
    let gutterTextHex: UInt32
    let gutterActiveTextHex: UInt32

    let keywordHex: UInt32
    let typeNameHex: UInt32
    let functionHex: UInt32
    let stringHex: UInt32
    let commentHex: UInt32
    let numberHex: UInt32
    let attributeHex: UInt32
    let operatorHex: UInt32

    var previewSwatches: [UInt32] {
        [backgroundHex, sidebarBackgroundHex, pillBackgroundHex, functionHex, keywordHex, stringHex]
    }
}

// MARK: - Community JSON Theme Plugin Schema (28 Color Slots)

struct CustomThemeJSONSchema: Codable, Equatable, Sendable {
    let name: String
    let isDark: Bool
    let colors: [String: String]

    static func parseHexColor(_ raw: String?) -> UInt32? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        if s.hasPrefix("#") {
            s.removeFirst()
        } else if s.lowercased().hasPrefix("0x") {
            s.removeFirst(2)
        }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return value
    }

    func makePalette(baseID: ThemeID? = nil) -> ThemePalette {
        let fallback = ThemePalette.palette(for: baseID ?? (isDark ? .zedOneDark : .zedOneLight))
        func slot(_ key: String, fallbackVal: UInt32) -> UInt32 {
            Self.parseHexColor(colors[key]) ?? fallbackVal
        }
        return ThemePalette(
            id: fallback.id,
            isDark: isDark,
            backgroundHex: slot("background", fallbackVal: fallback.backgroundHex),
            sidebarBackgroundHex: slot("sidebarBackground", fallbackVal: fallback.sidebarBackgroundHex),
            tabBarBackgroundHex: slot("tabBarBackground", fallbackVal: fallback.tabBarBackgroundHex),
            activeTabBackgroundHex: slot("activeTabBackground", fallbackVal: fallback.activeTabBackgroundHex),
            statusBarBackgroundHex: slot("statusBarBackground", fallbackVal: fallback.statusBarBackgroundHex),
            gutterBackgroundHex: slot("gutterBackground", fallbackVal: fallback.gutterBackgroundHex),
            borderHex: slot("border", fallbackVal: fallback.borderHex),
            activeLineBackgroundHex: slot("activeLineBackground", fallbackVal: fallback.activeLineBackgroundHex),
            selectionBackgroundHex: slot("selectionBackground", fallbackVal: fallback.selectionBackgroundHex),
            cursorHex: slot("cursor", fallbackVal: fallback.cursorHex),
            primaryTextHex: slot("primaryText", fallbackVal: fallback.primaryTextHex),
            secondaryTextHex: slot("secondaryText", fallbackVal: fallback.secondaryTextHex),
            mutedTextHex: slot("mutedText", fallbackVal: fallback.mutedTextHex),
            hoverBackgroundHex: slot("hoverBackground", fallbackVal: fallback.hoverBackgroundHex),
            pillBackgroundHex: slot("pillBackground", fallbackVal: fallback.pillBackgroundHex),
            pillTextHex: slot("pillText", fallbackVal: fallback.pillTextHex),
            plainTextHex: slot("plainText", fallbackVal: fallback.plainTextHex),
            gutterTextHex: slot("gutterText", fallbackVal: fallback.gutterTextHex),
            gutterActiveTextHex: slot("gutterActiveText", fallbackVal: fallback.gutterActiveTextHex),
            keywordHex: slot("keyword", fallbackVal: fallback.keywordHex),
            typeNameHex: slot("typeName", fallbackVal: fallback.typeNameHex),
            functionHex: slot("function", fallbackVal: fallback.functionHex),
            stringHex: slot("string", fallbackVal: fallback.stringHex),
            commentHex: slot("comment", fallbackVal: fallback.commentHex),
            numberHex: slot("number", fallbackVal: fallback.numberHex),
            attributeHex: slot("attribute", fallbackVal: fallback.attributeHex),
            operatorHex: slot("operator", fallbackVal: fallback.operatorHex)
        )
    }
}

struct InstalledPluginTheme: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let palette: ThemePalette
}

extension ThemePalette {

    static func palette(for id: ThemeID) -> ThemePalette {
        switch id {
        case .zedGruvboxDark:
            return ThemePalette(
                id: .zedGruvboxDark,
                isDark: true,
                backgroundHex: 0x282828,
                sidebarBackgroundHex: 0x242424,
                tabBarBackgroundHex: 0x32302F,
                activeTabBackgroundHex: 0x282828,
                statusBarBackgroundHex: 0x242424,
                gutterBackgroundHex: 0x282828,
                borderHex: 0x3C3836,
                activeLineBackgroundHex: 0x32302F,
                selectionBackgroundHex: 0x504945,
                cursorHex: 0xEBDBB2,
                primaryTextHex: 0xEBDBB2,
                secondaryTextHex: 0xD5C4A1,
                mutedTextHex: 0x928374,
                hoverBackgroundHex: 0x3A3735,
                pillBackgroundHex: 0x3C3836,
                pillTextHex: 0xEBDBB2,
                plainTextHex: 0xEBDBB2,
                gutterTextHex: 0x7C6F64,
                gutterActiveTextHex: 0xEBDBB2,
                keywordHex: 0xFB4934,
                typeNameHex: 0xFABD2F,
                functionHex: 0x8EC07C,
                stringHex: 0xB8BB26,
                commentHex: 0x928374,
                numberHex: 0xD3869B,
                attributeHex: 0xFE8019,
                operatorHex: 0x83A598
            )

        case .zedOneDark:
            return ThemePalette(
                id: .zedOneDark,
                isDark: true,
                backgroundHex: 0x21252B,
                sidebarBackgroundHex: 0x181A1F,
                tabBarBackgroundHex: 0x16181D,
                activeTabBackgroundHex: 0x282C34,
                statusBarBackgroundHex: 0x16181D,
                gutterBackgroundHex: 0x21252B,
                borderHex: 0x2E3440,
                activeLineBackgroundHex: 0x292E38,
                selectionBackgroundHex: 0x3A4354,
                cursorHex: 0x528BFF,
                primaryTextHex: 0xECEFF4,
                secondaryTextHex: 0xABB2BF,
                mutedTextHex: 0x6B7280,
                hoverBackgroundHex: 0x262B33,
                pillBackgroundHex: 0x2B3A4E,
                pillTextHex: 0x79C0FF,
                plainTextHex: 0xABB2BF,
                gutterTextHex: 0x4B5263,
                gutterActiveTextHex: 0xC8CCD4,
                keywordHex: 0xC678DD,
                typeNameHex: 0xE5C07B,
                functionHex: 0x61AFEF,
                stringHex: 0x98C379,
                commentHex: 0x858E9E,
                numberHex: 0xD19A66,
                attributeHex: 0xE06C75,
                operatorHex: 0x56B6C2
            )

        case .zedGruvboxLight:
            return ThemePalette(
                id: .zedGruvboxLight,
                isDark: false,
                backgroundHex: 0xFBF1C7,
                sidebarBackgroundHex: 0xEBDBB2,
                tabBarBackgroundHex: 0xE4D3A5,
                activeTabBackgroundHex: 0xFBF1C7,
                statusBarBackgroundHex: 0xE4D3A5,
                gutterBackgroundHex: 0xFBF1C7,
                borderHex: 0xD5C4A1,
                activeLineBackgroundHex: 0xF2E5BC,
                selectionBackgroundHex: 0xC9B996,
                cursorHex: 0x076678,
                primaryTextHex: 0x282828,
                secondaryTextHex: 0x504945,
                mutedTextHex: 0x7C6F64,
                hoverBackgroundHex: 0xDFD0A5,
                pillBackgroundHex: 0xB5D4D8,
                pillTextHex: 0x076678,
                plainTextHex: 0x282828,
                gutterTextHex: 0x928374,
                gutterActiveTextHex: 0x3C3836,
                keywordHex: 0x9D0006,
                typeNameHex: 0xB57614,
                functionHex: 0x076678,
                stringHex: 0x79740E,
                commentHex: 0x928374,
                numberHex: 0x8F3F71,
                attributeHex: 0xAF3A03,
                operatorHex: 0x427B58
            )

        case .zedOneLight:
            return ThemePalette(
                id: .zedOneLight,
                isDark: false,
                backgroundHex: 0xFFFFFF,
                sidebarBackgroundHex: 0xF0F2F5,
                tabBarBackgroundHex: 0xE8EBF0,
                activeTabBackgroundHex: 0xFFFFFF,
                statusBarBackgroundHex: 0xE8EBF0,
                gutterBackgroundHex: 0xFFFFFF,
                borderHex: 0xD8DCE3,
                activeLineBackgroundHex: 0xF4F6FA,
                selectionBackgroundHex: 0xD5E2F6,
                cursorHex: 0x4078F2,
                primaryTextHex: 0x24292F,
                secondaryTextHex: 0x57606A,
                mutedTextHex: 0x8C959F,
                hoverBackgroundHex: 0xE4E7EC,
                pillBackgroundHex: 0xDCE8FC,
                pillTextHex: 0x1B5BD6,
                plainTextHex: 0x383A42,
                gutterTextHex: 0x9D9D9F,
                gutterActiveTextHex: 0x383A42,
                keywordHex: 0xA626A4,
                typeNameHex: 0x986500,
                functionHex: 0x4078F2,
                stringHex: 0x357D38,
                commentHex: 0x707680,
                numberHex: 0x986801,
                attributeHex: 0xE45649,
                operatorHex: 0x0184BC
            )

        case .tokyoNight:
            return ThemePalette(
                id: .tokyoNight,
                isDark: true,
                backgroundHex: 0x1F2335,
                sidebarBackgroundHex: 0x16161E,
                tabBarBackgroundHex: 0x13141B,
                activeTabBackgroundHex: 0x292E42,
                statusBarBackgroundHex: 0x13141B,
                gutterBackgroundHex: 0x1F2335,
                borderHex: 0x292E42,
                activeLineBackgroundHex: 0x292E42,
                selectionBackgroundHex: 0x33467C,
                cursorHex: 0x7AA2F7,
                primaryTextHex: 0xC0CAF5,
                secondaryTextHex: 0x9AA5CE,
                mutedTextHex: 0x565F89,
                hoverBackgroundHex: 0x24283B,
                pillBackgroundHex: 0x283457,
                pillTextHex: 0x7AA2F7,
                plainTextHex: 0xC0CAF5,
                gutterTextHex: 0x444B6A,
                gutterActiveTextHex: 0xA9B1D6,
                keywordHex: 0xBB9AF7,
                typeNameHex: 0xE0AF68,
                functionHex: 0x7AA2F7,
                stringHex: 0x9ECE6A,
                commentHex: 0x565F89,
                numberHex: 0xFF9E64,
                attributeHex: 0xF7768E,
                operatorHex: 0x7DCFFF
            )

        case .tokyoNightLight:
            return ThemePalette(
                id: .tokyoNightLight,
                isDark: false,
                backgroundHex: 0xE1E2E7,
                sidebarBackgroundHex: 0xD5D6DB,
                tabBarBackgroundHex: 0xCBCCD1,
                activeTabBackgroundHex: 0xE1E2E7,
                statusBarBackgroundHex: 0xCBCCD1,
                gutterBackgroundHex: 0xE1E2E7,
                borderHex: 0xC4C8DA,
                activeLineBackgroundHex: 0xD9DAE0,
                selectionBackgroundHex: 0xB6BFE2,
                cursorHex: 0x2E7DE9,
                primaryTextHex: 0x3760BF,
                secondaryTextHex: 0x4C505E,
                mutedTextHex: 0x6E738D,
                hoverBackgroundHex: 0xCCCDD3,
                pillBackgroundHex: 0xC9D5EE,
                pillTextHex: 0x2E7DE9,
                plainTextHex: 0x3760BF,
                gutterTextHex: 0x8990B3,
                gutterActiveTextHex: 0x3760BF,
                keywordHex: 0x9854F1,
                typeNameHex: 0x8C6C3E,
                functionHex: 0x2E7DE9,
                stringHex: 0x587539,
                commentHex: 0x848CB5,
                numberHex: 0xB15C00,
                attributeHex: 0xF52A65,
                operatorHex: 0x007197
            )

        case .catppuccinMocha:
            return ThemePalette(
                id: .catppuccinMocha,
                isDark: true,
                backgroundHex: 0x1E1E2E,
                sidebarBackgroundHex: 0x151521,
                tabBarBackgroundHex: 0x11111B,
                activeTabBackgroundHex: 0x262638,
                statusBarBackgroundHex: 0x11111B,
                gutterBackgroundHex: 0x1E1E2E,
                borderHex: 0x313244,
                activeLineBackgroundHex: 0x262637,
                selectionBackgroundHex: 0x45475A,
                cursorHex: 0x89B4FA,
                primaryTextHex: 0xCDD6F4,
                secondaryTextHex: 0xBAC2DE,
                mutedTextHex: 0x6C7086,
                hoverBackgroundHex: 0x2A2B3D,
                pillBackgroundHex: 0x2E3B59,
                pillTextHex: 0x89B4FA,
                plainTextHex: 0xCDD6F4,
                gutterTextHex: 0x585B70,
                gutterActiveTextHex: 0xCDD6F4,
                keywordHex: 0xCBA6F7,
                typeNameHex: 0xF9E2AF,
                functionHex: 0x89B4FA,
                stringHex: 0xA6E3A1,
                commentHex: 0x6C7086,
                numberHex: 0xFAB387,
                attributeHex: 0xF38BA8,
                operatorHex: 0x94E2D5
            )

        case .catppuccinLatte:
            return ThemePalette(
                id: .catppuccinLatte,
                isDark: false,
                backgroundHex: 0xEFF1F5,
                sidebarBackgroundHex: 0xE6E9EF,
                tabBarBackgroundHex: 0xDCE0E8,
                activeTabBackgroundHex: 0xEFF1F5,
                statusBarBackgroundHex: 0xDCE0E8,
                gutterBackgroundHex: 0xEFF1F5,
                borderHex: 0xCCD0DA,
                activeLineBackgroundHex: 0xE6E9EF,
                selectionBackgroundHex: 0xBCC0CC,
                cursorHex: 0x1E66F5,
                primaryTextHex: 0x4C4F69,
                secondaryTextHex: 0x5C5F77,
                mutedTextHex: 0x7C7F93,
                hoverBackgroundHex: 0xDCE0E8,
                pillBackgroundHex: 0xD3DEFA,
                pillTextHex: 0x1E66F5,
                plainTextHex: 0x4C4F69,
                gutterTextHex: 0x9CA0B0,
                gutterActiveTextHex: 0x4C4F69,
                keywordHex: 0x8839EF,
                typeNameHex: 0xDF8E1D,
                functionHex: 0x1E66F5,
                stringHex: 0x40A02B,
                commentHex: 0x8C8FA1,
                numberHex: 0xFE640B,
                attributeHex: 0xD20F39,
                operatorHex: 0x179299
            )

        case .githubDarkDimmed:
            return ThemePalette(
                id: .githubDarkDimmed,
                isDark: true,
                backgroundHex: 0x22272E,
                sidebarBackgroundHex: 0x181C22,
                tabBarBackgroundHex: 0x15191F,
                activeTabBackgroundHex: 0x2D333B,
                statusBarBackgroundHex: 0x15191F,
                gutterBackgroundHex: 0x22272E,
                borderHex: 0x373E47,
                activeLineBackgroundHex: 0x2A3038,
                selectionBackgroundHex: 0x3A4A5E,
                cursorHex: 0x539BF5,
                primaryTextHex: 0xADBAC7,
                secondaryTextHex: 0x909DAB,
                mutedTextHex: 0x636E7B,
                hoverBackgroundHex: 0x2D333B,
                pillBackgroundHex: 0x293D57,
                pillTextHex: 0x6CB6FF,
                plainTextHex: 0xADBAC7,
                gutterTextHex: 0x545D68,
                gutterActiveTextHex: 0xCDD9E5,
                keywordHex: 0xF47067,
                typeNameHex: 0xF69D50,
                functionHex: 0xDCBDFB,
                stringHex: 0x96D0FF,
                commentHex: 0x768390,
                numberHex: 0x6CB6FF,
                attributeHex: 0xF47067,
                operatorHex: 0x6CB6FF
            )

        case .githubLight:
            return ThemePalette(
                id: .githubLight,
                isDark: false,
                backgroundHex: 0xFFFFFF,
                sidebarBackgroundHex: 0xF6F8FA,
                tabBarBackgroundHex: 0xEEF1F4,
                activeTabBackgroundHex: 0xFFFFFF,
                statusBarBackgroundHex: 0xEEF1F4,
                gutterBackgroundHex: 0xFFFFFF,
                borderHex: 0xD0D7DE,
                activeLineBackgroundHex: 0xF6F8FA,
                selectionBackgroundHex: 0xC8E1FF,
                cursorHex: 0x0969DA,
                primaryTextHex: 0x24292F,
                secondaryTextHex: 0x57606A,
                mutedTextHex: 0x6E7781,
                hoverBackgroundHex: 0xEAEEF2,
                pillBackgroundHex: 0xDDF4FF,
                pillTextHex: 0x0969DA,
                plainTextHex: 0x24292F,
                gutterTextHex: 0x8C959F,
                gutterActiveTextHex: 0x24292F,
                keywordHex: 0xCF222E,
                typeNameHex: 0x953800,
                functionHex: 0x8250DF,
                stringHex: 0x0A3069,
                commentHex: 0x6E7781,
                numberHex: 0x0550AE,
                attributeHex: 0xCF222E,
                operatorHex: 0x0550AE
            )

        case .parchmentLight:
            return ThemePalette(
                id: .parchmentLight,
                isDark: false,
                backgroundHex: 0xFAF9F5,
                sidebarBackgroundHex: 0xF2F0E8,
                tabBarBackgroundHex: 0xEBE8DE,
                activeTabBackgroundHex: 0xFFFFFF,
                statusBarBackgroundHex: 0xEBE8DE,
                gutterBackgroundHex: 0xFAF9F5,
                borderHex: 0xE5E4E1,
                activeLineBackgroundHex: 0xF3F1EA,
                selectionBackgroundHex: 0xEEDBD2,
                cursorHex: 0xB65533,
                primaryTextHex: 0x141413,
                secondaryTextHex: 0x4A4741,
                mutedTextHex: 0x6B6860,
                hoverBackgroundHex: 0xEEEEEA,
                pillBackgroundHex: 0xF0E2DA,
                pillTextHex: 0x9E4425,
                plainTextHex: 0x141413,
                gutterTextHex: 0x9B978E,
                gutterActiveTextHex: 0x3E3B35,
                keywordHex: 0xB65533,
                typeNameHex: 0x8A5D1F,
                functionHex: 0x2B5B84,
                stringHex: 0x466B4D,
                commentHex: 0x7F7B72,
                numberHex: 0x9E4425,
                attributeHex: 0x7A4E82,
                operatorHex: 0x2D6A68
            )

        case .terracottaDark:
            return ThemePalette(
                id: .terracottaDark,
                isDark: true,
                backgroundHex: 0x1C1B19,
                sidebarBackgroundHex: 0x151412,
                tabBarBackgroundHex: 0x12110F,
                activeTabBackgroundHex: 0x262522,
                statusBarBackgroundHex: 0x12110F,
                gutterBackgroundHex: 0x1C1B19,
                borderHex: 0x2E2D2B,
                activeLineBackgroundHex: 0x242320,
                selectionBackgroundHex: 0x493128,
                cursorHex: 0xD97757,
                primaryTextHex: 0xF2EFE9,
                secondaryTextHex: 0xCFCAC0,
                mutedTextHex: 0xA39E93,
                hoverBackgroundHex: 0x2A2927,
                pillBackgroundHex: 0x3A2A23,
                pillTextHex: 0xE58B6D,
                plainTextHex: 0xF2EFE9,
                gutterTextHex: 0x6E6A61,
                gutterActiveTextHex: 0xDFDAD0,
                keywordHex: 0xD97757,
                typeNameHex: 0xE5C07B,
                functionHex: 0x8AB4D0,
                stringHex: 0x9AB88E,
                commentHex: 0x858076,
                numberHex: 0xE58B6D,
                attributeHex: 0xC89ECA,
                operatorHex: 0x80B5A9
            )

        case .porcelainLight:
            return ThemePalette(
                id: .porcelainLight,
                isDark: false,
                backgroundHex: 0xFFFFFF,
                sidebarBackgroundHex: 0xF5F5F7,
                tabBarBackgroundHex: 0xECECEF,
                activeTabBackgroundHex: 0xFFFFFF,
                statusBarBackgroundHex: 0xECECEF,
                gutterBackgroundHex: 0xFFFFFF,
                borderHex: 0xE2E2E7,
                activeLineBackgroundHex: 0xF4F7FC,
                selectionBackgroundHex: 0xCCE2FF,
                cursorHex: 0x007AFF,
                primaryTextHex: 0x1D1D1F,
                secondaryTextHex: 0x515154,
                mutedTextHex: 0x75757A,
                hoverBackgroundHex: 0xE8E8ED,
                pillBackgroundHex: 0xE3EFFF,
                pillTextHex: 0x005EC4,
                plainTextHex: 0x1D1D1F,
                gutterTextHex: 0x98989D,
                gutterActiveTextHex: 0x1D1D1F,
                keywordHex: 0xAD3DA4,
                typeNameHex: 0x3E8087,
                functionHex: 0x0F68A0,
                stringHex: 0xC41A16,
                commentHex: 0x6C7986,
                numberHex: 0x1C00CF,
                attributeHex: 0x804FB8,
                operatorHex: 0x4B5563
            )

        case .graphiteDark:
            return ThemePalette(
                id: .graphiteDark,
                isDark: true,
                backgroundHex: 0x1E1E20,
                sidebarBackgroundHex: 0x161618,
                tabBarBackgroundHex: 0x121214,
                activeTabBackgroundHex: 0x28282B,
                statusBarBackgroundHex: 0x121214,
                gutterBackgroundHex: 0x1E1E20,
                borderHex: 0x323236,
                activeLineBackgroundHex: 0x26262A,
                selectionBackgroundHex: 0x244369,
                cursorHex: 0x0A84FF,
                primaryTextHex: 0xF5F5F7,
                secondaryTextHex: 0xC4C4CA,
                mutedTextHex: 0x8A8A93,
                hoverBackgroundHex: 0x2A2A2E,
                pillBackgroundHex: 0x1C3554,
                pillTextHex: 0x6CB4FF,
                plainTextHex: 0xE5E5EA,
                gutterTextHex: 0x5E5E66,
                gutterActiveTextHex: 0xE5E5EA,
                keywordHex: 0xFC5FA3,
                typeNameHex: 0xD0A8FF,
                functionHex: 0x5DD8FF,
                stringHex: 0xFC6A5D,
                commentHex: 0x7F8A96,
                numberHex: 0xD0BF69,
                attributeHex: 0xFD8F3F,
                operatorHex: 0x67B7A4
            )
        }
    }
}

// MARK: - Cached NSColor Palette

@MainActor
struct ResolvedThemeColors {
    let palette: ThemePalette
    let background: NSColor
    let sidebarBackground: NSColor
    let tabBarBackground: NSColor
    let activeTabBackground: NSColor
    let statusBarBackground: NSColor
    let gutterBackground: NSColor
    let border: NSColor

    let activeLineBackground: NSColor
    let selectionBackground: NSColor
    let cursor: NSColor

    let primaryText: NSColor
    let secondaryText: NSColor
    let mutedText: NSColor
    let hoverBackground: NSColor
    let pillBackground: NSColor
    let pillText: NSColor

    let plainText: NSColor
    let gutterText: NSColor
    let gutterActiveText: NSColor

    let keyword: NSColor
    let typeName: NSColor
    let function: NSColor
    let string: NSColor
    let comment: NSColor
    let number: NSColor
    let attribute: NSColor
    let operatorColor: NSColor

    let tokenColorLookup: [UInt32: NSColor]

    init(palette: ThemePalette) {
        self.palette = palette
        self.background = NSColor(hex: palette.backgroundHex)
        self.sidebarBackground = NSColor(hex: palette.sidebarBackgroundHex)
        self.tabBarBackground = NSColor(hex: palette.tabBarBackgroundHex)
        self.activeTabBackground = NSColor(hex: palette.activeTabBackgroundHex)
        self.statusBarBackground = NSColor(hex: palette.statusBarBackgroundHex)
        self.gutterBackground = NSColor(hex: palette.gutterBackgroundHex)
        self.border = NSColor(hex: palette.borderHex)

        self.activeLineBackground = NSColor(hex: palette.activeLineBackgroundHex)
        self.selectionBackground = NSColor(hex: palette.selectionBackgroundHex)
        self.cursor = NSColor(hex: palette.cursorHex)

        self.primaryText = NSColor(hex: palette.primaryTextHex)
        self.secondaryText = NSColor(hex: palette.secondaryTextHex)
        self.mutedText = NSColor(hex: palette.mutedTextHex)
        self.hoverBackground = NSColor(hex: palette.hoverBackgroundHex)
        self.pillBackground = NSColor(hex: palette.pillBackgroundHex)
        self.pillText = NSColor(hex: palette.pillTextHex)

        self.plainText = NSColor(hex: palette.plainTextHex)
        self.gutterText = NSColor(hex: palette.gutterTextHex)
        self.gutterActiveText = NSColor(hex: palette.gutterActiveTextHex)

        self.keyword = NSColor(hex: palette.keywordHex)
        self.typeName = NSColor(hex: palette.typeNameHex)
        self.function = NSColor(hex: palette.functionHex)
        self.string = NSColor(hex: palette.stringHex)
        self.comment = NSColor(hex: palette.commentHex)
        self.number = NSColor(hex: palette.numberHex)
        self.attribute = NSColor(hex: palette.attributeHex)
        self.operatorColor = NSColor(hex: palette.operatorHex)

        self.tokenColorLookup = Dictionary(
            [
                (palette.plainTextHex, plainText),
                (palette.keywordHex, keyword),
                (palette.typeNameHex, typeName),
                (palette.functionHex, function),
                (palette.stringHex, string),
                (palette.commentHex, comment),
                (palette.numberHex, number),
                (palette.attributeHex, attribute),
                (palette.operatorHex, operatorColor)
            ],
            uniquingKeysWith: { first, _ in first }
        )
    }
}

enum EditorFontWeight: String, CaseIterable, Identifiable, Sendable {
    case light = "light"
    case regular = "regular"
    case medium = "medium"

    var id: String { rawValue }

    var nsWeight: NSFont.Weight {
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        }
    }

    var numericValue: Int {
        switch self {
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        }
    }
}

enum EditorLineHeightPreset: String, CaseIterable, Identifiable, Sendable {
    case standard = "standard"
    case comfortable = "comfortable"
    case relaxed = "relaxed"

    var id: String { rawValue }

    /// Matches Zed's `buffer_line_height` design:
    /// - Standard (~1.35): crisp, denser code layout that still fits CJK cleanly
    /// - Comfortable (1.618): Zed's default golden-ratio reading rhythm
    /// - Relaxed (1.80): airy spacing for long reading sessions
    var multiplier: CGFloat {
        switch self {
        case .standard: return 1.35
        case .comfortable: return 1.618
        case .relaxed: return 1.80
        }
    }

    static func matching(multiplier: CGFloat, tolerance: CGFloat = 0.025) -> EditorLineHeightPreset? {
        allCases.first { abs($0.multiplier - multiplier) <= tolerance }
    }
}

// MARK: - Theme & Font Manager

@MainActor
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()
    static let defaultEditorSize: CGFloat = 14
    static let defaultTerminalSize: CGFloat = 13
    /// Zed's default golden-ratio comfortable line height (relative to font point size).
    static let defaultLineHeight: CGFloat = EditorLineHeightPreset.comfortable.multiplier
    static let minLineHeightMultiplier: CGFloat = 1.15
    static let maxLineHeightMultiplier: CGFloat = 2.20
    private static let legacyDefaultLineHeight: CGFloat = 1.38
    private static let currentLineHeightMetricsVersion = 2

    static let editorialSansDisplayName = "Editorial Sans"
    private static let legacyEditorialSansDisplayName = "Claude Sans"
    static let systemUIDisplayName = "System UI"
    static let defaultAIChatFontSize: CGFloat = 14

    private enum Keys {
        static let themeID = "swiftflash.themeID"
        static let appearanceMode = "swiftflash.appearanceMode"
        static let activeThemePluginID = "swiftflash.activeThemePluginID"
        static let editorFontFamily = "swiftflash.editorFontFamily"
        static let editorFontWeight = "swiftflash.editorFontWeight"
        static let enableFontLigatures = "swiftflash.enableFontLigatures"
        static let italicComments = "swiftflash.italicComments"
        static let uiFontFamily = "swiftflash.uiFontFamily"
        static let editorFontSize = "swiftflash.editorFontSize"
        static let terminalFontSize = "swiftflash.terminalFontSize"
        static let lineHeightMultiplier = "swiftflash.lineHeightMultiplier"
        static let lineHeightMetricsVersion = "swiftflash.lineHeightMetricsVersion"
        static let uiFontSize = "swiftflash.uiFontSize"
        static let aiChatFontFamily = "swiftflash.aiChatFontFamily"
        static let aiChatFontSize = "swiftflash.aiChatFontSize"
        static let formatOnSave = "swiftflash.formatOnSave"
        static let autoSaveMode = "swiftflash.autoSaveMode"
        static let autoSaveDelay = "swiftflash.autoSaveDelay"
        static let showInvisibleCharacters = "swiftflash.showInvisibleCharacters"
        static let showBreadcrumbs = "swiftflash.showBreadcrumbs"
        static let showPerformanceStats = "swiftflash.showPerformanceStats"
        static let windowLayoutStyle = "swiftflash.windowLayoutStyle"
    }

    private static let preferredFontOrder = [
        "Lilex",
        "Zed Mono",
        "JetBrains Mono",
        "SF Mono",
        "Berkeley Mono",
        "Maple Mono",
        "Fira Code",
        "Cascadia Code",
        "IBM Plex Mono",
        "Iosevka",
        "Hack",
        "Menlo",
        "Monaco",
        "System Monospace",
        "Courier New"
    ]

    private static let preferredUIFontOrder = [
        "Helvetica Neue",
        "PingFang SC",
        "Avenir Next"
    ]

    private static var hasRegisteredLocalExtraFonts = false

    private static func registerLocalExtraFonts() {
        guard !hasRegisteredLocalExtraFonts else { return }
        hasRegisteredLocalExtraFonts = true

        // Register the bundled faces for this process only. Respect installed versions.
        for face in ["Lilex-Regular", "Lilex-Italic"] {
            if NSFont(name: face, size: 14) == nil,
               let url = Bundle.module.url(forResource: face, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }

        var candidateDirs: [URL] = []
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidateDirs.append(appSupport.appendingPathComponent("SwiftFlash/Fonts", isDirectory: true))
        }
        candidateDirs.append(URL(fileURLWithPath: "/Applications/Claude.app/Contents/Resources/fonts", isDirectory: true))

        let fm = FileManager.default
        for dir in candidateDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for fileURL in files {
                let ext = fileURL.pathExtension.lowercased()
                guard ext == "ttf" || ext == "otf" else { continue }
                CTFontManagerRegisterFontsForURL(fileURL as CFURL, .process, nil)
            }
        }
    }

    private static func fontManagerWeight(for weight: NSFont.Weight) -> Int {
        switch weight {
        case .ultraLight, .thin: return 2
        case .light: return 3
        case .regular: return 5
        case .medium: return 6
        case .semibold: return 8
        case .bold: return 9
        case .heavy, .black: return 11
        default: return 5
        }
    }

    private static func resolveNSFont(family: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont? {
        let fmWeight = fontManagerWeight(for: weight)
        let fontManager = NSFontManager.shared

        if family == "SF Mono" || family == "System Monospace" {
            return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        }

        if family == editorialSansDisplayName || family == legacyEditorialSansDisplayName {
            if let anthropic = fontManager.font(withFamily: "Anthropic Sans", traits: [], weight: fmWeight, size: size) {
                return anthropic
            }
            return NSFont(name: "AnthropicSansVariable-TextRegular", size: size)
        }

        if let byFamily = fontManager.font(withFamily: family, traits: [], weight: fmWeight, size: size) {
            return byFamily
        }
        return NSFont(name: family, size: size)
    }

    static func isFontAvailable(_ family: String) -> Bool {
        if family == "System Monospace" || family == "SF Mono" || family == systemUIDisplayName {
            return true
        }
        return resolveNSFont(family: family, size: 13) != nil
    }

    @Published var appearanceMode: AppearanceMode {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
        }
    }

    @Published var currentThemeID: ThemeID {
        didSet {
            if activeThemePluginID == nil {
                resolvedColors = ResolvedThemeColors(palette: ThemePalette.palette(for: currentThemeID))
            }
            UserDefaults.standard.set(currentThemeID.rawValue, forKey: Keys.themeID)
        }
    }

    @Published var activeThemePluginID: String? {
        didSet {
            UserDefaults.standard.set(activeThemePluginID, forKey: Keys.activeThemePluginID)
            refreshResolvedColors()
        }
    }

    @Published private(set) var installedPluginThemes: [InstalledPluginTheme] = []

    var activeThemeCacheKey: String {
        if let pluginID = activeThemePluginID {
            return "plugin:\(pluginID)"
        }
        return "builtin:\(currentThemeID.rawValue)"
    }

    @Published var editorFontFamily: String {
        didSet {
            UserDefaults.standard.set(editorFontFamily, forKey: Keys.editorFontFamily)
        }
    }

    @Published var editorFontWeight: EditorFontWeight {
        didSet {
            UserDefaults.standard.set(editorFontWeight.rawValue, forKey: Keys.editorFontWeight)
        }
    }

    @Published var enableFontLigatures: Bool {
        didSet {
            UserDefaults.standard.set(enableFontLigatures, forKey: Keys.enableFontLigatures)
        }
    }

    @Published var italicComments: Bool {
        didSet {
            UserDefaults.standard.set(italicComments, forKey: Keys.italicComments)
        }
    }

    @Published var uiFontFamily: String {
        didSet {
            UserDefaults.standard.set(uiFontFamily, forKey: Keys.uiFontFamily)
        }
    }

    @Published var editorFontSize: CGFloat {
        didSet {
            let clamped = min(max(editorFontSize, 10), 24)
            if clamped != editorFontSize {
                editorFontSize = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Keys.editorFontSize)
        }
    }

    @Published var terminalFontSize: CGFloat {
        didSet {
            let clamped = min(max(terminalFontSize, 10), 24)
            if clamped != terminalFontSize {
                terminalFontSize = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Keys.terminalFontSize)
        }
    }

    @Published var lineHeightMultiplier: CGFloat {
        didSet {
            let clamped = min(max(lineHeightMultiplier, Self.minLineHeightMultiplier), Self.maxLineHeightMultiplier)
            if clamped != lineHeightMultiplier {
                lineHeightMultiplier = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Keys.lineHeightMultiplier)
        }
    }

    @Published var uiFontSize: CGFloat {
        didSet {
            let clamped = min(max(uiFontSize, 11), 16)
            if clamped != uiFontSize {
                uiFontSize = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Keys.uiFontSize)
        }
    }

    @Published var aiChatFontFamily: String {
        didSet {
            UserDefaults.standard.set(aiChatFontFamily, forKey: Keys.aiChatFontFamily)
        }
    }

    @Published var aiChatFontSize: CGFloat {
        didSet {
            let clamped = min(max(aiChatFontSize, 10), 22)
            if clamped != aiChatFontSize {
                aiChatFontSize = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Keys.aiChatFontSize)
        }
    }

    @Published var editing = EditingPreferences.load(from: .standard) {
        didSet {
            if let data = try? JSONEncoder().encode(editing) {
                UserDefaults.standard.set(data, forKey: "swiftflash.editing")
            }
        }
    }

    @Published var formatOnSave: Bool {
        didSet {
            UserDefaults.standard.set(formatOnSave, forKey: Keys.formatOnSave)
        }
    }

    @Published var autoSaveMode: AutoSaveMode {
        didSet {
            UserDefaults.standard.set(autoSaveMode.rawValue, forKey: Keys.autoSaveMode)
        }
    }

    @Published var autoSaveDelay: Double {
        didSet {
            let clamped = min(max(autoSaveDelay, 0.5), 30.0)
            if clamped != autoSaveDelay {
                autoSaveDelay = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Keys.autoSaveDelay)
        }
    }

    @Published var showInvisibleCharacters: Bool {
        didSet {
            UserDefaults.standard.set(showInvisibleCharacters, forKey: Keys.showInvisibleCharacters)
        }
    }

    @Published var showBreadcrumbs: Bool {
        didSet {
            UserDefaults.standard.set(showBreadcrumbs, forKey: Keys.showBreadcrumbs)
        }
    }

    @Published var showPerformanceStats: Bool {
        didSet {
            UserDefaults.standard.set(showPerformanceStats, forKey: Keys.showPerformanceStats)
        }
    }

    @Published var windowLayoutStyle: WindowLayoutStyle {
        didSet {
            UserDefaults.standard.set(windowLayoutStyle.rawValue, forKey: Keys.windowLayoutStyle)
        }
    }

    private(set) var resolvedColors: ResolvedThemeColors

    /// Keep code fonts first in the shortcuts, but retain proportional fonts in the picker.
    lazy var availableMonospacedFonts: [String] = {
        let fontManager = NSFontManager.shared
        var fontList: [String] = []
        var seen = Set<String>()

        for candidate in Self.preferredFontOrder {
            if Self.isFontAvailable(candidate), seen.insert(candidate).inserted {
                fontList.append(candidate)
            }
        }

        // Fixed-pitch families next
        let fixedPitchPostScriptNames = fontManager.availableFontNames(with: .fixedPitchFontMask) ?? []
        var fixedFamilies = Set<String>()
        for psName in fixedPitchPostScriptNames {
            if let family = NSFont(name: psName, size: 13)?.familyName, !family.hasPrefix(".") {
                fixedFamilies.insert(family)
            }
        }
        for family in fixedFamilies.sorted() where seen.insert(family).inserted {
            fontList.append(family)
        }

        if Self.isFontAvailable(Self.editorialSansDisplayName), seen.insert(Self.editorialSansDisplayName).inserted {
            fontList.append(Self.editorialSansDisplayName)
        }
        // Remaining visible system/registered font families
        for family in fontManager.availableFontFamilies.sorted() where !family.hasPrefix(".") {
            if seen.insert(family).inserted {
                fontList.append(family)
            }
        }
        return fontList
    }()

    lazy var availableUIFonts: [String] = {
        let fontManager = NSFontManager.shared
        var fontList: [String] = [Self.systemUIDisplayName]
        var seen = Set<String>([Self.systemUIDisplayName])

        if Self.isFontAvailable(Self.editorialSansDisplayName), seen.insert(Self.editorialSansDisplayName).inserted {
            fontList.append(Self.editorialSansDisplayName)
        }
        for candidate in Self.preferredUIFontOrder {
            if Self.isFontAvailable(candidate), seen.insert(candidate).inserted {
                fontList.append(candidate)
            }
        }
        for family in fontManager.availableFontFamilies.sorted() where !family.hasPrefix(".") {
            if seen.insert(family).inserted {
                fontList.append(family)
            }
        }
        return fontList
    }()

    var palette: ThemePalette {
        resolvedColors.palette
    }

    var editorFont: NSFont {
        editorFont(size: editorFontSize)
    }

    func editorFont(size: CGFloat, weight: EditorFontWeight? = nil, ligatures: Bool? = nil) -> NSFont {
        let effectiveWeight = (weight ?? editorFontWeight).nsWeight
        let effectiveLigatures = ligatures ?? enableFontLigatures
        let base: NSFont
        if editorFontFamily == "System Monospace" || editorFontFamily == "SF Mono" {
            base = NSFont.monospacedSystemFont(ofSize: size, weight: effectiveWeight)
        } else {
            base = Self.resolveNSFont(family: editorFontFamily, size: size, weight: effectiveWeight)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: effectiveWeight)
        }
        return Self.applyingLigatureFeature(to: base, enabled: effectiveLigatures)
    }

    /// Returns a true italic variant of the current editor font if the font family provides one.
    /// Avoids synthetic obliquing when a font lacks a native italic face.
    func editorItalicFont(size: CGFloat? = nil) -> NSFont? {
        let base = editorFont(size: size ?? editorFontSize)
        let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        guard NSFontManager.shared.traits(of: converted).contains(.italicFontMask) else {
            return nil
        }
        return Self.applyingLigatureFeature(to: converted, enabled: enableFontLigatures)
    }

    /// Shared typing attributes for the code editor (font, foreground color, ligatures).
    func editorTypingAttributes(foregroundColor: NSColor? = nil) -> [NSAttributedString.Key: Any] {
        [
            .font: editorFont,
            .foregroundColor: foregroundColor ?? resolvedColors.plainText,
            .ligature: enableFontLigatures ? 1 : 0
        ]
    }

    /// Computes the pixel-aligned uniform line height matching `TextLayoutManager.currentUniformLineMetrics()`.
    func computedLineHeight(for font: NSFont? = nil, multiplier: CGFloat? = nil) -> CGFloat {
        let resolvedFont = font ?? editorFont
        let resolvedMult = multiplier ?? lineHeightMultiplier
        let ctFont = resolvedFont as CTFont
        let glyphHeight = CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont)
        return max(ceil(glyphHeight + 1.0), (resolvedFont.pointSize * resolvedMult).rounded())
    }

    /// Resolves a crisp monospaced-digit font for line numbers that harmonizes with the active editor font.
    func gutterFont(editorSize: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let size = max(10, editorSize)
        let candidate = editorFont(size: size, ligatures: false)
        if candidate.isFixedPitch {
            let base: NSFont
            if editorFontFamily == "System Monospace" || editorFontFamily == "SF Mono" {
                base = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            } else {
                base = Self.resolveNSFont(family: editorFontFamily, size: size, weight: weight) ?? candidate
            }
            return Self.applyingMonospacedDigitsFeature(to: base)
        }
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    private static func applyingLigatureFeature(to font: NSFont, enabled: Bool) -> NSFont {
        let features: [[NSFontDescriptor.FeatureKey: Int]] = [
            [
                .typeIdentifier: kContextualAlternatesType,
                .selectorIdentifier: enabled ? kContextualAlternatesOnSelector : kContextualAlternatesOffSelector
            ],
            [
                .typeIdentifier: kLigaturesType,
                .selectorIdentifier: enabled ? kCommonLigaturesOnSelector : kCommonLigaturesOffSelector
            ]
        ]
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: features])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    private static func applyingMonospacedDigitsFeature(to font: NSFont) -> NSFont {
        let features: [[NSFontDescriptor.FeatureKey: Int]] = [
            [
                .typeIdentifier: kNumberSpacingType,
                .selectorIdentifier: kMonospacedNumbersSelector
            ]
        ]
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: features])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    static func migrateLegacyLineHeight(_ legacy: CGFloat) -> CGFloat {
        if abs(legacy - legacyDefaultLineHeight) < 0.015 {
            return defaultLineHeight
        }
        let scaled = ((legacy * 1.18) * 100.0).rounded() / 100.0
        return min(max(scaled, minLineHeightMultiplier), maxLineHeightMultiplier)
    }

    func terminalFont(size: CGFloat) -> NSFont {
        let candidate = editorFont(size: size, weight: .regular, ligatures: false)
        if candidate.isFixedPitch {
            return candidate
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func editorSwiftUIFont(size: CGFloat) -> Font {
        Font(editorFont(size: size))
    }

    var uiHeaderFontSize: CGFloat { max(12, uiFontSize - 1.0) }
    var uiCompactFontSize: CGFloat { max(11, uiFontSize - 2.0) }
    var uiMetaFontSize: CGFloat { max(10.5, uiFontSize - 2.5) }

    /// Derives a balanced SF Symbol point size from its neighboring text size.
    static func iconSize(forFontSize fontSize: CGFloat, ratio: CGFloat = 1.08, minimum: CGFloat = 10) -> CGFloat {
        max(minimum, (fontSize * ratio).rounded(.toNearestOrAwayFromZero))
    }

    func uiIconSize(ratio: CGFloat = 1.08, minimum: CGFloat = 10) -> CGFloat {
        Self.iconSize(forFontSize: uiFontSize, ratio: ratio, minimum: minimum)
    }

    func uiNSFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        if uiFontFamily == Self.systemUIDisplayName {
            return NSFont.systemFont(ofSize: size, weight: weight)
        }
        return Self.resolveNSFont(family: uiFontFamily, size: size, weight: weight) ?? NSFont.systemFont(ofSize: size, weight: weight)
    }

    func uiSwiftUIFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        Self.makeSwiftUIFont(family: uiFontFamily, size: size, weight: weight)
    }

    func aiChatSwiftUIFont(size: CGFloat? = nil, weight: Font.Weight = .regular) -> Font {
        Self.makeSwiftUIFont(family: aiChatFontFamily, size: size ?? aiChatFontSize, weight: weight)
    }

    private static func makeSwiftUIFont(family: String, size: CGFloat, weight: Font.Weight) -> Font {
        if family == Self.systemUIDisplayName {
            return .system(size: size, weight: weight)
        }
        let nsWeight: NSFont.Weight = {
            switch weight {
            case .ultraLight: return .ultraLight
            case .thin: return .thin
            case .light: return .light
            case .regular: return .regular
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            case .heavy: return .heavy
            case .black: return .black
            default: return .regular
            }
        }()
        if let nsFont = Self.resolveNSFont(family: family, size: size, weight: nsWeight) {
            return Font(nsFont)
        }
        return .system(size: size, weight: weight)
    }

    static func detectSystemDarkMode() -> Bool {
        let style = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String
        return style?.caseInsensitiveCompare("Dark") == .orderedSame
    }

    var currentThemeFamily: ThemeFamily {
        currentThemeID.family
    }

    func resolvedIsDark(for mode: AppearanceMode, systemIsDark: Bool = detectSystemDarkMode()) -> Bool {
        switch mode {
        case .system: return systemIsDark
        case .light: return false
        case .dark: return true
        }
    }

    func setAppearanceMode(_ mode: AppearanceMode, systemIsDark: Bool = detectSystemDarkMode()) {
        appearanceMode = mode
        guard activeThemePluginID == nil else { return }
        let targetID = currentThemeID.family.themeID(isDark: resolvedIsDark(for: mode, systemIsDark: systemIsDark))
        if currentThemeID != targetID {
            currentThemeID = targetID
        }
    }

    func selectThemeFamily(_ family: ThemeFamily, systemIsDark: Bool = detectSystemDarkMode()) {
        let targetID = family.themeID(isDark: resolvedIsDark(for: appearanceMode, systemIsDark: systemIsDark))
        selectBuiltInTheme(targetID)
    }

    func handleSystemAppearanceChanged(systemIsDark: Bool = detectSystemDarkMode()) {
        guard appearanceMode == .system, activeThemePluginID == nil else { return }
        let targetID = currentThemeID.family.themeID(isDark: systemIsDark)
        if currentThemeID != targetID {
            currentThemeID = targetID
        }
    }

    private init() {
        Self.registerLocalExtraFonts()
        let defaults = UserDefaults.standard
        let savedTheme = defaults.string(forKey: Keys.themeID)
        let parsedSavedTheme = savedTheme.flatMap { ThemeID.fromPersistedValue($0) }
        let savedMode = defaults.string(forKey: Keys.appearanceMode).flatMap { AppearanceMode(rawValue: $0) }
        let initialMode: AppearanceMode = savedMode ?? (parsedSavedTheme.map {
            ThemePalette.palette(for: $0).isDark ? .dark : .light
        } ?? .system)
        self.appearanceMode = initialMode
        let baseTheme = parsedSavedTheme ?? .parchmentLight
        let initialTheme: ThemeID = initialMode == .system
            ? baseTheme.family.themeID(isDark: Self.detectSystemDarkMode())
            : baseTheme
        self.currentThemeID = initialTheme
        self.activeThemePluginID = defaults.string(forKey: Keys.activeThemePluginID)
        self.resolvedColors = ResolvedThemeColors(palette: ThemePalette.palette(for: initialTheme))

        let rawSavedFamily = defaults.string(forKey: Keys.editorFontFamily)
        let savedFamily = rawSavedFamily == Self.legacyEditorialSansDisplayName ? Self.editorialSansDisplayName : rawSavedFamily
        if let savedFamily, Self.isFontAvailable(savedFamily) {
            self.editorFontFamily = savedFamily
        } else if let preferred = Self.preferredFontOrder.first(where: { Self.isFontAvailable($0) }) {
            self.editorFontFamily = preferred
        } else {
            self.editorFontFamily = "SF Mono"
        }

        if let savedWeight = defaults.string(forKey: Keys.editorFontWeight),
           let parsedWeight = EditorFontWeight(rawValue: savedWeight) {
            self.editorFontWeight = parsedWeight
        } else {
            self.editorFontWeight = .regular
        }

        self.enableFontLigatures = defaults.object(forKey: Keys.enableFontLigatures) as? Bool ?? true
        self.italicComments = defaults.object(forKey: Keys.italicComments) as? Bool ?? true

        let rawSavedUIFamily = defaults.string(forKey: Keys.uiFontFamily)
        let savedUIFamily = rawSavedUIFamily == Self.legacyEditorialSansDisplayName ? Self.editorialSansDisplayName : rawSavedUIFamily
        if let savedUIFamily, Self.isFontAvailable(savedUIFamily) {
            self.uiFontFamily = savedUIFamily
        } else if Self.isFontAvailable(Self.editorialSansDisplayName) {
            self.uiFontFamily = Self.editorialSansDisplayName
        } else {
            self.uiFontFamily = Self.systemUIDisplayName
        }

        let savedSize = defaults.double(forKey: Keys.editorFontSize)
        self.editorFontSize = savedSize >= 10 && savedSize <= 24 ? CGFloat(savedSize) : Self.defaultEditorSize

        let savedTerminalSize = defaults.double(forKey: Keys.terminalFontSize)
        self.terminalFontSize = savedTerminalSize >= 10 && savedTerminalSize <= 24 ? CGFloat(savedTerminalSize) : Self.defaultTerminalSize

        let savedLineHeight = defaults.double(forKey: Keys.lineHeightMultiplier)
        let savedMetricsVersion = defaults.integer(forKey: Keys.lineHeightMetricsVersion)
        if savedMetricsVersion < Self.currentLineHeightMetricsVersion {
            let resolvedLineHeight: CGFloat
            if savedLineHeight >= 1.1 && savedLineHeight <= 2.2 {
                resolvedLineHeight = Self.migrateLegacyLineHeight(CGFloat(savedLineHeight))
            } else {
                resolvedLineHeight = Self.defaultLineHeight
            }
            self.lineHeightMultiplier = resolvedLineHeight
            defaults.set(Double(resolvedLineHeight), forKey: Keys.lineHeightMultiplier)
            defaults.set(Self.currentLineHeightMetricsVersion, forKey: Keys.lineHeightMetricsVersion)
        } else {
            self.lineHeightMultiplier = savedLineHeight >= Double(Self.minLineHeightMultiplier)
                && savedLineHeight <= Double(Self.maxLineHeightMultiplier)
                ? CGFloat(savedLineHeight)
                : Self.defaultLineHeight
        }

        let savedUIFontSize = defaults.double(forKey: Keys.uiFontSize)
        self.uiFontSize = savedUIFontSize >= 11 && savedUIFontSize <= 16 ? CGFloat(savedUIFontSize) : 13.0

        let savedAIChatFamily = defaults.string(forKey: Keys.aiChatFontFamily)
        if let savedAIChatFamily, Self.isFontAvailable(savedAIChatFamily) {
            self.aiChatFontFamily = savedAIChatFamily
        } else {
            self.aiChatFontFamily = Self.systemUIDisplayName
        }

        let savedAIChatFontSize = defaults.double(forKey: Keys.aiChatFontSize)
        self.aiChatFontSize = savedAIChatFontSize >= 10 && savedAIChatFontSize <= 22
            ? CGFloat(savedAIChatFontSize)
            : Self.defaultAIChatFontSize

        self.formatOnSave = defaults.bool(forKey: Keys.formatOnSave)
        if let savedAutoSave = defaults.string(forKey: Keys.autoSaveMode),
           let parsedAutoSave = AutoSaveMode(rawValue: savedAutoSave) {
            self.autoSaveMode = parsedAutoSave
        } else {
            self.autoSaveMode = .afterDelay
        }
        if let savedDelay = defaults.object(forKey: Keys.autoSaveDelay) as? Double {
            self.autoSaveDelay = min(max(savedDelay, 0.5), 30.0)
        } else {
            self.autoSaveDelay = 1.0
        }
        self.showInvisibleCharacters = defaults.bool(forKey: Keys.showInvisibleCharacters)
        self.showBreadcrumbs = defaults.object(forKey: Keys.showBreadcrumbs) as? Bool ?? true
        self.showPerformanceStats = defaults.bool(forKey: Keys.showPerformanceStats)
        self.windowLayoutStyle = WindowLayoutStyle.resolve(
            rawValue: defaults.string(forKey: Keys.windowLayoutStyle)
        )
        reloadInstalledThemePlugins()
    }

    func selectBuiltInTheme(_ id: ThemeID) {
        activeThemePluginID = nil
        currentThemeID = id
        refreshResolvedColors()
    }

    func selectPluginTheme(pluginID: String) {
        guard installedPluginThemes.contains(where: { $0.id == pluginID }) else { return }
        activeThemePluginID = pluginID
    }

    func reloadInstalledThemePlugins() {
        let plugins = PluginManager.shared.installedThemePlugins
        var loaded: [InstalledPluginTheme] = []
        let decoder = JSONDecoder()
        for plugin in plugins {
            guard let contribution = plugin.manifest.contributes?.theme,
                  let themeURL = PluginStorage.validatedRelativeFile(contribution.themeFile, inside: plugin.installURL),
                  let data = try? Data(contentsOf: themeURL),
                  let schema = try? decoder.decode(CustomThemeJSONSchema.self, from: data) else {
                continue
            }
            let display = contribution.displayName.isEmpty ? schema.name : contribution.displayName
            loaded.append(InstalledPluginTheme(
                id: plugin.id,
                displayName: display,
                palette: schema.makePalette()
            ))
        }
        installedPluginThemes = loaded.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        if let activeID = activeThemePluginID, !installedPluginThemes.contains(where: { $0.id == activeID }) {
            activeThemePluginID = nil
        }
        refreshResolvedColors()
    }

    private func refreshResolvedColors() {
        if let pluginID = activeThemePluginID,
           let match = installedPluginThemes.first(where: { $0.id == pluginID }) {
            resolvedColors = ResolvedThemeColors(palette: match.palette)
        } else {
            resolvedColors = ResolvedThemeColors(palette: ThemePalette.palette(for: currentThemeID))
        }
    }

    func increaseFontSize() {
        editorFontSize = min(24, editorFontSize + 1)
    }

    func decreaseFontSize() {
        editorFontSize = max(10, editorFontSize - 1)
    }

    func resetFontSize() {
        editorFontSize = Self.defaultEditorSize
    }

    func increaseLineHeight() {
        let next = ((lineHeightMultiplier + 0.05) * 100.0).rounded() / 100.0
        lineHeightMultiplier = min(Self.maxLineHeightMultiplier, next)
    }

    func decreaseLineHeight() {
        let next = ((lineHeightMultiplier - 0.05) * 100.0).rounded() / 100.0
        lineHeightMultiplier = max(Self.minLineHeightMultiplier, next)
    }

    func resetLineHeight() {
        lineHeightMultiplier = Self.defaultLineHeight
    }

    func increaseTerminalFontSize() {
        terminalFontSize = min(24, terminalFontSize + 1)
    }

    func decreaseTerminalFontSize() {
        terminalFontSize = max(10, terminalFontSize - 1)
    }

    func resetTerminalFontSize() {
        terminalFontSize = Self.defaultTerminalSize
    }

    func increaseAIChatFontSize() {
        aiChatFontSize = min(22, aiChatFontSize + 1)
    }

    func decreaseAIChatFontSize() {
        aiChatFontSize = max(10, aiChatFontSize - 1)
    }

    func resetAIChatFontSize() {
        aiChatFontSize = Self.defaultAIChatFontSize
    }
}
