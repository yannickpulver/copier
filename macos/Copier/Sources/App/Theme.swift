import SwiftUI

/// The type, shape and color tokens from the design. Almost everything maps to a
/// system color so the app follows light and dark mode on its own. Blue is the accent; the orange glow
/// belongs to the screens before Review.
enum Theme {
    // Type
    static let body = Font.system(size: 13)
    static let bodyMedium = Font.system(size: 13, weight: .medium)
    static let bodySemibold = Font.system(size: 13, weight: .semibold)
    static let secondary = Font.system(size: 12)
    static let caption = Font.system(size: 11, weight: .semibold)
    static let sectionTitle = Font.system(size: 14, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced)
    static let big = Font.system(size: 38, weight: .semibold)

    // Shape
    static let controlRadius: CGFloat = 8
    static let listRadius: CGFloat = 10
    static let fieldRadius: CGFloat = 6

    // Color
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let hairline = Color(nsColor: .separatorColor)
    static let fieldBackground = Color(nsColor: .windowBackgroundColor)
    static let success = Color(nsColor: .systemGreen)
    static let warning = Color(nsColor: .systemOrange)
    static let glow = Color(red: 1, green: 0.42, blue: 0.07)
    /// White in dark mode, black in light mode, and the text on it.
    static let neutral = Color(nsColor: .labelColor)
    static let onNeutral = Color(nsColor: .windowBackgroundColor)
}

/// The main button on the glow, where the blue accent would clash. It keeps its fill in an
/// inactive window; the system's prominent style drops it there and leaves dark text on dark.
struct NeutralProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.bodyMedium)
            .foregroundStyle(Theme.onNeutral)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(Theme.neutral, in: .capsule)
            .contentShape(.capsule)
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
    }
}

extension ButtonStyle where Self == NeutralProminentButtonStyle {
    static var neutralProminent: Self { Self() }
}

/// A grouped list container: surface fill, hairline border, 10 pt corners, no shadow.
struct GroupedBox<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(Theme.surface)
        .clipShape(.rect(cornerRadius: Theme.listRadius))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.listRadius)
                .strokeBorder(Theme.hairline, lineWidth: 1)
        )
    }
}

/// The small grey/blue tag chips: `backed up`, `other`, `existing`.
struct TagChip: View {
    let text: String
    var accented: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(accented ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accented ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(.quaternary))
            .clipShape(.rect(cornerRadius: 4))
    }
}

/// An inline success, warning or error banner, used for finished copies, unreachable
/// sources and missing space.
struct InlineBanner: View {
    enum Kind { case success, warning, error }

    let kind: Kind
    let message: String
    var actions: [Action] = []

    struct Action {
        let title: String
        let run: () -> Void
    }

    private var tint: Color {
        switch kind {
        case .success: Theme.success
        case .warning: Theme.warning
        case .error: Color(nsColor: .systemRed)
        }
    }

    private var symbol: String {
        switch kind {
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.octagon"
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            // No fixedSize here: a vertically fixed Text reports a huge minimum height
            // when measured at zero width, which made the whole window layout overflow.
            Text(message)
                .font(Theme.body)
            Spacer(minLength: 8)
            ForEach(actions, id: \.title) { action in
                Button(action.title, action: action.run)
                    .buttonStyle(.link)
                    .font(Theme.secondary)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(tint.opacity(0.12))
        .clipShape(.rect(cornerRadius: Theme.controlRadius))
    }
}
