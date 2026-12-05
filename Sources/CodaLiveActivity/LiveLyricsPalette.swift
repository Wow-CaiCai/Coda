#if os(iOS)
import SwiftUI

/// Colors for the lyrics Live Activity, derived from the artwork tint.
///
/// The Dynamic Island is always black, and the lock-screen banner gets a
/// darkened artwork color, so the text stays light in every case and only the
/// accent (progress bars, keyline, buttons) and banner background vary per song.
public enum LiveLyricsPalette {

    /// Splits 0xRRGGBB into 0...1 components.
    private static func components(_ rgb: UInt32) -> (Double, Double, Double) {
        (Double((rgb >> 16) & 0xFF) / 255, Double((rgb >> 8) & 0xFF) / 255, Double(rgb & 0xFF) / 255)
    }

    /// Lock-screen banner background: the tint mixed 70 % toward black, so
    /// white text keeps enough contrast whatever the artwork looks like.
    public static func background(_ tint: UInt32?) -> Color {
        guard let tint else { return Color(red: 0.08, green: 0.08, blue: 0.09) }
        let (r, g, b) = components(tint)
        return Color(red: r * 0.3, green: g * 0.3, blue: b * 0.3)
    }

    /// Accent for progress bars, keyline and buttons: the tint mixed 55 %
    /// toward white so it reads on black (Dynamic Island) and on `background`.
    /// Without a tint (artwork not loaded yet) a neutral soft white, so the
    /// UI never flashes an unrelated color.
    public static func accent(_ tint: UInt32?) -> Color {
        guard let tint else { return Color.white.opacity(0.85) }
        let (r, g, b) = components(tint)
        return Color(red: r + (1 - r) * 0.55, green: g + (1 - g) * 0.55, blue: b + (1 - b) * 0.55)
    }

    /// Text color of a lyric line by voice (see `ContentState.voice`):
    /// main voice white, second voice light blue, group light violet.
    public static func voice(_ voice: Int) -> Color {
        switch voice {
        case 1: return Color(red: 0.62, green: 0.82, blue: 1.0)
        case 2: return Color(red: 0.84, green: 0.76, blue: 1.0)
        default: return .white
        }
    }
}
#endif
