import Foundation
import Media
import Network
import Synchronization

/// Monitor side: advertises the monitor, pairs cameras, accepts one camera and delivers its samples.
///
/// Every connection is encrypted with a pre-shared key: either the current pairing key from the
/// QR code, or the key of a camera paired earlier. A connection only becomes the current camera
/// once it has completed the handshake and said hello, so a stranger cannot push the current
/// camera off.
///
/// The monitor gives each paired camera an ID of its own, so nobody can take over an existing
/// camera's entry, and the pairing key changes after every pairing, so a photographed QR code
/// is useless once it was used.
public final class MonitorReceiver: Sendable {
    public enum Event: Sendable {
        case listening(port: UInt16)
        case cameraConnected(name: String, cameraID: String)
        /// A camera scanned the QR code and now has a key of its own.
        case cameraPaired(KnownCamera)
        /// A paired camera asks this monitor to light up before it connects.
        case identifyRequested(cameraName: String, cameraID: String)
        case cameraStatus(CameraStatus)
        /// A new stream started; frames before it cannot be continued.
        case discontinuity
        /// Delivered on the network queue, as soon as the frame is complete.
        case sample(EncodedSample, arrival: Timestamp)
        case cameraDisconnected(reason: String?)
        case failed(NetworkProblem)
    }

    private struct State {
        var listener: MonitorListener?
        var camera: MessageConnection?
        var pending: [ObjectIdentifier: MessageConnection] = [:]
        var incoming = IncomingStream()
        var stopped = false
        var name: String
        var color: String
        /// Key behind the QR code. New per session and after every pairing.
        var pairingKey = PairingKeys.random()
    }

    /// Connections that have not said hello yet.
    static let maximumPendingConnections = 16
    /// A connection must say hello this soon after it was accepted, or it is closed.
    static let helloDeadline: Duration = .seconds(6)

    public let monitorID: String
    /// False in tests that connect by address instead of Bonjour.
    private let advertises: Bool
    private let port: NWEndpoint.Port
    private let store: any PairingStore
    private let handler: @Sendable (Event) -> Void
    private let state: Mutex<State>

    /// - Parameter name: Bonjour name chosen by the user; nil to skip Bonjour (tests).
    public init(name: String?, monitorID: String, color: String = "#36E0D8", store: any PairingStore, port: NWEndpoint.Port = .any,
                handler: @escaping @Sendable (Event) -> Void) {
        self.monitorID = monitorID
        self.advertises = name != nil
        self.port = port
        self.store = store
        self.handler = handler
        state = Mutex(State(name: name ?? "Monitor", color: color))
    }

    /// What the QR code shows. Changes after every pairing; show it again on `.cameraPaired`.
    public var pairingCode: PairingCode {
        state.withLock { PairingCode(monitorID: monitorID, monitorName: $0.name, key: $0.pairingKey) }
    }

    private var advertisement: MonitorAdvertisement? {
        guard advertises else { return nil }
        return state.withLock { MonitorAdvertisement(name: $0.name, monitorID: monitorID, color: $0.color) }
    }

    /// Changes the advertised name and colour; connected cameras stay connected.
    public func rename(to name: String, color: String) {
        let listener = state.withLock { state -> MonitorListener? in
            state.name = name
            state.color = color
            return state.listener
        }
        if let advertisement {
            listener?.update(advertisement: advertisement)
        }
    }

    public func start() throws {
        let listener = MonitorListener(advertisement: advertisement, port: port)
        state.withLock { $0.listener = listener }
        try listener.start(keys: acceptedKeys()) { [weak self] event in
            guard let self else { return }
            switch event {
            case .ready(let port):
                self.handler(.listening(port: port))
            case .failed(let reason):
                self.handler(.failed(reason))
            case .connection(let connection):
                self.accept(connection)
            }
        }
    }

    public func stop() {
        let (listener, connections) = state.withLock { state in
            state.stopped = true
            defer {
                state.listener = nil
                state.camera = nil
                state.pending = [:]
            }
            return (state.listener, Array(state.pending.values) + [state.camera].compactMap { $0 })
        }
        listener?.stop()
        connections.forEach { $0.cancel() }
    }

    /// The app is back in the foreground: make sure the monitor is listening and advertised again.
    public func resume() {
        state.withLock { $0.listener }?.refresh()
    }

    /// Asks the camera for a keyframe, e.g. after frames had to be dropped.
    public func requestKeyframe() {
        state.withLock { $0.camera }?.send(.requestKeyframe)
    }

    /// Removes all paired cameras and cuts off the ones connected now. They need to scan the QR code again.
    public func forgetAllCameras() {
        store.forgetAllCameras()
        let (listener, camera, pending) = state.withLock { state in
            defer {
                state.camera = nil
                state.pending = [:]
            }
            return (state.listener, state.camera, Array(state.pending.values))
        }
        listener?.update(keys: acceptedKeys())
        pending.forEach { $0.cancel() }
        if let camera {
            camera.cancel()
            handler(.cameraDisconnected(reason: "Camera forgotten"))
        }
    }

    private func acceptedKeys() -> [(key: Data, identity: String)] {
        [(state.withLock { $0.pairingKey }, PairingKeys.pairingIdentity)]
            + store.knownCameras().map { ($0.key, PairingKeys.cameraIdentity($0.cameraID)) }
    }

    private func accept(_ connection: MessageConnection) {
        let accepted = state.withLock { state -> Bool in
            guard !state.stopped, state.pending.count < Self.maximumPendingConnections else { return false }
            state.pending[ObjectIdentifier(connection)] = connection
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }
        connection.start { [weak self, weak connection] event in
            guard let self, let connection else { return }
            self.handle(event, from: connection)
        }
        // A peer that connects but never says hello must not hold a slot.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(Self.helloDeadline.nanoseconds / 1_000_000))) {
            [weak self, weak connection] in
            guard let self, let connection else { return }
            let stillPending = self.state.withLock { $0.pending.removeValue(forKey: ObjectIdentifier(connection)) != nil }
            if stillPending { connection.cancel() }
        }
    }

    private func handle(_ event: MessageConnection.Event, from connection: MessageConnection) {
        let id = ObjectIdentifier(connection)
        let (isCurrent, isPending) = state.withLock { ($0.camera === connection, $0.pending[id] != nil) }
        guard isCurrent || isPending else { return }

        switch event {
        case .ready, .waiting, .authenticationFailed, .handshakeTimedOut:
            break
        case .message(.hello(let hello), _) where isPending:
            guard hello.role == .camera, hello.version == WireMessage.protocolVersion else {
                connection.cancel()
                return
            }
            if hello.identifyOnly {
                // Stays pending and never becomes the camera; the camera closes it.
                connection.send(.hello(Hello(role: .monitor, deviceID: monitorID, deviceName: state.withLock { $0.name })))
                handler(.identifyRequested(cameraName: hello.deviceName, cameraID: hello.deviceID))
            } else {
                promote(connection, hello: hello)
            }
        case .message(let message, let arrival) where isCurrent:
            handleCameraMessage(message, arrival: arrival)
        case .message:
            break
        case .closed(let reason):
            let wasCurrent = state.withLock { state -> Bool in
                state.pending[id] = nil
                guard state.camera === connection else { return false }
                state.camera = nil
                return true
            }
            if wasCurrent {
                handler(.cameraDisconnected(reason: reason))
            }
        }
    }

    private func promote(_ connection: MessageConnection, hello: Hello) {
        let previous = state.withLock { state -> MessageConnection? in
            state.pending[ObjectIdentifier(connection)] = nil
            defer {
                state.camera = connection
                state.incoming.reset()
            }
            return state.camera
        }
        previous?.cancel()

        if hello.wantsPairing {
            // A fresh ID: the camera's own claim is not trusted, so no existing entry can be overwritten.
            let camera = KnownCamera(cameraID: UUID().uuidString, name: hello.deviceName, key: PairingKeys.random())
            store.save(camera)
            // The QR code was used: from now on only a new one pairs.
            state.withLock { $0.pairingKey = PairingKeys.random() }
            state.withLock { $0.listener }?.update(keys: acceptedKeys())
            connection.send(.paired(cameraID: camera.cameraID, key: camera.key))
            handler(.cameraPaired(camera))
        }
        connection.send(.hello(Hello(role: .monitor, deviceID: monitorID, deviceName: state.withLock { $0.name })))
        handler(.discontinuity)
        handler(.cameraConnected(name: hello.deviceName, cameraID: hello.deviceID))
    }

    private func handleCameraMessage(_ message: WireMessage, arrival: Timestamp) {
        switch message {
        case .format(let format):
            state.withLock { $0.incoming.register(format) }
        case .frame(let frame):
            if let sample = state.withLock({ $0.incoming.sample(for: frame) }) {
                handler(.sample(sample, arrival: arrival))
            }
        case .status(let status):
            handler(.cameraStatus(status))
        case .hello, .heartbeat, .requestKeyframe, .paired:
            break
        }
    }
}
