import SwiftUI

/// The idea in three phases, before the role choice on first launch and from it later.
/// Each phase uses the switcher's symbol, name and colour, so the screen and the monitor match;
/// symbol, number and text carry the meaning, the colour only repeats it.
struct WelcomeScreen: View {
    var done: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                content
                    // Centred when it fits, scrolls with large text.
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Theme.background)
    }

    private var content: some View {
            VStack(spacing: 32) {
                VStack(spacing: 8) {
                    Text("So funktioniert Rewynd")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                    Text("Einmal machen, beliebig oft ansehen.")
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) { phases }
                        .frame(minWidth: 840)
                    VStack(spacing: 16) { phases }
                }
                .frame(maxWidth: 1000)

                Label("iPhone filmt, iPad zeigt. Alles bleibt auf deinen Geräten.", systemImage: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)

                Button(action: done) {
                    Text("Los geht's")
                        .font(.headline)
                        .foregroundStyle(Theme.onAccent)
                        .frame(maxWidth: 320, minHeight: 50)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(32)
    }

    @ViewBuilder private var phases: some View {
        PhaseCard(number: 1, mode: .live, name: String(localized: "Live"), title: String(localized: "Ausrichten"),
                  text: String(localized: "Stell die Kameras auf und schau live, ob alles im Bild ist."))
        PhaseCard(number: 2, mode: .delayed, name: String(localized: "Delay"), title: String(localized: "Üben"),
                  text: String(localized: "Das Bild kommt verzögert. Mach deine Übung so lange, bis du meinst, sie sitzt, und schau dir zwischendurch zu."))
        PhaseCard(number: 3, mode: .loop, name: String(localized: "Replay"), title: String(localized: "Anschauen"),
                  text: String(localized: "Halte die letzten Sekunden fest, schau sie langsam und Bild für Bild an und sichere sie in Fotos."))
    }
}

private struct PhaseCard: View {
    var number: Int
    var mode: DisplayMode
    var name: String
    var title: String
    var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(verbatim: "\(number)")
                    .font(.headline.monospacedDigit())
                    .frame(width: 32, height: 32)
                    .overlay(Circle().strokeBorder(Theme.line, lineWidth: 1.5))
                Label(name, systemImage: mode.symbol)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .foregroundStyle(mode.onColor)
                    .background(mode.color, in: Capsule())
            }
            Text(title)
                .font(.title2.bold())
            Text(text)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Schritt \(number), \(name): \(title). \(text)"))
    }
}
