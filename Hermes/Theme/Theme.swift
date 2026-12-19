import SwiftUI

/// sRGB color value with WCAG contrast helpers used by unit tests.
struct RGBColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init(hex: UInt32) {
        self.red = Double((hex >> 16) & 0xFF) / 255.0
        self.green = Double((hex >> 8) & 0xFF) / 255.0
        self.blue = Double(hex & 0xFF) / 255.0
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }

    var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    func contrastRatio(with other: RGBColor) -> Double {
        let first = relativeLuminance
        let second = other.relativeLuminance
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}

/// Complete palette for one appearance. Near-white #F3F5F4 background,
/// saturated plum user bubbles, white assistant bubbles, pink glow for drawer.
struct HermesTheme: Sendable {
    let background: RGBColor
    let surface: RGBColor
    let assistantBubble: RGBColor
    let userBubble: RGBColor
    let primaryText: RGBColor
    let secondaryText: RGBColor
    let plum: RGBColor
    let onPlum: RGBColor
    let onAccent: RGBColor
    let plumPink: RGBColor
    let plumDeep: RGBColor
    let warning: RGBColor
    let mint: RGBColor
    let teal: RGBColor
    let citrus: RGBColor
    let burntOrange: RGBColor
    let pinkGlow: RGBColor
    let pinkGlowSoft: RGBColor
    let drawerBackground: RGBColor
    let hairline: RGBColor
    let shadow: RGBColor
    let scrim: RGBColor
    let debugBadgeBackground: RGBColor
    let debugBadgeText: RGBColor
    let isDarkAppearance: Bool

    static let light = HermesTheme(
        background: RGBColor(hex: 0xF3F5F4),
        surface: RGBColor(hex: 0xFFFFFF),
        assistantBubble: RGBColor(hex: 0xFFFFFF),
        userBubble: RGBColor(hex: 0xC2378F),
        primaryText: RGBColor(hex: 0x16211E),
        secondaryText: RGBColor(hex: 0x53615C),
        plum: RGBColor(hex: 0x6C2569),
        onPlum: RGBColor(hex: 0xFFFFFF),
        onAccent: RGBColor(hex: 0xFFFFFF),
        plumPink: RGBColor(hex: 0xF07FBD),
        plumDeep: RGBColor(hex: 0x7B2368),
        warning: RGBColor(hex: 0x8A3E12),
        mint: RGBColor(hex: 0x5FCFB8),
        teal: RGBColor(hex: 0x147F7A),
        citrus: RGBColor(hex: 0xFFC857),
        burntOrange: RGBColor(hex: 0xC2521C),
        pinkGlow: RGBColor(hex: 0xF7B7D2),
        pinkGlowSoft: RGBColor(hex: 0xFBDDE9),
        drawerBackground: RGBColor(hex: 0xF8F4F6),
        hairline: RGBColor(hex: 0xDCE4E1),
        shadow: RGBColor(hex: 0x0D1A16),
        scrim: RGBColor(hex: 0x0D1A16),
        debugBadgeBackground: RGBColor(hex: 0x21332E),
        debugBadgeText: RGBColor(hex: 0xFFFFFF),
        isDarkAppearance: false
    )

    static let dark = HermesTheme(
        background: RGBColor(hex: 0x0E1413),
        surface: RGBColor(hex: 0x18211F),
        assistantBubble: RGBColor(hex: 0x1D2825),
        userBubble: RGBColor(hex: 0xC2378F),
        primaryText: RGBColor(hex: 0xEEF5F2),
        secondaryText: RGBColor(hex: 0xA7B8B2),
        plum: RGBColor(hex: 0xD9A6D4),
        onPlum: RGBColor(hex: 0xFFFFFF),
        onAccent: RGBColor(hex: 0xFFFFFF),
        plumPink: RGBColor(hex: 0xF07FBD),
        plumDeep: RGBColor(hex: 0x7B2368),
        warning: RGBColor(hex: 0xFFB37A),
        mint: RGBColor(hex: 0x7DE3CE),
        teal: RGBColor(hex: 0x43BDB4),
        citrus: RGBColor(hex: 0xFFD477),
        burntOrange: RGBColor(hex: 0xF09A58),
        pinkGlow: RGBColor(hex: 0xF08FBC),
        pinkGlowSoft: RGBColor(hex: 0x5C2E44),
        drawerBackground: RGBColor(hex: 0x131B19),
        hairline: RGBColor(hex: 0x2A3733),
        shadow: RGBColor(hex: 0x000000),
        scrim: RGBColor(hex: 0x000000),
        debugBadgeBackground: RGBColor(hex: 0x7DE3CE),
        debugBadgeText: RGBColor(hex: 0x10211D),
        isDarkAppearance: true
    )

    static func palette(for scheme: ColorScheme) -> HermesTheme {
        scheme == .dark ? .dark : .light
    }

    /// Accent fills (user bubbles, send button, selection mark) follow the
    /// active agent. Every accent is contrast-checked against white onAccent.
    func accent(for tone: AgentTone) -> RGBColor {
        switch tone {
        case .plum:
            return RGBColor(hex: 0xC2378F)
        case .mintTeal:
            return RGBColor(hex: 0x0E7C72)
        case .citrusOrange:
            return RGBColor(hex: 0xB84A12)
        }
    }

    /// Per-tone accent used as text on background/surface (for example the
    /// Retry label). Dark appearance uses lighter tints so contrast stays
    /// above 4.5:1 against both the dark background and dark surfaces.
    func accentText(for tone: AgentTone) -> RGBColor {
        guard isDarkAppearance else { return accent(for: tone) }
        switch tone {
        case .plum:
            return RGBColor(hex: 0xF2A8D6)
        case .mintTeal:
            return RGBColor(hex: 0x7DE3CE)
        case .citrusOrange:
            return RGBColor(hex: 0xF0B080)
        }
    }

    /// Mascot gradient pair for each stable agent identity.
    func toneColors(for tone: AgentTone) -> (primary: RGBColor, secondary: RGBColor) {
        switch tone {
        case .plum:
            return (plumPink, plumDeep)
        case .mintTeal:
            return (mint, teal)
        case .citrusOrange:
            return (citrus, burntOrange)
        }
    }
}
