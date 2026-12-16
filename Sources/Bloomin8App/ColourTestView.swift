import Bloomin8Core
import SwiftUI

/// Settings → Frames → "Colour test card": sends a card of one flat block per
/// panel colour, to see how the frame really draws each.
struct ColourTestView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var controller: PhotoController
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Shows a block of each colour the panel can draw, with its name and values. Use it to judge how the frame renders colours; card colours are chosen from these.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Send Colour Test Card") {
                    guard let image = CardRenderer.colourTestCard(width: settings.renderWidth, height: settings.renderHeight),
                          let jpeg = ImageCanvas.jpegData(image) else {
                        message = "Couldn't draw the card."
                        return
                    }
                    var card = MuseumCard()
                    card.title = "Colour test"
                    card.notes = "The six colours the panel can show."
                    Task { await controller.showCardImage(jpeg: jpeg, card: card.normalized()) }
                }
                .disabled(controller.isBusy || settings.deviceIP.isEmpty)
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            Text("It goes in the “Messages” gallery on the frame and stays until you delete it.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }
}
