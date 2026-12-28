import SwiftUI

/// The app's palette and what each tone means. All colours come from here.
///
/// - Twilight (base) and Linen (text): background, surfaces, text; Lavender Gray for secondary text.
/// - Apricot (accent): controls.
/// - Muted Pool: the delayed mode, i.e. normal operation.
/// - Lavender: the loop.
/// - Deep Blush (signal): "on air" and attention: live, a camera that is sending, warnings, errors.
///
/// Colour never carries meaning alone: every coloured state also has a symbol or text, so the app
/// stays readable in grayscale, with colour blindness and with Increase Contrast (each asset has a
/// high-contrast variant).
enum Theme {
    static let background = Color("RWBackground")
    static let surface = Color("RWSurface")
    static let line = Color("RWLine")
    static let text = Color("RWText")
    static let textSecondary = Color("RWTextSecondary")

    static let accent = Color("RWAccent")
    static let onAccent = Color("RWOnAccent")
    static let delayed = Color("RWDelayed")
    static let onDelayed = Color("RWOnDelayed")
    static let loop = Color("RWLoop")
    static let onLoop = Color("RWOnLoop")
    static let signal = Color("RWSignal")
    static let onSignal = Color("RWOnSignal")

    /// Translucent chrome over the video picture.
    static var chrome: Color { surface.opacity(0.85) }
    /// Height of the back button and pills in the top bar, before Dynamic Type scaling.
    static let barHeight: CGFloat = 40
}

/// What the monitor shows. Each has its own tone and symbol.
enum DisplayMode: Hashable {
    case live
    case delayed
    case loop

    var color: Color {
        switch self {
        case .live: Theme.signal
        case .delayed: Theme.delayed
        case .loop: Theme.loop
        }
    }

    /// Text and symbols on a fill of `color`.
    var onColor: Color {
        switch self {
        case .live: Theme.onSignal
        case .delayed: Theme.onDelayed
        case .loop: Theme.onLoop
        }
    }

    var symbol: String {
        switch self {
        case .live: "dot.radiowaves.left.and.right"
        case .delayed: "clock"
        case .loop: "gobackward"
        }
    }
}
