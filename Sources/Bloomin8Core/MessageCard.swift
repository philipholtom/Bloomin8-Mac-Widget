import AppKit
import CoreImage

/// What to put on a hand-made card: a message, a Wi-Fi sign-in code, or a QR
/// code for a link or any text.
public struct CardContent: Equatable {
    public enum Kind: String, CaseIterable, Identifiable {
        case message = "Message"
        case wifi = "Wi-Fi"
        case qr = "Link / text"
        public var id: String { rawValue }
    }

    public enum WifiSecurity: String, CaseIterable, Identifiable {
        case wpa = "WPA / WPA2 / WPA3"
        case wep = "WEP"
        case none = "No password"
        public var id: String { rawValue }
        var code: String {
            switch self {
            case .wpa: return "WPA"
            case .wep: return "WEP"
            case .none: return "nopass"
            }
        }
    }

    public var kind: Kind = .message
    /// Colours, fonts and decoration.
    public var style = CardStyle()
    /// Small heading at the top (optional for a message).
    public var title = ""
    /// The message itself.
    public var body = ""
    /// A line under the message, e.g. a signature.
    public var footer = ""

    public var wifiName = ""
    public var wifiPassword = ""
    public var wifiSecurity: WifiSecurity = .wpa
    public var wifiHidden = false
    /// Print the password in words under the code, for guests who can't scan.
    public var showPassword = true

    /// For a link / text code.
    public var qrText = ""
    public var caption = ""

    public init() {}

    /// Whether there's enough to draw something.
    public var isReady: Bool {
        switch kind {
        case .message: return !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .wifi: return !wifiName.trimmingCharacters(in: .whitespaces).isEmpty
        case .qr: return !qrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// The text a QR scanner reads.
    public var qrPayload: String? {
        switch kind {
        case .message: return nil
        case .wifi: return WifiQR.payload(ssid: wifiName, password: wifiPassword, security: wifiSecurity, hidden: wifiHidden)
        case .qr: return qrText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The museum card to file with the picture. Never holds a Wi-Fi password.
    public var museumCard: MuseumCard {
        var card = MuseumCard()
        switch kind {
        case .message:
            card.title = title.isEmpty ? "Message" : title
            card.notes = APODSource.leadSentences(of: body, upTo: 150)
        case .wifi:
            card.title = title.isEmpty ? "Wi-Fi" : title
            card.notes = "Scan to join \(wifiName)."
        case .qr:
            card.title = title.isEmpty ? "QR code" : title
            card.notes = caption
        }
        return card.normalized()
    }
}

/// The text format phones read from a Wi-Fi QR code:
/// `WIFI:T:WPA;S:name;P:password;H:true;;`
public enum WifiQR {
    public static func payload(ssid: String, password: String, security: CardContent.WifiSecurity, hidden: Bool) -> String {
        var text = "WIFI:T:\(security.code);S:\(escape(ssid));"
        if security != .none { text += "P:\(escape(password));" }
        if hidden { text += "H:true;" }
        return text + ";"
    }

    /// `\ ; , : "` have meaning in the format, so they're escaped with a backslash.
    static func escape(_ text: String) -> String {
        var out = ""
        for character in text {
            if "\\;,:\"".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }
}

public enum QRCode {
    private static let context = CIContext()

    /// The code as a 1-pixel-per-module image, or nil if the text is too long.
    static func modules(for text: String) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        // "Q" repairs up to ~25% damage: a little extra size for a code that
        // still reads after a scuff or glare on the screen.
        filter.setValue("Q", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        return context.createCGImage(output, from: output.extent)
    }
}

/// Draws a `CardContent` as a picture for the frame, in its `CardStyle`.
/// Portrait stacks the parts; landscape puts a code on the left and the
/// words on the right. A QR code is always black on white so it scans.
public enum CardRenderer {
    public static func render(_ content: CardContent, width: Int, height: Int) -> NSImage? {
        ImageCanvas.render(width: width, height: height) {
            let style = content.style
            style.background.nsColor.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            let canvas = CGSize(width: width, height: height)
            let inset = drawBorder(style, canvas: canvas)
            switch content.kind {
            case .message: drawMessage(content, style: style, canvas: canvas, inset: inset)
            case .wifi, .qr: drawCode(content, style: style, canvas: canvas, inset: inset)
            }
        }
    }

    // MARK: - Colour test

    /// A card of one flat block per panel colour, named and with its values,
    /// to see on the frame how each really comes out.
    public static func colourTestCard(width: Int, height: Int) -> NSImage? {
        ImageCanvas.render(width: width, height: height) {
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            let canvas = CGSize(width: width, height: height)
            let landscape = width > height
            let columns = landscape ? 3 : 2
            let rows = landscape ? 2 : 3
            let colours = CardStyle.PanelColour.allCases
            let margin = canvas.width * 0.04
            let header = canvas.height * 0.07
            let cellW = (canvas.width - margin * CGFloat(columns + 1)) / CGFloat(columns)
            let cellH = (canvas.height - header - margin * CGFloat(rows + 1)) / CGFloat(rows)
            drawLines(["Colour test"], font: CardStyle.FontChoice.helvetica.font(size: header * 0.6, bold: true), color: .black,
                      in: CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height), align: .centre,
                      top: margin * 0.6, lineHeight: header)
            for (index, colour) in colours.enumerated() {
                let column = index % columns, row = index / columns
                let rect = CGRect(x: margin + CGFloat(column) * (cellW + margin),
                                  y: header + margin + CGFloat(row) * (cellH + margin), width: cellW, height: cellH)
                colour.nsColor.setFill()
                rect.fill()
                // A thin edge so white shows against the white card.
                stroke(NSColor.black, rect: rect, width: 2)
                let c = colour.nsColor.usingColorSpace(.sRGB) ?? colour.nsColor
                let label = colour == .white || colour == .yellow ? NSColor.black : NSColor.white
                let name = colour.title
                let values = "\(Int(c.redComponent * 255 + 0.5)), \(Int(c.greenComponent * 255 + 0.5)), \(Int(c.blueComponent * 255 + 0.5))"
                let size = min(cellW, cellH) * 0.16
                drawLines([name], font: CardStyle.FontChoice.helvetica.font(size: size, bold: true), color: label, in: rect, align: .centre,
                          top: rect.minY + cellH * 0.3, lineHeight: size * 1.3)
                drawLines([values], font: CardStyle.FontChoice.helvetica.font(size: size * 0.7), color: label, in: rect, align: .centre,
                          top: rect.minY + cellH * 0.3 + size * 1.4, lineHeight: size)
            }
        }
    }

    // MARK: - Border

    /// Draws the border and returns how far in from the edges (top and sides)
    /// the words should stay.
    private static func drawBorder(_ style: CardStyle, canvas: CGSize) -> CGFloat {
        let accent = style.accent.nsColor
        let gap = min(canvas.width, canvas.height) * 0.035
        switch style.border {
        case .none:
            return 0
        case .thin:
            stroke(accent, rect: CGRect(origin: .zero, size: canvas).insetBy(dx: gap, dy: gap), width: 6)
            return gap + 6 + gap * 0.4
        case .thick:
            stroke(accent, rect: CGRect(origin: .zero, size: canvas).insetBy(dx: gap, dy: gap), width: 22)
            return gap + 22 + gap * 0.4
        case .double:
            stroke(accent, rect: CGRect(origin: .zero, size: canvas).insetBy(dx: gap, dy: gap), width: 8)
            stroke(accent, rect: CGRect(origin: .zero, size: canvas).insetBy(dx: gap + 20, dy: gap + 20), width: 8)
            return gap + 28 + gap * 0.4
        case .bars:
            let bar = canvas.height * 0.045
            accent.setFill()
            NSRect(x: 0, y: 0, width: canvas.width, height: bar).fill()
            NSRect(x: 0, y: canvas.height - bar, width: canvas.width, height: bar).fill()
            return bar + gap * 0.6
        }
    }

    /// A square-cornered outline drawn inside `rect`.
    private static func stroke(_ color: NSColor, rect: CGRect, width: CGFloat) {
        color.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: width).fill()
        NSRect(x: rect.minX, y: rect.maxY - width, width: rect.width, height: width).fill()
        NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height).fill()
        NSRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height).fill()
    }

    // MARK: - Message

    private static func drawMessage(_ content: CardContent, style: CardStyle, canvas: CGSize, inset: CGFloat) {
        let margin = canvas.width * 0.08 + inset
        let area = CGRect(x: margin, y: 0, width: canvas.width - margin * 2, height: canvas.height)
        var top = max(margin, inset + canvas.width * 0.04)
        var bottom = canvas.height - max(margin, inset + canvas.width * 0.04)
        let headingFont = (style.headingFont ?? style.bodyFont)
        let titleText = content.title.trimmingCharacters(in: .whitespacesAndNewlines)

        if style.quoteMark {
            let size = canvas.width * 0.3
            drawLines(["\u{201C}"], font: CardStyle.FontChoice.georgia.font(size: size, bold: true), color: style.accent.nsColor,
                      in: area, align: style.alignment, top: top - size * 0.12, lineHeight: size * 0.7)
            top += size * 0.5
        }
        if !titleText.isEmpty {
            let size = canvas.width * 0.05
            let shown = style.uppercaseHeading ? titleText.uppercased() : titleText
            drawFittedLine(shown, font: headingFont.font(size: size, bold: true), color: style.accent.nsColor,
                           in: area, align: style.alignment, top: top, lineHeight: size * 1.3)
            top += size * 1.3 + margin * 0.3
            if style.divider {
                drawRule(style, in: area, y: top)
                top += margin * 0.3
            }
        } else if style.divider {
            drawRule(style, in: area, y: top)
            top += margin * 0.3
        }
        let footerText = content.footer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !footerText.isEmpty {
            let size = canvas.width * 0.04
            bottom -= size * 1.3
            drawFittedLine(footerText, font: style.bodyFont.font(size: size, bold: false, italic: style.italic), color: style.softColour,
                           in: area, align: style.alignment, top: bottom, lineHeight: size * 1.3)
            bottom -= margin * 0.5
        }
        let body = content.body.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keeps the writer's own line breaks, fitting each paragraph's wrap to the width.
        let fit = fittingBody(body, style: style, maxWidth: area.width, maxHeight: bottom - top, upper: canvas.width * 0.2)
        let blockHeight = CGFloat(fit.lines.count) * fit.lineHeight
        let startY: CGFloat
        switch style.vertical {
        case .top: startY = top
        case .middle: startY = top + max(0, (bottom - top - blockHeight) / 2)
        case .bottom: startY = top + max(0, bottom - top - blockHeight)
        }
        drawLines(fit.lines, font: fit.font, color: style.text.nsColor, in: area, align: style.alignment, top: startY, lineHeight: fit.lineHeight)
    }

    /// A short rule in the accent colour, placed to match the alignment.
    private static func drawRule(_ style: CardStyle, in area: CGRect, y: CGFloat) {
        let width = area.width * 0.25
        let x: CGFloat
        switch style.alignment {
        case .left: x = area.minX
        case .centre: x = area.midX - width / 2
        case .right: x = area.maxX - width
        }
        style.accent.nsColor.setFill()
        NSRect(x: x, y: y, width: width, height: 5).fill()
    }

    /// The biggest font where the wrapped message fits the box, then scaled by the size setting.
    private static func fittingBody(_ text: String, style: CardStyle, maxWidth: CGFloat, maxHeight: CGFloat, upper: CGFloat) -> (font: NSFont, lines: [String], lineHeight: CGFloat) {
        let spacing = style.spacing.factor
        func attempt(_ size: CGFloat) -> (NSFont, [String], CGFloat) {
            let f = style.bodyFont.font(size: size, bold: style.bold, italic: style.italic)
            let lines = text.components(separatedBy: .newlines).flatMap { paragraph -> [String] in
                paragraph.trimmingCharacters(in: .whitespaces).isEmpty ? [""] : wrapTextToWidth(paragraph, font: f, maxWidth: maxWidth)
            }
            return (f, lines, size * spacing)
        }
        var size = upper
        var best: (NSFont, [String], CGFloat)?
        while size > 28 {
            let candidate = attempt(size)
            if CGFloat(candidate.1.count) * candidate.2 <= maxHeight { best = candidate; size = candidate.0.pointSize; break }
            size -= 4
        }
        let fitted = best ?? attempt(28)
        guard style.sizePercent < 99.5 else { return fitted }
        let scaled = max(20, fitted.0.pointSize * CGFloat(style.sizePercent / 100))
        return attempt(scaled)
    }

    // MARK: - Wi-Fi and link codes

    private static func drawCode(_ content: CardContent, style: CardStyle, canvas: CGSize, inset: CGFloat) {
        let landscape = canvas.width > canvas.height
        let margin = min(canvas.width, canvas.height) * 0.07 + inset
        guard let payload = content.qrPayload, let modules = QRCode.modules(for: payload) else {
            drawLines(["That's too long for a QR code."], font: style.bodyFont.font(size: canvas.width * 0.05, bold: true), color: style.accent.nsColor,
                      in: CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height), align: .centre,
                      top: canvas.height / 2, lineHeight: canvas.width * 0.07)
            return
        }

        // Where the code and the words go.
        let codeArea: CGRect
        let textArea: CGRect
        if landscape {
            let side = canvas.height - margin * 2
            codeArea = CGRect(x: margin, y: margin, width: side, height: side)
            textArea = CGRect(x: margin * 2 + side, y: margin, width: canvas.width - side - margin * 3, height: canvas.height - margin * 2)
        } else {
            let side = min(canvas.width - margin * 2, canvas.height * 0.5)
            codeArea = CGRect(x: (canvas.width - side) / 2, y: canvas.height * 0.27, width: side, height: side)
            textArea = CGRect(x: margin, y: margin, width: canvas.width - margin * 2, height: canvas.height - margin * 2)
        }

        drawQR(modules, in: codeArea)

        // The words: heading, then (portrait) above the code or (landscape) beside it.
        let headingFont = style.headingFont ?? style.bodyFont
        var lines: [(text: String, font: NSFont, color: NSColor)] = []
        let wide = textArea.width
        let big = min(wide * (landscape ? 0.17 : 0.13), 120)
        let heading = content.title.trimmingCharacters(in: .whitespaces)
        func shown(_ text: String) -> String { style.uppercaseHeading ? text.uppercased() : text }
        switch content.kind {
        case .wifi:
            lines.append((shown(heading.isEmpty ? "Wi-Fi" : heading), headingFont.font(size: big, bold: true), style.text.nsColor))
            lines.append((content.wifiName, style.bodyFont.font(size: big * 0.55, bold: style.bold, italic: style.italic), style.accent.nsColor))
        default:
            if !heading.isEmpty { lines.append((shown(heading), headingFont.font(size: big, bold: true), style.text.nsColor)) }
        }

        var under: [(text: String, font: NSFont, color: NSColor)] = []
        let small = big * 0.5
        let bodyFont = style.bodyFont.font(size: small, bold: false, italic: style.italic)
        switch content.kind {
        case .wifi:
            under.append(("Scan to join", bodyFont, style.softColour))
            if content.showPassword, content.wifiSecurity != .none, !content.wifiPassword.isEmpty {
                under.append(("Password", style.bodyFont.font(size: small * 0.75, bold: false, italic: style.italic), style.softColour))
                // Always monospaced so look-alike characters can be told apart.
                under.append((content.wifiPassword, NSFont.monospacedSystemFont(ofSize: small * 1.05, weight: .semibold), style.text.nsColor))
            }
        default:
            let caption = content.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            under.append((caption.isEmpty ? "Scan me" : caption, bodyFont, style.softColour))
        }

        if landscape {
            // All the words in one block, centred beside the code.
            let all = lines + under
            let heights = all.map { $0.font.pointSize * 1.3 }
            let total = heights.reduce(0, +)
            var y = textArea.minY + max(0, (textArea.height - total) / 2)
            for (index, line) in all.enumerated() {
                drawFittedLine(line.text, font: line.font, color: line.color, in: textArea, align: .centre, top: y, lineHeight: heights[index])
                y += heights[index]
            }
        } else {
            var y = textArea.minY
            for line in lines {
                drawFittedLine(line.text, font: line.font, color: line.color, in: textArea, align: .centre, top: y, lineHeight: line.font.pointSize * 1.3)
                y += line.font.pointSize * 1.3
            }
            var below = codeArea.maxY + margin * 0.6
            for line in under {
                drawFittedLine(line.text, font: line.font, color: line.color, in: textArea, align: .centre, top: below, lineHeight: line.font.pointSize * 1.3)
                below += line.font.pointSize * 1.3
            }
        }
    }

    /// Draws the code black on white, with square, whole-pixel modules and a
    /// quiet border, whatever the card's colours: it has to scan.
    private static func drawQR(_ modules: CGImage, in area: CGRect) {
        let count = CGFloat(modules.width)
        let border: CGFloat = 4
        let scale = max(1, floor(min(area.width, area.height) / (count + border * 2)))
        let side = (count + border * 2) * scale
        let origin = CGPoint(x: (area.midX - side / 2).rounded(), y: (area.midY - side / 2).rounded())
        NSColor.white.setFill()
        NSRect(x: origin.x, y: origin.y, width: side, height: side).fill()
        guard let context = NSGraphicsContext.current else { return }
        let previous = context.imageInterpolation
        context.imageInterpolation = .none
        drawImage(NSImage(cgImage: modules, size: NSSize(width: count, height: count)),
                  in: NSRect(x: origin.x + border * scale, y: origin.y + border * scale, width: count * scale, height: count * scale))
        context.imageInterpolation = previous
    }

    // MARK: - Text

    /// One line placed in `area` by `align`, shrunk until it fits the width.
    private static func drawFittedLine(_ text: String, font: NSFont, color: NSColor, in area: CGRect, align: CardStyle.Alignment, top: CGFloat, lineHeight: CGFloat) {
        var f = font
        var size = font.pointSize
        while size > 14, (text as NSString).size(withAttributes: [.font: f]).width > area.width {
            size -= 2
            f = NSFont(descriptor: font.fontDescriptor, size: size) ?? f
        }
        drawLines([text], font: f, color: color, in: area, align: align, top: top, lineHeight: max(lineHeight, size * 1.1))
    }

    /// Lines placed in `area` by `align`, from `top` down (top-left origin, text counter-flipped).
    private static func drawLines(_ lines: [String], font: NSFont, color: NSColor, in area: CGRect, align: CardStyle.Alignment, top: CGFloat, lineHeight: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var y = top
        for line in lines {
            if !line.isEmpty, let context = NSGraphicsContext.current?.cgContext {
                let text = line as NSString
                let size = text.size(withAttributes: attrs)
                let x: CGFloat
                switch align {
                case .left: x = area.minX
                case .centre: x = area.midX - size.width / 2
                case .right: x = area.maxX - size.width
                }
                context.saveGState()
                context.translateBy(x: x, y: y + (lineHeight + size.height) / 2 - (lineHeight - size.height) / 2)
                context.scaleBy(x: 1, y: -1)
                text.draw(at: .zero, withAttributes: attrs)
                context.restoreGState()
            }
            y += lineHeight
        }
    }
}
