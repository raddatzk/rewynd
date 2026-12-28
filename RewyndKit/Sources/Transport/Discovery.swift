import Foundation
import Network
import Synchronization

/// A monitor found via Bonjour.
public struct DiscoveredMonitor: Hashable, Identifiable, Sendable {
    public var name: String
    public var endpoint: NWEndpoint
    public var id: NWEndpoint { endpoint }

    public init(name: String, endpoint: NWEndpoint) {
        self.name = name
        self.endpoint = endpoint
    }
}

/// Camera side: finds monitors on the local network and via Wi-Fi peer-to-peer.
public final class MonitorBrowser: Sendable {
    public enum Event: Sendable {
        case monitors([DiscoveredMonitor])
        /// Browsing failed, e.g. local network access was denied.
        case failed(String)
    }

    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "rewynd.browser")

    public init() {
        browser = NWBrowser(for: .bonjour(type: RewyndNetwork.serviceType, domain: nil), using: RewyndNetwork.parameters())
    }

    public func start(handler: @escaping @Sendable (Event) -> Void) {
        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                handler(.failed(error.localizedDescription))
            case .waiting(let error):
                handler(.failed(error.localizedDescription))
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { results, _ in
            let monitors = results.compactMap { result -> DiscoveredMonitor? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return DiscoveredMonitor(name: name, endpoint: result.endpoint)
            }
            handler(.monitors(monitors.sorted { $0.name < $1.name }))
        }
        browser.start(queue: queue)
    }

    public func stop() {
        browser.cancel()
    }
}

/// Monitor side: advertises the monitor and accepts camera connections.
public final class MonitorListener: Sendable {
    public enum Event: Sendable {
        case ready(port: UInt16)
        case connection(MessageConnection)
        case failed(String)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "rewynd.listener")

    /// - Parameter serviceName: Bonjour name, usually the device name. Nil to skip advertising (tests).
    public init(serviceName: String?, port: NWEndpoint.Port = .any) throws {
        listener = try NWListener(using: RewyndNetwork.parameters(), on: port)
        if let serviceName {
            listener.service = NWListener.Service(name: serviceName, type: RewyndNetwork.serviceType)
        }
    }

    public func start(handler: @escaping @Sendable (Event) -> Void) {
        listener.stateUpdateHandler = { [listener] state in
            switch state {
            case .ready:
                handler(.ready(port: listener.port?.rawValue ?? 0))
            case .failed(let error):
                handler(.failed(error.localizedDescription))
            default:
                break
            }
        }
        listener.newConnectionHandler = { connection in
            handler(.connection(MessageConnection(connection: connection)))
        }
        listener.start(queue: queue)
    }

    public func stop() {
        listener.cancel()
    }
}
