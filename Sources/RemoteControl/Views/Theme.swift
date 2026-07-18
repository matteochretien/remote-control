import SwiftUI

/// Visual language: plain system surfaces, the user's accent colour, and glass
/// reserved for genuinely floating controls (toolbars, the transfer bar). No
/// decorative gradients — content should read like a native Finder window.
enum Theme {
    static let paneCorner: CGFloat = 10
    /// Below this width the browser drops to a single pane with a switcher.
    static let singlePaneThreshold: CGFloat = 720
}

/// The window background: the standard system chrome colour.
struct AppBackground: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
    }
}

/// A content surface — file lists, cards — using the system's control background
/// with a hairline border rather than a tinted glass panel.
struct SurfaceModifier: ViewModifier {
    var corner: CGFloat = Theme.paneCorner

    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            }
    }
}

/// A floating bar that sits above content — this is where glass still earns its
/// keep. Falls back to a solid material under Reduce Transparency.
struct FloatingBarModifier<S: Shape>: ViewModifier {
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
    /// Standard content surface.
    func surface(corner: CGFloat = Theme.paneCorner) -> some View {
        modifier(SurfaceModifier(corner: corner))
    }

    /// Floating control bar.
    func floatingBar<S: Shape>(_ shape: S) -> some View {
        modifier(FloatingBarModifier(shape: shape))
    }

    func floatingBar() -> some View {
        modifier(FloatingBarModifier(shape: Capsule()))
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
