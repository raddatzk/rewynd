import SwiftUI
import UIKit

/// Each monitor's identification colour: a random hex code, chosen once and changeable in the
/// settings. It only marks the monitor (badge, camera list, lighting up) and is never one of the
/// app's tones, which carry meaning. The monitor's name always stands next to it, so the colour
/// is never the only way to tell monitors apart.
enum IdentityColor {
    /// A random colour that reads well on the dark background: any hue, light and fairly saturated.
    static func random() -> String {
        let color = UIColor(hue: .random(in: 0...1), saturation: .random(in: 0.45...0.7),
                            brightness: .random(in: 0.88...0.98), alpha: 1)
        return hex(from: color) ?? "#36E0D8"
    }

    static func hex(from color: Color) -> String? {
        hex(from: UIColor(color))
    }

    static func hex(from color: UIColor) -> String? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}

extension Color {
    /// `#RRGGBB` or `RRGGBB`; nil for anything else.
    init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}

/// Colour dot plus name, e.g. "● Halle links". The name carries the identity; the dot helps at a glance.
struct MonitorBadge: View {
    var name: String
    var color: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 14, height: 14)
            Text(name).font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: barHeight)
        .background(Theme.chrome, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
    }

    @ScaledMetric(relativeTo: .subheadline) private var barHeight = Theme.barHeight
}

/// Asked once, the first time this device is a monitor. Cameras show this name.
struct MonitorNameSetup: View {
    var submit: (String) -> Void
    var onCancel: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "play.rectangle")
                .font(.system(size: 48))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text("Wie heißt dieser Monitor?")
                    .font(.title.bold())
                Text("Der Name erscheint auf den Kameras. Bei mehreren Monitoren hilft er, den richtigen zu wählen. Du kannst ihn später in den Einstellungen ändern.")
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            TextField("z. B. Halle links", text: $name)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .focused($focused)
                .onSubmit { if !trimmed.isEmpty { submit(trimmed) } }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: 420)
            HStack(spacing: 12) {
                Button("Abbrechen", action: onCancel)
                    .buttonStyle(.bordered)
                Button("Weiter") { submit(trimmed) }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(Theme.onAccent)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .onAppear { focused = true }
    }
}
