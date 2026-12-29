import SwiftUI

/// Colours that stay readable as text. The system's secondary grey, and its
/// green, orange and accent as text, are between 2:1 and 4:1 in light mode;
/// WCAG asks for 4.5:1.
extension ShapeStyle where Self == Color {
    /// For supporting text, in place of `.secondary`.
    static var readableSecondary: Color { .primary.opacity(0.75) }
}

extension Color {
    /// This colour as text, on the window or on a pale fill of itself.
    var readable: ReadableColor { ReadableColor(base: self, role: .text) }
    /// This colour as a fill under a white label.
    var underWhite: ReadableColor { ReadableColor(base: self, role: .fillUnderWhite) }
}

/// Moves a colour toward black or white only as far as the contrast needs, so
/// it holds for any accent colour the person has chosen.
struct ReadableColor: ShapeStyle, Equatable {
    enum Role { case text, fillUnderWhite }
    let base: Color
    let role: Role

    static let minimumContrast = 4.5

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let isDark = environment.colorScheme == .dark
        let window = isDark ? RGB(0.16, 0.16, 0.16) : RGB(0.93, 0.93, 0.93)
        let color = RGB(base.resolve(in: environment), over: window)
        let result = switch role {
        case .text:
            color.moved(toward: isDark ? .white : .black, contrasting: window.mixed(with: color, by: 0.18))
        case .fillUnderWhite:
            color.moved(toward: .black, contrasting: .white)
        }
        return Color.Resolved(red: Float(result.red), green: Float(result.green), blue: Float(result.blue))
    }
}

/// An opaque sRGB colour and the WCAG arithmetic on it.
struct RGB {
    static let black = RGB(0, 0, 0)
    static let white = RGB(1, 1, 1)

    let red, green, blue: Double

    init(_ red: Double, _ green: Double, _ blue: Double) {
        (self.red, self.green, self.blue) = (red, green, blue)
    }

    init(_ color: Color.Resolved, over background: RGB) {
        let opaque = RGB(Double(color.red), Double(color.green), Double(color.blue))
        self = background.mixed(with: opaque, by: Double(color.opacity))
    }

    func mixed(with other: RGB, by amount: Double) -> RGB {
        RGB(red + (other.red - red) * amount, green + (other.green - green) * amount, blue + (other.blue - blue) * amount)
    }

    func contrast(with other: RGB) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    func moved(toward end: RGB, contrasting background: RGB) -> RGB {
        for step in 0..<20 {
            let candidate = mixed(with: end, by: Double(step) / 20)
            if candidate.contrast(with: background) >= ReadableColor.minimumContrast { return candidate }
        }
        return end
    }

    private var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}
