import AppKit

/// How a hand-made card (message, Wi-Fi or link) looks: colours from the
/// panel's own six, a font, alignment, a border and a few decorations.
/// It is saved and reused for the next card.
public struct CardStyle: Codable, Equatable {
    /// The colours the e-ink panel can show. Flat areas of exactly these draw
    /// cleanest; anything else is dithered.
    public enum PanelColour: String, Codable, CaseIterable, Identifiable {
        case white, black, red, green, blue, yellow
        public var id: String { rawValue }
        public var title: String { rawValue.capitalized }
        public var nsColor: NSColor {
            switch self {
            case .white: return NSColor(red: 1, green: 1, blue: 1, alpha: 1)
            case .black: return NSColor(red: 0, green: 0, blue: 0, alpha: 1)
            case .red: return NSColor(red: 178/255, green: 19/255, blue: 24/255, alpha: 1)
            case .green: return NSColor(red: 18/255, green: 95/255, blue: 32/255, alpha: 1)
            case .blue: return NSColor(red: 33/255, green: 87/255, blue: 186/255, alpha: 1)
            case .yellow: return NSColor(red: 239/255, green: 222/255, blue: 68/255, alpha: 1)
            }
        }
    }

    public enum FontChoice: String, Codable, CaseIterable, Identifiable {
        case helvetica, georgia, times, typewriter, courier, markerFelt, noteworthy
        case bradleyHand, chalkduster, snell, didot, futura, optima, avenirNext, impact
        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .helvetica: return "Helvetica"
            case .georgia: return "Georgia"
            case .times: return "Times"
            case .typewriter: return "Typewriter"
            case .courier: return "Courier"
            case .markerFelt: return "Marker"
            case .noteworthy: return "Handwriting"
            case .bradleyHand: return "Bradley Hand"
            case .chalkduster: return "Chalk"
            case .snell: return "Script"
            case .didot: return "Didot"
            case .futura: return "Futura"
            case .optima: return "Optima"
            case .avenirNext: return "Avenir"
            case .impact: return "Impact"
            }
        }

        /// PostScript names to try, best first.
        var candidates: [String] {
            switch self {
            case .helvetica: return ["HelveticaNeue", "Helvetica"]
            case .georgia: return ["Georgia"]
            case .times: return ["TimesNewRomanPSMT", "Times-Roman"]
            case .typewriter: return ["AmericanTypewriter"]
            case .courier: return ["CourierNewPSMT", "Courier"]
            case .markerFelt: return ["MarkerFelt-Thin"]
            case .noteworthy: return ["Noteworthy-Light"]
            case .bradleyHand: return ["BradleyHandITCTT-Bold"]
            case .chalkduster: return ["Chalkduster"]
            case .snell: return ["SnellRoundhand"]
            case .didot: return ["Didot"]
            case .futura: return ["Futura-Medium"]
            case .optima: return ["Optima-Regular"]
            case .avenirNext: return ["AvenirNext-Regular"]
            case .impact: return ["Impact"]
            }
        }

        public var isAvailable: Bool { candidates.contains { NSFont(name: $0, size: 12) != nil } }

        /// The font at `size`, with bold and italic where the family has them.
        public func font(size: CGFloat, bold: Bool = false, italic: Bool = false) -> NSFont {
            let base = candidates.lazy.compactMap { NSFont(name: $0, size: size) }.first
                ?? NSFont.systemFont(ofSize: size)
            var result = base
            let manager = NSFontManager.shared
            if bold { result = manager.convert(result, toHaveTrait: .boldFontMask) }
            if italic { result = manager.convert(result, toHaveTrait: .italicFontMask) }
            return result
        }
    }

    public enum Alignment: String, Codable, CaseIterable, Identifiable {
        case left, centre, right
        public var id: String { rawValue }
    }

    public enum Vertical: String, Codable, CaseIterable, Identifiable {
        case top, middle, bottom
        public var id: String { rawValue }
    }

    public enum Border: String, Codable, CaseIterable, Identifiable {
        case none, thin, thick, double, bars
        public var id: String { rawValue }
        public var title: String { rawValue.capitalized }
    }

    public enum Spacing: String, Codable, CaseIterable, Identifiable {
        case tight, normal, loose
        public var id: String { rawValue }
        public var title: String { rawValue.capitalized }
        var factor: CGFloat {
            switch self {
            case .tight: return 1.1
            case .normal: return 1.25
            case .loose: return 1.5
            }
        }
    }

    public var background: PanelColour = .white
    public var text: PanelColour = .black
    /// The heading, rules, border and quote mark.
    public var accent: PanelColour = .red
    public var bodyFont: FontChoice = .helvetica
    /// nil means "same as the message".
    public var headingFont: FontChoice?
    public var bold = true
    public var italic = false
    public var uppercaseHeading = true
    public var alignment: Alignment = .centre
    public var vertical: Vertical = .middle
    /// 100 = as big as fits; less makes the message smaller.
    public var sizePercent: Double = 100
    public var spacing: Spacing = .normal
    public var border: Border = .none
    public var quoteMark = false
    public var divider = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        background = try c.decodeIfPresent(PanelColour.self, forKey: .background) ?? .white
        text = try c.decodeIfPresent(PanelColour.self, forKey: .text) ?? .black
        accent = try c.decodeIfPresent(PanelColour.self, forKey: .accent) ?? .red
        bodyFont = try c.decodeIfPresent(FontChoice.self, forKey: .bodyFont) ?? .helvetica
        headingFont = try c.decodeIfPresent(FontChoice.self, forKey: .headingFont)
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? true
        italic = try c.decodeIfPresent(Bool.self, forKey: .italic) ?? false
        uppercaseHeading = try c.decodeIfPresent(Bool.self, forKey: .uppercaseHeading) ?? true
        alignment = try c.decodeIfPresent(Alignment.self, forKey: .alignment) ?? .centre
        vertical = try c.decodeIfPresent(Vertical.self, forKey: .vertical) ?? .middle
        sizePercent = min(100, max(30, try c.decodeIfPresent(Double.self, forKey: .sizePercent) ?? 100))
        spacing = try c.decodeIfPresent(Spacing.self, forKey: .spacing) ?? .normal
        border = try c.decodeIfPresent(Border.self, forKey: .border) ?? .none
        quoteMark = try c.decodeIfPresent(Bool.self, forKey: .quoteMark) ?? false
        divider = try c.decodeIfPresent(Bool.self, forKey: .divider) ?? false
    }

    /// Text and background are the same colour, so nothing would show.
    public var hasNoContrast: Bool { text == background }

    /// A quieter version of the text colour: grey on the classic black-on-white
    /// card, otherwise the text colour itself (grey would dither on colour).
    var softColour: NSColor {
        text == .black && background == .white ? NSColor(white: 0.35, alpha: 1) : text.nsColor
    }

    private static let defaultsKey = "cardStyle"

    public static func stored() -> CardStyle {
        let defaults = UserDefaults(suiteName: AppSettings.suiteName) ?? .standard
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(CardStyle.self, from: data) else { return CardStyle() }
        return decoded
    }

    public static func store(_ style: CardStyle, in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(style) { defaults.set(data, forKey: defaultsKey) }
    }

    // MARK: - Starting points

    public struct Preset: Identifiable {
        public let name: String
        public let style: CardStyle
        public var id: String { name }
    }

    public static let presets: [Preset] = {
        func make(_ name: String, _ edit: (inout CardStyle) -> Void) -> Preset {
            var style = CardStyle()
            edit(&style)
            return Preset(name: name, style: style)
        }
        return [
            make("Classic") { _ in },
            make("Night") { $0.background = .black; $0.text = .white; $0.accent = .yellow },
            make("Sunshine") { $0.background = .yellow; $0.text = .black; $0.accent = .red },
            make("Ocean") { $0.background = .blue; $0.text = .white; $0.accent = .yellow },
            make("Forest") { $0.background = .green; $0.text = .white; $0.accent = .yellow },
            make("Poppy") { $0.background = .red; $0.text = .white; $0.accent = .white; $0.border = .thin },
            make("Typewriter") { $0.bodyFont = .typewriter; $0.bold = false; $0.alignment = .left; $0.divider = true },
            make("Chalkboard") { $0.background = .green; $0.text = .white; $0.accent = .yellow; $0.bodyFont = .chalkduster; $0.bold = false; $0.border = .double },
            make("Handwritten") { $0.bodyFont = .noteworthy; $0.headingFont = .markerFelt; $0.text = .blue; $0.accent = .red; $0.bold = true },
            make("Postcard") { $0.bodyFont = .snell; $0.text = .blue; $0.accent = .red; $0.border = .thick; $0.bold = false; $0.uppercaseHeading = false },
            make("Quote") { $0.bodyFont = .georgia; $0.italic = true; $0.bold = false; $0.quoteMark = true; $0.divider = true },
            make("Poster") { $0.bodyFont = .impact; $0.bold = false; $0.background = .yellow; $0.text = .black; $0.accent = .red; $0.border = .bars },
        ]
    }()
}
