import Foundation
import Media
import Network
import Synchronization

/// Network settings shared by camera and monitor.
public enum RewyndNetwork {
    /// Must match `NSBonjourServices` in Info.plist.
    public static let serviceType = "_rewynd._tcp"
    /// TXT record key carrying the monitor's ID.
    static let monitorIDKey = "id"
    /// TXT record key carrying the monitor's colour.
    static let colorKey = "c"

    /// TLS 1.2 with pre-shared keys. A listener may hold several keys, a client offers one.
    public static func parameters(keys: [(key: Data, identity: String)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        for (key, identity) in keys {
            sec_protocol_options_add_pre_shared_key(options, dispatchData(key) as __DispatchData,
                                                    dispatchData(Data(identity.utf8)) as __DispatchData)
        }
        // PSK cipher suites exist only up to TLS 1.2 in Network.framework.
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        return parameters(tls: tls)
    }

    private static func dispatchData(_ data: Data) -> DispatchData {
        data.withUnsafeBytes { DispatchData(bytes: $0) }
    }

    /// Without encryption. Only for tests of the plain protocol.
    public static func parameters() -> NWParameters {
        parameters(tls: nil)
    }

    private static func parameters(tls: NWProtocolTLS.Options?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // Allows Wi-Fi peer-to-peer (AWDL), so it works without a router.
        parameters.includePeerToPeer = true
        parameters.serviceClass = .interactiveVideo
        return parameters
    }
}

/// Why discovery or listening does not work, as far as the app can tell.
public enum NetworkProblem: Hashable, Sendable {
    /// The user did not allow local network access (Settings › Privacy › Local Network).
    case localNetworkDenied
    case other(String)

    public init(_ error: NWError) {
        // kDNSServiceErr_PolicyDenied: local network access is not allowed for this app.
        if case .dns(let code) = error, code == -65570 {
            self = .localNetworkDenied
        } else {
            self = .other(error.localizedDescription)
        }
    }
}

/// A TCP connection that sends and receives `WireMessage`s.
///
/// Events are delivered on the connection's private queue, in order. After `.closed`
/// nothing more is delivered.
public final class MessageConnection: Sendable {
    public enum Event: Sendable {
        case ready
        /// No route right now; Network.framework keeps trying.
        case waiting(String)
        case message(WireMessage, arrival: Timestamp)
        /// The TLS handshake failed: unknown or wrong key. Followed by `.closed`.
        case authenticationFailed
        /// Not ready within the handshake timeout. Followed by `.closed`.
        ///
        /// Over a Bonjour service endpoint a rejected key never surfaces as an error: the connection
        /// just stays in `preparing`. So this can mean a wrong key or an unreachable peer.
        case handshakeTimedOut
        /// The connection is gone. `reason` is nil when it was closed on purpose.
        case closed(reason: String?)
    }

    public typealias Handler = @Sendable (Event) -> Void

    private struct State {
        var decoder = WireDecoder()
        var handler: Handler?
        var pendingBytes = 0
        var lastReceived: Timestamp
        var closed = false
        var timerResumed = false
        var isReady = false
    }

    /// Without any data for this long, the peer counts as gone. Both sides send heartbeats.
    public static let idleTimeout: Duration = .seconds(4)
    public static let heartbeatInterval: Duration = .seconds(1)
    public static let defaultHandshakeTimeout: Duration = .seconds(10)

    public let endpoint: NWEndpoint
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let clock: any MonotonicClock
    private let state: Mutex<State>
    private let timer: DispatchSourceTimer
    private let handshakeTimeout: Duration

    /// Wraps an incoming connection from a listener.
    public init(connection: NWConnection, handshakeTimeout: Duration = defaultHandshakeTimeout,
                clock: any MonotonicClock = SystemClock()) {
        self.connection = connection
        self.handshakeTimeout = handshakeTimeout
        self.endpoint = connection.endpoint
        self.clock = clock
        self.queue = DispatchQueue(label: "rewynd.connection", qos: .userInteractive)
        self.state = Mutex(State(lastReceived: clock.now()))
        self.timer = DispatchSource.makeTimerSource(queue: queue)
    }

    /// Opens a connection to a monitor.
    public convenience init(to endpoint: NWEndpoint, parameters: NWParameters,
                            handshakeTimeout: Duration = defaultHandshakeTimeout, clock: any MonotonicClock = SystemClock()) {
        self.init(connection: NWConnection(to: endpoint, using: parameters), handshakeTimeout: handshakeTimeout, clock: clock)
    }

    /// Starts the connection. `handler` receives all events.
    public func start(handler: @escaping Handler) {
        state.withLock {
            $0.handler = handler
            $0.lastReceived = clock.now()
        }
        connection.stateUpdateHandler = { [weak self] newState in
            self?.handle(newState)
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(handshakeTimeout.nanoseconds / 1_000_000))) { [weak self] in
            guard let self, !self.state.withLock({ $0.isReady || $0.closed }) else { return }
            self.deliver(.handshakeTimedOut)
            self.close(reason: "No handshake within \(Int(self.handshakeTimeout.seconds)) s")
        }
    }

    /// Bytes handed to the network that have not been sent yet.
    public var pendingBytes: Int {
        state.withLock { $0.pendingBytes }
    }

    public func send(_ message: WireMessage) {
        let data = message.encoded()
        let size = data.count
        state.withLock { $0.pendingBytes += size }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.state.withLock { $0.pendingBytes -= size }
            if let error {
                self.close(reason: "Send failed: \(error.localizedDescription)")
            }
        })
    }

    /// Closes the connection. The handler gets `.closed(reason: nil)`.
    public func cancel() {
        queue.async { self.close(reason: nil) }
    }

    // MARK: Internals

    private func handle(_ newState: NWConnection.State) {
        switch newState {
        case .ready:
            state.withLock { $0.isReady = true }
            deliver(.ready)
            startHeartbeat()
            receive()
        case .waiting(let error):
            if case .tls = error, !state.withLock({ $0.isReady }) {
                deliver(.authenticationFailed)
                close(reason: error.localizedDescription)
            } else {
                deliver(.waiting(error.localizedDescription))
            }
        case .failed(let error):
            // Only a failed handshake says the key was refused; a TLS error later is just a broken connection.
            if case .tls = error, !state.withLock({ $0.isReady }) {
                deliver(.authenticationFailed)
            }
            close(reason: error.localizedDescription)
        case .cancelled:
            close(reason: nil)
        default:
            break
        }
    }

    private func startHeartbeat() {
        let interval = DispatchTimeInterval.milliseconds(Int(Self.heartbeatInterval.nanoseconds / 1_000_000))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let idle = self.clock.now() - self.state.withLock { $0.lastReceived }
            if idle > Self.idleTimeout {
                self.close(reason: "No data for \(Int(idle.seconds)) s")
            } else {
                self.send(.heartbeat)
            }
        }
        state.withLock { $0.timerResumed = true }
        timer.resume()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let arrival = self.clock.now()
                let result = self.state.withLock { state -> Result<[WireMessage], Error> in
                    state.lastReceived = arrival
                    return Result { try state.decoder.feed(data) }
                }
                switch result {
                case .success(let messages):
                    for message in messages {
                        self.deliver(.message(message, arrival: arrival))
                    }
                case .failure(let error):
                    self.close(reason: "Protocol error: \(error)")
                    return
                }
            }
            if let error {
                self.close(reason: error.localizedDescription)
            } else if isComplete {
                self.close(reason: "Closed by peer")
            } else {
                self.receive()
            }
        }
    }

    private func deliver(_ event: Event) {
        let handler = state.withLock { $0.closed ? nil : $0.handler }
        handler?(event)
    }

    private func close(reason: String?) {
        let (alreadyClosed, handler, timerResumed) = state.withLock { state -> (Bool, Handler?, Bool) in
            let result = (state.closed, state.handler, state.timerResumed)
            state.closed = true
            state.handler = nil
            return result
        }
        guard !alreadyClosed else { return }
        timer.setEventHandler {}
        // A dispatch source must not be released while suspended.
        if !timerResumed {
            timer.resume()
        }
        timer.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        handler?(.closed(reason: reason))
    }
}
