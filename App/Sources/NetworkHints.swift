import Network
import Observation
import SwiftUI
import Transport

/// Whether the device has a Wi-Fi interface it can use right now.
///
/// iOS does not tell apps whether the Wi-Fi radio is on. Without a joined network the interface
/// may be missing even though peer-to-peer Wi-Fi works, so this only supports a gentle question
/// in the UI, never a firm statement.
@MainActor
@Observable
final class WiFiStatus {
    private(set) var hasWiFi = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let hasWiFi = path.availableInterfaces.contains { $0.type == .wifi }
            Task { @MainActor in self?.hasWiFi = hasWiFi }
        }
        monitor.start(queue: DispatchQueue(label: "rewynd.wifi-status"))
    }

    func stop() {
        monitor.cancel()
    }
}

/// A short explanation why nothing is found, with a way to fix it where there is one.
struct NetworkHint: View {
    enum Kind: Equatable {
        case localNetworkDenied
        case maybeWiFiOff
        case nothingFound(peer: String)
        case other(String)
    }

    var kind: Kind

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if kind == .localNetworkDenied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Theme.onAccent)
                .font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.signal.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.signal.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private var symbol: String {
        switch kind {
        case .localNetworkDenied: "lock.shield"
        case .maybeWiFiOff: "wifi.slash"
        case .nothingFound: "magnifyingglass"
        case .other: "exclamationmark.triangle"
        }
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .localNetworkDenied: "Local network not allowed"
        case .maybeWiFiOff: "Is Wi-Fi switched on?"
        case .nothingFound: "Nothing found yet"
        case .other: "Network problem"
        }
    }

    private var message: LocalizedStringKey {
        switch kind {
        case .localNetworkDenied:
            "Without this permission camera and monitor can't find each other. Turn on “Local Network” for Rewynd in Settings."
        case .maybeWiFiOff:
            "A Wi-Fi network isn't needed, but Wi-Fi must be switched on on both devices."
        case .nothingFound(let peer):
            "Is the other device running “\(peer)” and nearby?"
        case .other(let text):
            "\(text)"
        }
    }
}

extension NetworkHint.Kind {
    /// Picks the most useful hint, or nil while it is too early to worry.
    static func choose(problem: NetworkProblem?, hasWiFi: Bool, searchingLong: Bool, peer: String) -> Self? {
        if problem == .localNetworkDenied { return .localNetworkDenied }
        guard searchingLong else { return nil }
        if !hasWiFi { return .maybeWiFiOff }
        if case .other(let text) = problem { return .other(text) }
        return .nothingFound(peer: peer)
    }
}
