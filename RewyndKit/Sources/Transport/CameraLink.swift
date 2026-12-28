import Foundation
import Media
import Network
import Synchronization

/// Camera side: keeps an encrypted connection to one monitor and streams samples to it.
///
/// With a scanned pairing code it pairs first and stores the key the monitor issues. If the
/// connection drops, it reconnects to the same monitor every couple of seconds until `stop()`.
public final class CameraLink: Sendable {
    public enum Credential: Hashable, Sendable {
        /// From the monitor's QR code: pair and get a key of our own.
        case pairing(PairingCode)
        /// Paired before.
        case known(KnownMonitor)

        public var monitorID: String {
            switch self {
            case .pairing(let code): code.monitorID
            case .known(let monitor): monitor.monitorID
            }
        }
    }

    public enum Event: Sendable {
        case connecting
        case connected(monitorName: String)
        /// The monitor issued a key; it is stored and used from now on.
        case paired(KnownMonitor)
        /// The monitor does not accept our key (it forgot us, or the code expired). The link stops.
        case rejected
        /// Several attempts with a known key got no handshake. The monitor may have forgotten this
        /// camera, or it is out of reach; the link keeps trying and the key is kept.
        case notAnswering
        case disconnected(reason: String?)
        /// The monitor asked for a keyframe, or sending resumes after dropping frames.
        case keyframeNeeded
    }

    public struct Statistics: Hashable, Sendable {
        public var sentFrames = 0
        public var droppedFrames = 0
        public var sentBytes = 0
        public var pendingBytes = 0

        public init() {}
    }

    private struct State {
        var monitor: DiscoveredMonitor
        var credential: Credential
        var connection: MessageConnection?
        var isReady = false
        var outgoing = OutgoingStream()
        var pacer = SendPacer()
        var stopped = false
        /// The app is in the background: no connection and no retries until `resume()`.
        var paused = false
        var statistics = Statistics()
        var status: CameraStatus = .running
        var handshakeTimeouts = 0
    }

    public static let retryDelay: Duration = .seconds(2)
    /// Handshake timeouts with a known key before `.notAnswering`.
    public static let timeoutsBeforeNotAnswering = 3

    private let cameraID: String
    private let deviceName: String
    private let store: any PairingStore
    private let handler: @Sendable (Event) -> Void
    private let state: Mutex<State>
    private let queue = DispatchQueue(label: "rewynd.camera-link")
    private let handshakeTimeout: Duration

    public init(monitor: DiscoveredMonitor, credential: Credential, cameraID: String, deviceName: String,
                store: any PairingStore, handshakeTimeout: Duration = MessageConnection.defaultHandshakeTimeout,
                handler: @escaping @Sendable (Event) -> Void) {
        self.handshakeTimeout = handshakeTimeout
        self.cameraID = cameraID
        self.deviceName = deviceName
        self.store = store
        self.handler = handler
        state = Mutex(State(monitor: monitor, credential: credential))
    }

    /// The monitor as last seen in Bonjour.
    public var monitor: DiscoveredMonitor {
        state.withLock { $0.monitor }
    }

    /// The same monitor showed up under a new name or address, e.g. after it was renamed.
    /// The next (re)connect goes there. Ignored for a different monitor.
    public func update(monitor: DiscoveredMonitor) {
        state.withLock { state in
            guard monitor.monitorID != nil, monitor.monitorID == state.monitor.monitorID else { return }
            state.monitor = monitor
        }
    }

    public func start() {
        connect()
    }

    public func stop() {
        let connection = state.withLock { state -> MessageConnection? in
            state.stopped = true
            defer { state.connection = nil }
            return state.connection
        }
        connection?.cancel()
    }

    /// The app goes to the background (e.g. the iPhone is locked). iOS would suspend the connection
    /// anyway, so tell the monitor and close it cleanly; nothing retries until `resume()`.
    public func pause() {
        let connection = state.withLock { state -> MessageConnection? in
            guard !state.stopped, !state.paused else { return nil }
            state.paused = true
            defer {
                state.connection = nil
                state.isReady = false
            }
            return state.isReady ? state.connection : nil
        }
        guard let connection else { return }
        connection.send(.status(.interrupted))
        // Give the status a moment to go out before closing.
        queue.asyncAfter(deadline: .now() + .milliseconds(200)) { connection.cancel() }
    }

    /// The app is back in front: connect again right away instead of waiting for the retry delay.
    public func resume() {
        let shouldConnect = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.paused = false
            return state.connection == nil
        }
        if shouldConnect {
            queue.async { self.connect() }
        }
    }

    public var credential: Credential {
        state.withLock { $0.credential }
    }

    public var statistics: Statistics {
        state.withLock { state in
            var stats = state.statistics
            stats.pendingBytes = state.connection?.pendingBytes ?? 0
            return stats
        }
    }

    /// Sends an encoded frame, or drops it if the network cannot keep up.
    public func send(_ sample: EncodedSample) {
        var requestKeyframe = false
        state.withLock { state in
            guard state.isReady, let connection = state.connection else { return }
            switch state.pacer.decide(isKeyframe: sample.isKeyframe, pendingBytes: connection.pendingBytes) {
            case .send:
                let messages = state.outgoing.messages(for: sample)
                if messages.isEmpty {
                    // Format not announced yet and this is no keyframe.
                    state.statistics.droppedFrames += 1
                    requestKeyframe = true
                }
                for message in messages {
                    connection.send(message)
                }
                if !messages.isEmpty {
                    state.statistics.sentFrames += 1
                    state.statistics.sentBytes += sample.data.count
                }
            case .drop:
                state.statistics.droppedFrames += 1
            case .dropAndRequestKeyframe:
                state.statistics.droppedFrames += 1
                requestKeyframe = true
            }
        }
        if requestKeyframe {
            handler(.keyframeNeeded)
        }
    }

    /// Tells the monitor whether capture is running.
    public func send(status: CameraStatus) {
        let connection = state.withLock { state -> MessageConnection? in
            state.status = status
            return state.isReady ? state.connection : nil
        }
        connection?.send(.status(status))
    }

    // MARK: Internals

    private func connect() {
        let prepared = state.withLock { state -> (MessageConnection, Bool)? in
            // A pending retry after resume() or a second resume() must not open a second connection.
            guard !state.stopped, !state.paused, state.connection == nil else { return nil }
            let key: (Data, String)
            let wantsPairing: Bool
            switch state.credential {
            case .pairing(let code):
                key = (code.key, PairingKeys.pairingIdentity)
                wantsPairing = true
            case .known(let monitor):
                key = (monitor.key, PairingKeys.cameraIdentity(monitor.cameraID))
                wantsPairing = false
            }
            let connection = MessageConnection(to: state.monitor.endpoint, parameters: RewyndNetwork.parameters(keys: [key]),
                                               handshakeTimeout: handshakeTimeout)
            state.connection = connection
            state.isReady = false
            state.outgoing.reset()
            state.pacer = SendPacer()
            return (connection, wantsPairing)
        }
        guard let (connection, wantsPairing) = prepared else { return }
        handler(.connecting)
        connection.start { [weak self, weak connection] event in
            guard let self, let connection else { return }
            self.handle(event, from: connection, wantsPairing: wantsPairing)
        }
    }

    private func handle(_ event: MessageConnection.Event, from connection: MessageConnection, wantsPairing: Bool) {
        guard state.withLock({ $0.connection === connection }) else { return }
        switch event {
        case .ready:
            state.withLock { $0.handshakeTimeouts = 0 }
            connection.send(.hello(Hello(role: .camera, deviceID: cameraID, deviceName: deviceName, wantsPairing: wantsPairing)))
        case .waiting:
            break
        case .handshakeTimedOut:
            let (credential, timeouts) = state.withLock { state -> (Credential, Int) in
                state.handshakeTimeouts += 1
                if case .pairing = state.credential { state.stopped = true }
                return (state.credential, state.handshakeTimeouts)
            }
            switch credential {
            case .pairing:
                // A fresh code from a reachable monitor completes the handshake quickly.
                handler(.rejected)
            case .known:
                if timeouts == Self.timeoutsBeforeNotAnswering {
                    handler(.notAnswering)
                }
            }
        case .authenticationFailed:
            let credential = state.withLock { state -> Credential in
                state.stopped = true
                return state.credential
            }
            if case .known(let monitor) = credential {
                store.forgetMonitor(monitor.monitorID)
            }
            handler(.rejected)
        case .message(let message, _):
            switch message {
            case .paired(let assignedID, let key):
                let (monitorID, name) = state.withLock { ($0.credential.monitorID, $0.monitor.name) }
                let known = KnownMonitor(monitorID: monitorID, name: name, cameraID: assignedID, key: key)
                store.save(known)
                state.withLock { $0.credential = .known(known) }
                handler(.paired(known))
            case .hello(let hello) where hello.role == .monitor:
                let status = state.withLock { state -> CameraStatus in
                    state.isReady = true
                    return state.status
                }
                connection.send(.status(status))
                handler(.connected(monitorName: hello.deviceName))
                handler(.keyframeNeeded)
            case .requestKeyframe:
                handler(.keyframeNeeded)
            default:
                break
            }
        case .closed(let reason):
            let shouldRetry = state.withLock { state -> Bool in
                guard state.connection === connection else { return false }
                state.connection = nil
                state.isReady = false
                return !state.stopped && !state.paused
            }
            guard shouldRetry else { return }
            handler(.disconnected(reason: reason))
            queue.asyncAfter(deadline: .now() + .seconds(Int(Self.retryDelay.seconds))) { [weak self] in
                self?.connect()
            }
        }
    }
}
