// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI
import AppKit

/// JotUI — the Jot design tokens. Every color, type style, radius,
/// spacing and state-layer value in the app comes from here; views contain no
/// magic values. Contract: docs/design/experience.md §3 (GM3 production values).
enum JotUI {

    // MARK: - Color

    enum Colors {
        // Accent
        static let primary = dyn(light: 0x0B57D0, dark: 0xA8C7FA)
        static let onPrimary = dyn(light: 0xFFFFFF, dark: 0x062E6F)

        // Voice: the app icon's orange, for setup and Settings. `voice` is deep enough to
        // carry white text and to be read as a glyph on every surface (4.5:1).
        static let voice = dyn(light: 0xC2410C, dark: 0xFF9D57)
        static let onVoice = dyn(light: 0xFFFFFF, dark: 0x3A1500)
        /// The lit amber-to-vermilion of the icon's bubble. Shapes only, never text.
        static let voiceGlow: [Color] = [Color(hex: 0xFF9A1F), Color(hex: 0xE5480D)]

        // Surfaces (never pure black)
        static let surface = dyn(light: 0xFFFFFF, dark: 0x1E1F20)
        static let surfaceContainer = dyn(light: 0xF0F4F9, dark: 0x28292A)
        static let windowBackground = dyn(light: 0xF8FAFD, dark: 0x131314)
        static let onSurface = dyn(light: 0x1F1F1F, dark: 0xE3E3E3)
        static let onSurfaceVariant = dyn(light: 0x444746, dark: 0xC4C7C5)
        static let outline = dyn(light: 0x747775, dark: 0x8E918F)
        static let outlineVariant = dyn(light: 0xC4C7C5, dark: 0x444746)

        // Status
        static let error = dyn(light: 0xB3261E, dark: 0xF2B8B5)
        static let errorContainer = dyn(light: 0xF9DEDC, dark: 0x8C1D18)
        static let onErrorContainer = dyn(light: 0x410E0B, dark: 0xF9DEDC)
        static let success = dyn(light: 0x146C2E, dark: 0x6DD58C)
        /// Strikethrough ink for words removed during live correction (`CorrectionView`).
        static let cutInk = Color(hex: 0xC5221F)

        // Brand quad — waveform, processing sweep, and celebration ONLY.
        static let gBlue = Color(hex: 0x4285F4)
        static let gRed = Color(hex: 0xEA4335)
        static let gYellow = Color(hex: 0xFBBC04)
        static let gGreen = Color(hex: 0x34A853)
        static let brandQuad: [Color] = [gBlue, gRed, gYellow, gGreen]
        /// Settings tiles — one system hue per pane / service, so they track
        /// light, dark and Increase Contrast like System Settings' own tiles.
        enum Tile {
            static let history = Color(nsColor: .systemBlue)
            static let dictionary = Color(nsColor: .systemOrange)
            static let general = Color(nsColor: .systemGray)
            static let dictation = Color(nsColor: .systemRed)
            static let transcription = Color(nsColor: .systemPurple)
            static let privacy = Color(nsColor: .systemGreen)
            static let advanced = Color(nsColor: .systemIndigo)
            static let about = Color(nsColor: .systemTeal)

            static let gemini = Color(nsColor: .systemBlue)
            static let meta = Color(nsColor: .systemIndigo)
            static let microsoft = Color(nsColor: .systemTeal)
            static let elevenLabs = Color(nsColor: .systemGray)
            static let openAI = Color(nsColor: .systemMint)
            static let xai = Color(nsColor: .darkGray)
            static let openRouter = Color(nsColor: .systemCyan)
            static let parakeet = Color(nsColor: .systemGreen)
            static let appleSpeech = Color(nsColor: .systemPink)
            static let gguf = Color(nsColor: .systemBrown)
            static let tinyASR = Color(nsColor: .systemPurple)
        }

        /// The classic "AI shimmer" — appears exclusively in the processing state.
        static let aiShimmer: [Color] = [Color(hex: 0x4285F4), Color(hex: 0x9B72CB), Color(hex: 0xD96570)]

        private static func dyn(light: UInt32, dark: UInt32) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                return NSColor(hex: isDark ? dark : light)
            })
        }
    }

    // MARK: - State layers (opacity of the on-color)

    enum StateLayer {
        static let hover: Double = 0.08
        static let pressed: Double = 0.8
        /// A row's icon toggle while it is off (the Dictionary's star and casing).
        static let inactiveIcon: Double = 0.5
    }

    // MARK: - Shape

    enum Radius {
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 16
    }

    // MARK: - Spacing (4pt grid)

    enum Spacing {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 8
        static let s: CGFloat = 12
        static let m: CGFloat = 16
        static let l: CGFloat = 20
        static let xl: CGFloat = 24
    }

    // MARK: - Pill HUD

    enum Pill {
        /// Full pill height (experience spec §1).
        static let height: CGFloat = 48
        /// Widest any pill may draw — the HUD panel is 600pt.
        static let maxWidth: CGFloat = 560
        /// Notices and error chips wrap to this many lines, then truncate.
        static let messageLineLimit = 2
        /// Locked-state stop control: 32pt circle, 10pt stop square.
        static let stopButtonSize: CGFloat = 32
        static let stopIconSize: CGFloat = 10
        static let stopIconRadius: CGFloat = 2.5
        /// The circle squares off to this radius while pressed.
        static let stopButtonPressedRadius: CGFloat = 10
        /// The success check: 20pt mark in a 48pt circle.
        static let checkSize: CGFloat = 20
        static let checkStroke: CGFloat = 2.5
        /// The timer fades in once a hold-to-talk dictation has run this long.
        static let timerAppearsAfter: Duration = .seconds(10)
        static let idleSize = CGSize(width: 40, height: 8)
        static let hoverSize = CGSize(width: 96, height: 30)
        static let previewWidth: CGFloat = 520
        static let processingWidth: CGFloat = 132
        static let slowProcessingWidth: CGFloat = 220
    }

    // MARK: - Settings window

    enum Settings {
        static let windowWidth: CGFloat = 920
        static let windowHeight: CGFloat = 640
        static let minWindowHeight: CGFloat = 520
        static let sidebarWidth: CGFloat = 220
        static let historyDetailWidth: CGFloat = 520
        static let historyTextMinHeight: CGFloat = 120
        static let historyTextMaxHeight: CGFloat = 260
        /// Leave room for both versions and the replacement actions in History.
        static let historyConflictHeight: CGFloat = 96
        /// Sidebar row tile and its glyph.
        static let tileSize: CGFloat = 24
        static let tileGlyph: CGFloat = 12
        static let tileRadius: CGFloat = 6
        /// The pane header's larger tile.
        static let headerTileSize: CGFloat = 40
        static let headerTileGlyph: CGFloat = 19
        static let headerTileRadius: CGFloat = 10
        /// The app icon above the sidebar.
        static let sidebarAppIcon: CGFloat = 28
        /// Transcription service cards.
        static let serviceTileSize: CGFloat = 30
        static let serviceTileGlyph: CGFloat = 14
        static let serviceTileRadius: CGFloat = 8
        static let cardBorder: CGFloat = 1
        static let selectedCardBorder: CGFloat = 2
        /// Capability chips on the cards.
        static let chipHorizontalPadding: CGFloat = 6
        static let chipVerticalPadding: CGFloat = 2
        /// Tight vertical rhythm inside a row (title over subtitle).
        static let lineGap: CGFloat = 2
        /// The app icon on the About pane.
        static let aboutIcon: CGFloat = 96
    }

    // MARK: - Dictionary

    enum Dictionary {
        /// Popover listing words the user undid (skipped by auto-learn).
        static let skippedPopoverWidth: CGFloat = 260
        static let skippedListMaxHeight: CGFloat = 200
        /// The book glyph over an empty Dictionary.
        static let emptyGlyph: CGFloat = 28
    }

    // MARK: - Onboarding

    enum Onboarding {
        static let windowWidth: CGFloat = 780
        static let windowHeight: CGFloat = 600
        /// Shorter than this the steps scroll; the height is the user's to change.
        static let minWindowHeight: CGFloat = 420
        static let maxWindowHeight: CGFloat = 760
        static let railWidth: CGFloat = 212
        /// The window without its rail, while System Settings is beside it.
        static let compactWindowWidth: CGFloat = windowWidth - railWidth
        /// Either side of the content column, which leaves it 488pt wide.
        static let contentInset: CGFloat = 40
        /// HIG Accessibility: the default macOS control target (2026-12-30).
        static let controlTarget: CGFloat = 28
        /// A status dot beside text.
        static let dotSize: CGFloat = 6
        /// Progress rail rows.
        static let railRowHeight: CGFloat = 32
        static let railGlyph: CGFloat = 13
        static let railGlyphWidth: CGFloat = 20
        static let currentRowWash: Double = 0.14
        static let cardBorderOpacity: Double = 0.6
        /// A new step settles this far up into place.
        static let entranceOffset: CGFloat = 8
        /// The Welcome icon, and the clear margin inside its artwork, which is
        /// pulled out so the tile itself lines up with the text below.
        static let heroIcon: CGFloat = 84
        static let heroIconMargin: CGFloat = 8
        /// The five bars of the icon, drawn small beside "You say".
        static let voiceBarWidth: CGFloat = 4
        static let voiceBarGap: CGFloat = 2
        static let voiceBarHeight: CGFloat = 28
        static let demoGlyph: CGFloat = 16
        /// Confetti: how many pieces, and how far they fly from the centre.
        static let confettiCount = 48
        static let confettiReach: CGFloat = 160
        static let confettiSize: CGFloat = 6
    }

    /// The microphone and typing steps of setup.
    enum SetupAccess {
        static let badgeSize: CGFloat = 40
        static let badgeGlyph: CGFloat = 18
        static let rowGlyph: CGFloat = 14
        static let rowGlyphWidth: CGFloat = 22
        static let stepSize: CGFloat = 22
        static let meterSegments = 32
        static let meterHeight: CGFloat = 28
        static let meterGap: CGFloat = 4
        static let meterIdleOpacity: Double = 0.45
        static let pickerWidth: CGFloat = 240
    }

    /// Local and cloud selection.
    enum SetupService {
        static let selectedTint: Double = 0.10
        static let choiceIcon: CGFloat = 15
    }

    /// The shortcut, practice and receipt steps of setup.
    enum SetupPractice {
        static let keyHeight: CGFloat = 40
        static let keyWidth: CGFloat = 44
        static let modifierKeyWidth: CGFloat = 72
        static let spaceKeyWidth: CGFloat = 88
        static let largeKeyScale: CGFloat = 1.4
        static let keyPadding: CGFloat = 6
        static let keyDepth: CGFloat = 3
        static let keyGlyph: CGFloat = 13
        static let keyText: CGFloat = 11
        static let markerHeight: CGFloat = 3
        static let gestureKeysWidth: CGFloat = 152
        static let pickerWidth: CGFloat = 180
        static let fieldHeight: CGFloat = 92
        static let fieldBorder: CGFloat = 1
        static let focusedFieldBorder: CGFloat = 2
        static let statusGlyph: CGFloat = 16
        static let statusWidth: CGFloat = 22
        static let comparisonLabelWidth: CGFloat = 52
        static let confettiHeight: CGFloat = 40
    }

    // MARK: - Type (Google Sans Flex / Google Sans Code, variable axes)

    enum TypeScale {
        // ROND stays 0 everywhere (the font's straight default) — dogfood verdict:
        // the rounded terminals read too soft; straight is the look.
        static func display(grad: CGFloat = 0) -> Font { GTFont.flex(32, weight: 400, grad: grad) }
        static func headline(grad: CGFloat = 0) -> Font { GTFont.flex(24, weight: 400, grad: grad) }
        /// A setup step's headline.
        static func setupTitle(grad: CGFloat = 0) -> Font { GTFont.flex(26, weight: 500, grad: grad) }
        static func title(grad: CGFloat = 0) -> Font { GTFont.flex(16, weight: 500, grad: grad) }
        /// History transcripts (16/24).
        static func bodyLarge(grad: CGFloat = 0) -> Font { GTFont.flex(16, weight: 400, grad: grad) }
        static func body(grad: CGFloat = 0) -> Font { GTFont.flex(14, weight: 400, grad: grad) }
        static func setupDetail(grad: CGFloat = 0) -> Font { GTFont.flex(13, weight: 400, grad: grad) }
        /// Pill status text.
        static func label(grad: CGFloat = 0) -> Font { GTFont.flex(12, weight: 500, grad: grad) }
        static func labelSmall(grad: CGFloat = 0) -> Font { GTFont.flex(11, weight: 500, grad: grad) }
        /// Timers/stats — label + tabular figures (apply .monospacedDigit()).
        static func numeric(grad: CGFloat = 0) -> Font { GTFont.flex(12, weight: 500, grad: grad).monospacedDigit() }
        /// API key / endpoint fields.
        static let code: Font = GTFont.sansCode(13, weight: 400)
    }
}

extension ColorScheme {
    /// The GRAD the type scale takes: dark mode thickens strokes without
    /// shifting layout, so light text on dark keeps its weight.
    var typeGrade: CGFloat { self == .dark ? 25 : 0 }
}

/// Text styles backed by `JotUI.TypeScale`, automatically adapting `GRAD` to dark mode.
enum JotTextStyle {
    case display, headline, setupTitle, setupDetail, title, bodyLarge, body, label, labelSmall, numeric, code

    func font(grade: CGFloat) -> Font {
        switch self {
        case .display: JotUI.TypeScale.display(grad: grade)
        case .headline: JotUI.TypeScale.headline(grad: grade)
        case .setupTitle: JotUI.TypeScale.setupTitle(grad: grade)
        case .setupDetail: JotUI.TypeScale.setupDetail(grad: grade)
        case .title: JotUI.TypeScale.title(grad: grade)
        case .bodyLarge: JotUI.TypeScale.bodyLarge(grad: grade)
        case .body: JotUI.TypeScale.body(grad: grade)
        case .label: JotUI.TypeScale.label(grad: grade)
        case .labelSmall: JotUI.TypeScale.labelSmall(grad: grade)
        case .numeric: JotUI.TypeScale.numeric(grad: grade)
        case .code: JotUI.TypeScale.code
        }
    }
}

private struct JotFontModifier: ViewModifier {
    let style: JotTextStyle
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.font(style.font(grade: scheme.typeGrade))
    }
}

extension View {
    func jotFont(_ style: JotTextStyle) -> some View {
        modifier(JotFontModifier(style: style))
    }
}

/// Small tinted capsule badge shared by History status tags and Settings capability chips.
struct PillChip: View {
    let text: String
    var color: Color = JotUI.Colors.onSurfaceVariant
    var background: Color? = nil

    var body: some View {
        Text(text)
            .jotFont(.labelSmall)
            .foregroundStyle(color)
            .padding(.horizontal, JotUI.Settings.chipHorizontalPadding)
            .padding(.vertical, JotUI.Settings.chipVerticalPadding)
            .background(Capsule().fill(background ?? color.opacity(0.12)))
    }
}

// MARK: - Variable-font plumbing

enum GTFont {
    // OpenType variation axis tags.
    private static let wght: UInt32 = 0x77676874
    private static let opsz: UInt32 = 0x6F70737A
    private static let GRAD: UInt32 = 0x47524144

    static let flexPostScriptName = "GoogleSansFlex-Regular"
    static let codePostScriptName = "GoogleSansCode-Regular"

    /// Google Sans Flex with explicit axes. opsz is floored at 17 to stay on the
    /// straighter text master; pass grad +25 in dark mode to thicken strokes without shift.
    static func flex(_ size: CGFloat, weight: CGFloat, grad: CGFloat = 0) -> Font {
        variable(flexPostScriptName, size: size, variations: [
            wght: weight,
            opsz: min(max(size, 17), 144),
            GRAD: grad,
        ])
    }

    static func sansCode(_ size: CGFloat, weight: CGFloat) -> Font {
        variable(codePostScriptName, size: size, variations: [wght: weight])
    }

    private static func variable(_ postScriptName: String, size: CGFloat, variations: [UInt32: CGFloat]) -> Font {
        let axes = variations.reduce(into: [NSNumber: NSNumber]()) { dict, entry in
            dict[NSNumber(value: entry.key)] = NSNumber(value: Double(entry.value))
        }
        let attributes: [CFString: Any] = [
            kCTFontNameAttribute: postScriptName,
            kCTFontVariationAttribute: axes,
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let ctFont = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        return Font(ctFont as NSFont)
    }
}

// MARK: - Hex helpers

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(nsColor: NSColor(hex: hex))
    }
}
