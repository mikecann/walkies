import SwiftUI

/// The review card on the map (ReviewPrompt has when it shows): Mike's face, a line from
/// him, and Write a review or Send feedback. Both always show, whatever you think of it.
struct ReviewCard: View {
    let onReview: () -> Void
    let onFeedback: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Image("MikeFace")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 46, height: 46)
                    .clipShape(.circle)
                    .overlay(Circle().strokeBorder(Color.sand, lineWidth: 1.5))
                    .accessibilityHidden(true)
                Text("Hi, I'm Mike. I make Walkies on my own. A quick review really helps.")
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Room for the ✕.
                    .padding(.trailing, 18)
            }
            HStack(spacing: 10) {
                Button("Write a review", action: onReview)
                    .buttonStyle(CardButtonStyle(fill: .burnt, foreground: .white))
                Button("Send feedback", action: onFeedback)
                    .buttonStyle(CardButtonStyle(fill: .sand, foreground: .ink))
            }
        }
        .padding(16)
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.ink.opacity(0.5))
                    .frame(width: 36, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .padding(4)
        }
        .stickerCard(in: .rect(cornerRadius: 24))
    }
}

/// The card's two buttons: smaller than the big Start walk button, with no white edge,
/// as they sit on the card rather than the map.
private struct CardButtonStyle: ButtonStyle {
    let fill: Color
    let foreground: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(fill, in: .capsule)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}
