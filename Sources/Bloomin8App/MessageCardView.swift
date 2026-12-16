import Bloomin8Core
import AppKit
import SwiftUI

/// Make a card by hand and put it on the frame: a message, a Wi-Fi sign-in QR
/// code, or a QR code for any link or text. Drawn black on white, which the
/// e-ink panel shows most crisply.
struct MessageCardView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController

    @State private var content = CardContent()
    @State private var showStyle = true
    @State private var preview: NSImage?
    @State private var message: String?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("", selection: $content.kind) {
                        ForEach(CardContent.Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    switch content.kind {
                    case .message: messageFields
                    case .wifi: wifiFields
                    case .qr: qrFields
                    }

                    DisclosureGroup("Style", isExpanded: $showStyle) { styleControls }

                    HStack {
                        Button("Show on Frame") {
                            guard let jpeg = renderJPEG() else { return }
                            Task { await controller.showCardImage(jpeg: jpeg, card: content.museumCard) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!content.isReady || controller.isBusy)
                        Button("Save Image…") { saveImage() }
                            .disabled(!content.isReady)
                    }
                    if let message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Cards are kept in a “Messages” gallery on the frame. They stay there until you delete them, so remove a Wi-Fi card from that gallery when it's no longer wanted. Anything on the frame can be read by anyone in the room.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(20)
            }
            .frame(width: 360)

            Divider()

            VStack {
                Spacer()
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12))
                    if let preview, content.isReady {
                        Image(nsImage: preview)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .shadow(radius: 2)
                    } else {
                        Text("Fill in the details to see the card.").foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(CGFloat(settings.renderWidth) / CGFloat(max(1, settings.renderHeight)), contentMode: .fit)
                .padding(24)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
        .onAppear { content.style = settings.cardStyle }
        .onChange(of: content.style) { settings.cardStyle = $0 }
        .task(id: content) {
            // A beat after the last keystroke, so typing doesn't redraw every letter.
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, content.isReady else { preview = nil; return }
            let snapshot = content
            let width = settings.renderWidth, height = settings.renderHeight
            preview = await Task.detached(priority: .userInitiated) {
                CardRenderer.render(snapshot, width: width, height: height)
            }.value
        }
    }

    // MARK: - Fields

    private var messageFields: some View {
        Group {
            field("Heading (optional)", text: $content.title, prompt: "e.g. Note")
            VStack(alignment: .leading, spacing: 4) {
                Text("Message").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $content.body)
                    .font(.body)
                    .frame(height: 150)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.3)))
            }
            field("Signed (optional)", text: $content.footer, prompt: "e.g. Love, Phil")
        }
    }

    private var wifiFields: some View {
        Group {
            field("Heading", text: $content.title, prompt: "Wi-Fi")
            field("Network name", text: $content.wifiName, prompt: "exactly as it appears")
            if content.wifiSecurity != .none {
                field("Password", text: $content.wifiPassword, prompt: "")
            }
            Picker("Security", selection: $content.wifiSecurity) {
                ForEach(CardContent.WifiSecurity.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Hidden network", isOn: $content.wifiHidden)
            if content.wifiSecurity != .none {
                Toggle("Show the password in words too", isOn: $content.showPassword)
            }
        }
    }

    private var qrFields: some View {
        Group {
            field("Heading (optional)", text: $content.title, prompt: "e.g. Our photos")
            field("Link or text", text: $content.qrText, prompt: "https://…")
            field("Under the code", text: $content.caption, prompt: "Scan me")
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - Style

    private var styleControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            presetRow

            swatchRow("Background", selection: $content.style.background)
            swatchRow("Text", selection: $content.style.text)
            swatchRow("Accent", selection: $content.style.accent)
            if content.style.hasNoContrast {
                Label("Text and background are the same colour.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }

            fontPicker("Font", selection: Binding(get: { content.style.bodyFont }, set: { content.style.bodyFont = $0 }))
            Picker("Heading font", selection: $content.style.headingFont) {
                Text("Same as message").tag(CardStyle.FontChoice?.none)
                ForEach(availableFonts) { Text($0.title).tag(CardStyle.FontChoice?.some($0)) }
            }
            HStack {
                Toggle("Bold", isOn: $content.style.bold)
                Toggle("Italic", isOn: $content.style.italic)
                Toggle("CAPS heading", isOn: $content.style.uppercaseHeading)
            }
            .toggleStyle(.checkbox)

            Picker("Align", selection: $content.style.alignment) {
                Image(systemName: "text.alignleft").tag(CardStyle.Alignment.left)
                Image(systemName: "text.aligncenter").tag(CardStyle.Alignment.centre)
                Image(systemName: "text.alignright").tag(CardStyle.Alignment.right)
            }
            .pickerStyle(.segmented)
            .disabled(content.kind != .message)
            Picker("Position", selection: $content.style.vertical) {
                Text("Top").tag(CardStyle.Vertical.top)
                Text("Middle").tag(CardStyle.Vertical.middle)
                Text("Bottom").tag(CardStyle.Vertical.bottom)
            }
            .pickerStyle(.segmented)
            .disabled(content.kind != .message)
            HStack {
                Text("Size").font(.caption).foregroundStyle(.secondary)
                Slider(value: $content.style.sizePercent, in: 30...100)
                Text("\(Int(content.style.sizePercent))%").font(.caption).monospacedDigit().frame(width: 40, alignment: .trailing)
            }
            .disabled(content.kind != .message)
            Picker("Line spacing", selection: $content.style.spacing) {
                ForEach(CardStyle.Spacing.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(content.kind != .message)

            Picker("Border", selection: $content.style.border) {
                ForEach(CardStyle.Border.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Toggle("Quote mark", isOn: $content.style.quoteMark)
                    .disabled(content.kind != .message)
                Toggle("Divider line", isOn: $content.style.divider)
                    .disabled(content.kind != .message)
            }
            .toggleStyle(.checkbox)

            Button("Reset Style") { content.style = CardStyle() }
                .controlSize(.small)
            Text("A QR code stays black on white so phones can read it. Large coloured backgrounds can look grainier on the frame than white; try one and see.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 8)
    }

    private var availableFonts: [CardStyle.FontChoice] { CardStyle.FontChoice.allCases.filter(\.isAvailable) }

    private func fontPicker(_ title: String, selection: Binding<CardStyle.FontChoice>) -> some View {
        Picker(title, selection: selection) {
            ForEach(availableFonts) { Text($0.title).tag($0) }
        }
    }

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Starting points").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 6) {
                ForEach(CardStyle.presets) { preset in
                    let style = preset.style
                    VStack(spacing: 2) {
                        Text("Aa")
                            .font(Font(style.bodyFont.font(size: 18, bold: style.bold, italic: style.italic)))
                            .foregroundColor(Color(nsColor: style.text.nsColor))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(Color(nsColor: style.background.nsColor), in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: style.accent.nsColor), lineWidth: style.border == .none ? 0 : 2))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.4), lineWidth: 0.5))
                        Text(preset.name).font(.caption2).lineLimit(1)
                    }
                    // onTapGesture, not Button: see the SwiftUI quirks noted for lazy grids.
                    .contentShape(Rectangle())
                    .onTapGesture { content.style = style }
                }
            }
        }
    }

    private func swatchRow(_ title: String, selection: Binding<CardStyle.PanelColour>) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
            ForEach(CardStyle.PanelColour.allCases) { colour in
                Circle()
                    .fill(Color(nsColor: colour.nsColor))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
                    .overlay(Circle().stroke(Color.accentColor, lineWidth: selection.wrappedValue == colour ? 3 : 0).padding(-3))
                    .contentShape(Circle())
                    .onTapGesture { selection.wrappedValue = colour }
                    .help(colour.title)
            }
        }
    }

    // MARK: - Output

    private func renderJPEG() -> Data? {
        guard let image = CardRenderer.render(content, width: settings.renderWidth, height: settings.renderHeight),
              let jpeg = ImageCanvas.jpegData(image) else {
            message = "Couldn't draw the card."
            return nil
        }
        return jpeg
    }

    private func saveImage() {
        guard let image = CardRenderer.render(content, width: settings.renderWidth, height: settings.renderHeight),
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Card.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try png.write(to: url)
            message = "Saved \(url.lastPathComponent)."
        } catch {
            message = "Couldn't save: \(error.localizedDescription)"
        }
    }
}
