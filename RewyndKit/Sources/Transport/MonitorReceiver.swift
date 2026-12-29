import Foundation
import Media
import Network
import Synchronization

/// Monitor side: advertises the monitor, pairs cameras, accepts up to `maximumCameras` cameras
/// at once and delivers their samples, each tagged with its camera's ID.
///
/// Every connection is encrypted with a pre-shared key: either the current pairing key from the
/// QR code, or the key of a camera paired earlier. A connection only becomes a camera once it has
/// completed the handshake and said hello, so a stranger cannot push a camera off. A camera that
/// reconnects replaces its own earlier connection, never another camera's.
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
        case cameraStatus(cameraID: String, CameraStatus)
        /// A new stream of this camera started; its frames before it cannot be continued.
        case discontinuity(cameraID: String)
        /// Delivered on the network queue, as soon as the frame is complete.
        case sample(cameraID: String, EncodedSample, arrival: Timestamp)
        case cameraDisconnected(cameraID: String, reason: String?)
        /// A camera was turned away because `maximumCameras` are connected.
        case cameraRejectedFull(name: String)
        case failed(NetworkProblem)
    }

    private struct Camera {
        var connection: MessageConnection
        var incoming = IncomingStream()
    }

    private struct State {
        var listener: MonitorListener?
        /// Connected cameras by ID.
        var cameras: [String: Camera] = [:]
        var pending: [ObjectIdentifier: MessageConnection] = [:]
        var stopped = false
        var name: String
        var color: String
        /// Places taken by cameras on this device (its own camera, test pictures).
        var localCameras = 0
        /// Taken off while not connected (paused, lost): told so when they come back.
        var dismissed: Set<String> = []
        /// Key behind the QR code. New per session and after every pairing.
        var pairingKey = PairingKeys.random()
    }

    /// Connections that have not said hello yet.
    static let maximumPendingConnections = 16
    /// Cameras shown at the same time.
    public static let maximumCameras = 4

    /// What each camera may send: the connection is shared, so more cameras get less each.
    public static func bitRate(forCameraCount count: Int) -> UInt32 {
        switch count {
        case ...1: 8_000_000
        case 2: 6_000_000
        default: 4_000_000
        }
    }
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
                state.cameras = [:]
                state.pending = [:]
            }
            return (state.listener, Array(state.pending.values) + state.cameras.values.map(\.connection))
        }
        listener?.stop()
        connections.forEach { $0.cancel() }
    }

    /// The app is back in the foreground: make sure the monitor is listening and advertised again.
    public func resume() {
        state.withLock { $0.listener }?.refresh()
    }

    /// Asks a camera for a keyframe, e.g. after frames had to be dropped.
    public func requestKeyframe(cameraID: String) {
        state.withLock { $0.cameras[cameraID]?.connection }?.send(.requestKeyframe)
    }

    /// Cameras on the monitor itself take places too, and share the bit rate.
    public func setLocalCameraCount(_ count: Int) {
        state.withLock { $0.localCameras = max(0, count) }
        sendBitRates()
    }

    /// IDs of the cameras connected now.
    public var connectedCameraIDs: Set<String> {
        state.withLock { Set($0.cameras.keys) }
    }

    /// Removes all paired cameras and cuts off the ones connected now. They need to scan the QR code again.
    public func forgetAllCameras() {
        store.forgetAllCameras()
        let (listener, cameras, pending) = state.withLock { state in
            defer {
                state.dismissed = []
                state.cameras = [:]
                state.pending = [:]
            }
            return (state.listener, state.cameras, Array(state.pending.values))
        }
        listener?.update(keys: acceptedKeys())
        pending.forEach { $0.cancel() }
        for (cameraID, camera) in cameras {
            camera.connection.cancel()
            handler(.cameraDisconnected(cameraID: cameraID, reason: "Camera forgotten"))
        }
    }

    /// Takes a connected camera off. It stays paired, but does not reconnect until someone
    /// starts it again on the camera.
    /// A paused or lost camera is told when it comes back, and stops there.
    public func disconnect(cameraID: String) {
        let connected = state.withLock { state -> Bool in
            if state.cameras[cameraID] != nil { return true }
            state.dismissed.insert(cameraID)
            return false
        }
        if connected { dismiss(cameraID, forgotten: false) }
    }

    /// Deletes one paired camera's key and cuts it off if it is connected. It needs to scan the
    /// QR code again; the other cameras stay as they are.
    public func forgetCamera(_ cameraID: String) {
        store.forgetCamera(cameraID)
        state.withLock { _ = $0.dismissed.remove(cameraID) }
        state.withLock { $0.listener }?.update(keys: acceptedKeys())
        dismiss(cameraID, forgotten: true)
    }

    private func dismiss(_ cameraID: String, forgotten: Bool) {
        guard let camera = state.withLock({ $0.cameras.removeValue(forKey: cameraID) }) else { return }
        camera.connection.send(.dismissed(forgotten: forgotten))
        // Time for the message to leave before the connection goes.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { camera.connection.cancel() }
        sendBitRates()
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
        let (cameraID, isPending) = state.withLock { state in
            (state.cameras.first { $0.value.connection === connection }?.key, state.pending[id] != nil)
        }
        guard cameraID != nil || isPending else { return }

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
        case .message(let message, let arrival):
            if let cameraID {
                handleCameraMessage(message, from: cameraID, arrival: arrival)
            }
        case .closed(let reason):
            let wasCamera = state.withLock { state -> Bool in
                state.pending[id] = nil
                guard let cameraID, state.cameras[cameraID]?.connection === connection else { return false }
                state.cameras[cameraID] = nil
                return true
            }
            if wasCamera, let cameraID {
                handler(.cameraDisconnected(cameraID: cameraID, reason: reason))
                sendBitRates()
            }
        }
    }

    private func promote(_ connection: MessageConnection, hello: Hello) {
        // A pairing camera gets its ID below; a known one is identified by the ID it was given.
        let claimedID = hello.wantsPairing ? nil : hello.deviceID
        if let claimedID, !store.knownCameras().contains(where: { $0.cameraID == claimedID }) {
            // Only IDs this monitor gave out are slots.
            state.withLock { $0.pending[ObjectIdentifier(connection)] = nil }
            connection.cancel()
            return
        }
        if let claimedID, state.withLock({ $0.dismissed.remove(claimedID) != nil }) {
            // Taken off while it was away: it stops until someone connects it again on the camera.
            state.withLock { $0.pending[ObjectIdentifier(connection)] = nil }
            connection.send(.dismissed(forgotten: false))
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { connection.cancel() }
            return
        }
        enum Admission { case replaces(MessageConnection), new, full }
        let admission = state.withLock { state -> Admission in
            state.pending[ObjectIdentifier(connection)] = nil
            if let claimedID, let previous = state.cameras[claimedID] {
                return .replaces(previous.connection)
            }
            return state.cameras.count + state.localCameras < Self.maximumCameras ? .new : .full
        }
        if case .full = admission {
            // Before pairing, so a full monitor does not use up the QR code.
            connection.send(.monitorFull)
            handler(.cameraRejectedFull(name: hello.deviceName))
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { connection.cancel() }
            return
        }
        if case .replaces(let previous) = admission {
            previous.cancel()
        }

        var cameraID = hello.deviceID
        if hello.wantsPairing {
            // A fresh ID: the camera's own claim is not trusted, so no existing entry can be overwritten.
            let camera = KnownCamera(cameraID: UUID().uuidString, name: hello.deviceName, key: PairingKeys.random())
            cameraID = camera.cameraID
            store.save(camera)
            // The QR code was used: from now on only a new one pairs.
            state.withLock { $0.pairingKey = PairingKeys.random() }
            state.withLock { $0.listener }?.update(keys: acceptedKeys())
            connection.send(.paired(cameraID: camera.cameraID, key: camera.key))
            handler(.cameraPaired(camera))
        }
        state.withLock { $0.cameras[cameraID] = Camera(connection: connection) }
        connection.send(.hello(Hello(role: .monitor, deviceID: monitorID, deviceName: state.withLock { $0.name })))
        handler(.discontinuity(cameraID: cameraID))
        handler(.cameraConnected(name: hello.deviceName, cameraID: cameraID))
        sendBitRates()
    }

    /// Tells every camera its share of the connection.
    private func sendBitRates() {
        let (connections, local) = state.withLock { ($0.cameras.values.map(\.connection), $0.localCameras) }
        let bitRate = Self.bitRate(forCameraCount: connections.count + local)
        connections.forEach { $0.send(.bitRate(bitRate)) }
    }

    private func handleCameraMessage(_ message: WireMessage, from cameraID: String, arrival: Timestamp) {
        switch message {
        case .format(let format):
            state.withLock { $0.cameras[cameraID]?.incoming.register(format) }
        case .frame(let frame):
            if let sample = state.withLock({ $0.cameras[cameraID]?.incoming.sample(for: frame) }) {
                handler(.sample(cameraID: cameraID, sample, arrival: arrival))
            }
        case .status(let status):
            handler(.cameraStatus(cameraID: cameraID, status))
        case .hello, .heartbeat, .requestKeyframe, .paired, .bitRate, .monitorFull, .dismissed:
            break
        }
    }
}
