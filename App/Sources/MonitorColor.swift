import SwiftUI

/// Colours that tell monitors apart. The index travels in Bonjour, so camera and monitor agree.
enum MonitorColor {
    static let all: [(name: String, color: Color)] = [
        ("Blau", .blue),
        ("Grün", .green),
        ("Orange", .orange),
        ("Lila", .purple),
        ("Rot", .red),
        ("Gelb", .yellow),
        ("Türkis", .teal),
        ("Pink", .pink),
    ]

    static func name(_ index: Int?) -> String {
        guard let index, all.indices.contains(index) else { return "" }
        return all[index].name
    }

    static func color(_ index: Int?) -> Color {
        guard let index, all.indices.contains(index) else { return .gray }
        return all[index].color
    }

    /// A stable default per installation, so two monitors rarely start with the same colour.
    static func defaultIndex(for id: String) -> Int {
        Int(id.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % UInt32(all.count))
    }
}

/// Colour dot plus name, e.g. "● Halle links".
struct MonitorBadge: View {
    var name: String
    var color: Int?

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(MonitorColor.color(color)).frame(width: 14, height: 14)
            Text(name).font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(0.55), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(MonitorColor.name(color))")
    }
}
