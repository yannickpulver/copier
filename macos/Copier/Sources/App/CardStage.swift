import SwiftUI

/// The layout the screens around the card share: a card, a title and what to do next. The
/// card and title keep their place from one screen to the next.
struct CardStage<Card: View, Detail: View>: View {
    let title: String
    var subtitle: String?
    var subtitleLines = 1
    @ViewBuilder var card: Card
    @ViewBuilder var detail: Detail

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            VStack(spacing: 14) {
                card
                    .frame(width: GlowingCard.size.width, height: GlowingCard.size.height, alignment: .bottom)
                    .padding(.bottom, 8)
                VStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                    if let subtitle {
                        Text(subtitle)
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(subtitleLines)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }
                }
                .lineLimit(1)
                detail
            }
            .frame(height: 320, alignment: .top)
            Spacer(minLength: 12)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 40)
    }
}

/// An inserted card, filled with the glow. A light runs over it while it is scanned.
struct GlowingCard: View {
    static let size = CGSize(width: 104, height: 135)

    var isScanning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CardGlow(style: .filled)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4.5) {
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(Color(red: 0.11, green: 0.03, blue: 0).opacity(0.34))
                            .frame(width: 8.5, height: 23)
                    }
                }
                .padding(.top, 10)
                .padding(.trailing, 9.5)
            }
            .overlay { if isScanning { ScanLight(isStill: reduceMotion) } }
            .clipShape(CardShape())
            .overlay(CardShape().stroke(.white.opacity(0.35), lineWidth: 1.3))
            .background {
                Ellipse()
                    .fill(Theme.glow.opacity(0.35))
                    .padding(.horizontal, -8)
                    .offset(y: 12)
                    .blur(radius: 26)
            }
            .frame(width: Self.size.width, height: Self.size.height)
            .accessibilityHidden(true)
    }
}

/// The light that runs down the card. With Reduce Motion it rests in the middle.
private struct ScanLight: View {
    let isStill: Bool
    @State private var isDown = false

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.white.opacity(0), .white.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                .frame(height: 46)
            Rectangle().fill(.white).frame(height: 1.5)
        }
        .offset(y: isStill ? 0 : isDown ? 95 : -95)
        .onAppear {
            guard !isStill else { return }
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: false)) { isDown = true }
        }
    }
}

/// A memory card with its cut corner at the top left.
struct CardShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = rect.width * 0.115, cut = rect.width * 0.27
        return Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY + cut * 1.15), tangent2End: CGPoint(x: rect.minX + cut, y: rect.minY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.minX + cut, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
            path.closeSubpath()
        }
    }
}
