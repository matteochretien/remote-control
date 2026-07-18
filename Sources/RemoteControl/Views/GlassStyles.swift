import SwiftUI

/// Applies a Liquid Glass surface, degrading to a solid material when the user has
/// enabled Reduce Transparency.
struct GlassPanelModifier<S: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(.regularMaterial, in: shape)
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    func glassPanel() -> some View {
        modifier(GlassPanelModifier(shape: RoundedRectangle(cornerRadius: 16, style: .continuous)))
    }

    func glassPanel<S: Shape>(_ shape: S) -> some View {
        modifier(GlassPanelModifier(shape: shape))
    }
}

/// A soft, layered background that gives the glass surfaces something to refract.
struct AppBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            LinearGradient(
                colors: scheme == .dark
                    ? [Color(white: 0.10), Color(white: 0.05)]
                    : [Color(white: 0.96), Color(white: 0.90)],
                startPoint: .top, endPoint: .bottom
            )
            RadialGradient(
                colors: [Color.accentColor.opacity(scheme == .dark ? 0.28 : 0.18), .clear],
                center: .topLeading, startRadius: 0, endRadius: 620
            )
            RadialGradient(
                colors: [Color.purple.opacity(scheme == .dark ? 0.22 : 0.12), .clear],
                center: .bottomTrailing, startRadius: 0, endRadius: 680
            )
        }
        .ignoresSafeArea()
    }
}

extension ByteCountFormatter {
    static let file: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
}

extension FileManager {
    /// Human-readable size string for a byte count.
    static func sizeString(_ bytes: UInt64) -> String {
        ByteCountFormatter.file.string(fromByteCount: Int64(bytes))
    }
}
