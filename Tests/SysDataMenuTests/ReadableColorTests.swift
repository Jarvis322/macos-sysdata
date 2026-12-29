import SwiftUI
import Testing
@testable import SysDataMenu

@Suite("Readable colours")
struct ReadableColorTests {
    private static let colors: [Color] = [.green, .orange, .red, .blue, .yellow, .pink, .purple, .gray, .secondary]

    private static func environment(_ scheme: ColorScheme) -> EnvironmentValues {
        var values = EnvironmentValues()
        values.colorScheme = scheme
        return values
    }

    @Test("Coloured text reaches 4.5:1 on a pale fill of itself", arguments: colors, [ColorScheme.light, .dark])
    func text(color: Color, scheme: ColorScheme) {
        let environment = Self.environment(scheme)
        let window = scheme == .dark ? RGB(0.16, 0.16, 0.16) : RGB(0.93, 0.93, 0.93)
        let text = RGB(color.readable.resolve(in: environment), over: window)
        let badge = window.mixed(with: RGB(color.resolve(in: environment), over: window), by: 0.18)
        #expect(text.contrast(with: badge) >= 4.49)
        #expect(text.contrast(with: window) >= 4.49)
    }

    @Test("A white label reaches 4.5:1 on a fill", arguments: colors, [ColorScheme.light, .dark])
    func fill(color: Color, scheme: ColorScheme) {
        let fill = RGB(color.underWhite.resolve(in: Self.environment(scheme)), over: .white)
        #expect(fill.contrast(with: .white) >= 4.49)
    }

    @Test("A colour that is already readable is left alone")
    func unchanged() {
        let result = RGB.black.moved(toward: .white, contrasting: .white)
        #expect(result.contrast(with: .white) > 20.9)
    }
}
