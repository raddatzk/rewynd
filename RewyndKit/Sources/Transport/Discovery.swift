import Foundation
import Network
import Synchronization

/// A monitor found via Bonjour.
public struct DiscoveredMonitor: Hashable, Identifiable, Sendable {
    public var name: String
    /// From the Bonjour TXT record; nil for monitors that do not advertise one.
    public var monitorID: String?
    /// Identification colour as hex (`#RRGGBB`) from the TXT record.
    public var color: String?
    public var endpoint: NWEndpoint
    public var id: NWEndpoint { endpoint }

    public init(name: String, monitorID: String?, color: String? = nil, endpoint: NWEndpoint) {
        self.name = name
        self.monitorID = monitorID
        self.color = color
        self.endpoint = endpoint
    }
}

/// Camera side: finds monitors on the local network and via Wi-Fi peer-to-peer.
public final class MonitorBrowser: Sendable {
    public enum Event: Sendable {
        case monitors([DiscoveredMonitor])
        /// Browsing does not work, e.g. local network access was denied.
        case failed(NetworkProblem)
    }

    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "rewynd.browser")

    public init() {
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: RewyndNetwork.serviceType, domain: nil),
                            using: RewyndNetwork.parameters())
    }

    public func start(handler: @escaping @Sendable (Event) -> Void) {
        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                handler(.failed(NetworkProblem(error)))
            case .waiting(let error):
                handler(.failed(NetworkProblem(error)))
            default:
                break
            }
        }
        browser.browseResultsChangedHandler = { results, _ in
            let monitors = results.compactMap { result -> DiscoveredMonitor? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                var monitorID: String?
                var color: String?
                if case .bonjour(let txt) = result.metadata {
                    monitorID = txt[RewyndNetwork.monitorIDKey]
                    color = txt[RewyndNetwork.colorKey]
                }
                return DiscoveredMonitor(name: name, monitorID: monitorID, color: color, endpoint: result.endpoint)
            }
            handler(.monitors(monitors.sorted { $0.name < $1.name }))
        }
        browser.start(queue: queue)
    }

    public func stop() {
        browser.cancel()
    }
}

/// How a monitor presents itself in Bonjour.
public struct MonitorAdvertisement: Hashable, Sendable {
    /// Bonjour service name, chosen by the user (e.g. "Halle links").
    public var name: String
    public var monitorID: String
    /// Identification colour as hex (`#RRGGBB`), so camera and monitor show the same one.
    public var color: String

    public init(name: String, monitorID: String, color: String) {
        self.name = name
        self.monitorID = monitorID
        self.color = color
    }
}

/// Monitor side: advertises the monitor and accepts camera connections.
///
/// The accepted keys and the service name are fixed per `NWListener`, so a change means a new
/// listener on the same port. Connections that were already accepted keep running. A new colour
/// alone only updates the TXT record of the running listener.
public final class MonitorListener: Sendable {
    public enum Event: Sendable {
        case ready(port: UInt16)
        case connection(MessageConnection)
        case failed(NetworkProblem)
    }

    private struct State {
        var listener: NWListener?
        var handler: (@Sendable (Event) -> Void)?
        var port: NWEndpoint.Port
        var keys: [(key: Data, identity: String)] = []
        var advertisement: MonitorAdvertisement?
        /// Counts changes to keys and advertisement, so a restart notices it started with old ones.
        var configVersion = 0
        /// A replacement listener is on its way; further changes are picked up by it.
        var restartPending = false
        var stopped = false
    }

    private let queue = DispatchQueue(label: "rewynd.listener")
    private let state: Mutex<State>
    private let handshakeTimeout: Duration

    /// - Parameters:
    ///   - advertisement: Nil to skip Bonjour (tests that connect by address).
    ///   - handshakeTimeout: For accepted connections. Short, so silent peers cannot hold slots for long.
    public init(advertisement: MonitorAdvertisement?, port: NWEndpoint.Port = .any,
                handshakeTimeout: Duration = .seconds(5)) {
        self.handshakeTimeout = handshakeTimeout
        var initial = State(port: port)
        initial.advertisement = advertisement
        state = Mutex(initial)
    }

    public func start(keys: [(key: Data, identity: String)], handler: @escaping @Sendable (Event) -> Void) throws {
        state.withLock {
            $0.handler = handler
            $0.keys = keys
        }
        try startListener(attempt: 0)
    }

    /// Accept a new set of keys from now on.
    public func update(keys: [(key: Data, identity: String)]) {
        state.withLock {
            $0.keys = keys
            $0.configVersion += 1
        }
        replaceListener()
    }

    /// Start a fresh listener with the same keys and name, e.g. when the app comes back to the
    /// foreground and iOS may have suspended or torn down the old one. Connections stay up.
    public func refresh() {
        state.withLock { $0.configVersion += 1 }
        replaceListener()
    }

    /// Advertise a new name or colour.
    ///
    /// Under the same name only the TXT record changes, and the running listener updates it in
    /// place. Re-registering instead lets browsers on other devices keep the old TXT record
    /// from their cache, so cameras kept showing the old colour.
    public func update(advertisement: MonitorAdvertisement) {
        let updatedInPlace = state.withLock { state -> Bool in
            defer { state.advertisement = advertisement }
            guard let listener = state.listener, !state.restartPending, !state.stopped,
                  state.advertisement?.name == advertisement.name else {
                state.configVersion += 1
                return false
            }
            listener.service = Self.service(for: advertisement)
            return true
        }
        if !updatedInPlace { replaceListener() }
    }

    private static func service(for advertisement: MonitorAdvertisement) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt[RewyndNetwork.monitorIDKey] = advertisement.monitorID
        txt[RewyndNetwork.colorKey] = advertisement.color
        return NWListener.Service(name: advertisement.name, type: RewyndNetwork.serviceType, txtRecord: txt)
    }

    public func stop() {
        let listener = state.withLock { state -> NWListener? in
            state.stopped = true
            defer { state.listener = nil }
            return state.listener
        }
        listener?.cancel()
    }

    private func replaceListener() {
        let (shouldRestart, old) = state.withLock { state -> (Bool, NWListener?) in
            // A restart already on its way picks up the newest keys and advertisement.
            guard !state.restartPending, !state.stopped else { return (false, nil) }
            state.restartPending = true
            return (true, state.listener)
        }
        guard shouldRestart else { return }
        guard let old else {
            queue.async { self.restart(attempt: 0) }
            return
        }
        // The port is only free once the old listener is fully cancelled.
        old.newConnectionHandler = nil
        old.stateUpdateHandler = { [weak self] newState in
            guard let self, case .cancelled = newState else { return }
            self.queue.async { self.restart(attempt: 0) }
        }
        old.cancel()
    }

    private func restart(attempt: Int) {
        do {
            try startListener(attempt: attempt)
        } catch {
            let handler = state.withLock { state in
                state.restartPending = false
                state.listener = nil
                return state.handler
            }
            handler?(.failed(.other(error.localizedDescription)))
        }
    }

    private func startListener(attempt: Int) throws {
        let (port, keys, advertisement, version) = state.withLock { state in
            (state.port, state.keys, state.advertisement, state.configVersion)
        }
        let listener = try NWListener(using: RewyndNetwork.parameters(keys: keys), on: port)
        if let advertisement {
            listener.service = Self.service(for: advertisement)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] newState in
            guard let self, let listener else { return }
            let handler = self.state.withLock { $0.handler }
            switch newState {
            case .ready:
                let port = listener.port ?? .any
                // Keep the port so a replacement listener can take it over.
                self.state.withLock { $0.port = port }
                handler?(.ready(port: port.rawValue))
            case .failed(.posix(.EADDRINUSE)) where attempt < 20:
                // The old socket is not released yet. Changes meanwhile wait for this retry.
                self.state.withLock { $0.restartPending = true }
                listener.stateUpdateHandler = nil
                listener.cancel()
                self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) {
                    self.restart(attempt: attempt + 1)
                }
            case .failed(let error):
                // E.g. iOS tore the listener down while the app was in the background. Try again,
                // backing off, so the monitor comes back without the user doing anything.
                handler?(.failed(NetworkProblem(error)))
                let retry = self.state.withLock { state -> Bool in
                    guard !state.stopped, state.listener === listener, !state.restartPending else { return false }
                    state.restartPending = true
                    return true
                }
                guard retry else { return }
                listener.stateUpdateHandler = nil
                listener.cancel()
                let delay = min(1 << min(attempt, 4), 10)
                self.queue.asyncAfter(deadline: .now() + .seconds(delay)) {
                    self.restart(attempt: attempt + 1)
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            let handler = self?.state.withLock { $0.handler }
            handler?(.connection(MessageConnection(connection: connection, handshakeTimeout: self?.handshakeTimeout ?? .seconds(5))))
        }
        let (stopped, outdated) = state.withLock { state -> (Bool, Bool) in
            guard !state.stopped else { return (true, false) }
            // Stored and released in one step, so no change can slip in between.
            state.listener = listener
            state.restartPending = false
            return (false, state.configVersion != version)
        }
        if stopped { return }
        listener.start(queue: queue)
        if outdated {
            // Keys or name changed while this listener was being created.
            replaceListener()
        }
    }
}
