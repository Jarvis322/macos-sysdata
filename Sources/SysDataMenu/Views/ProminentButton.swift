import SwiftUI

/// A filled button in a bright colour, with a label that can be read on it.
///
/// The system draws the label white, which on its own orange and green is
/// about 2:1; WCAG asks for 4.5:1. Black on either is above 9:1.
struct ProminentButton: View {
    let title: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) { ProminentLabel(title: title) }
            .buttonStyle(.borderedProminent)
            .tint(tint)
    }
}

/// The colour has to be set on the text itself: the system style ignores one
/// set on the button.
private struct ProminentLabel: View {
    let title: String

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // The fill loses its colour in an inactive window and fades when
        // disabled; the system's own label colour suits both.
        if appearsActive && isEnabled {
            Text(title).foregroundStyle(.black)
        } else {
            Text(title)
        }
    }
}
