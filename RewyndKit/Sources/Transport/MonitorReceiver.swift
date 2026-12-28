import Foundation
import Media
import Network
import Synchronization

/// Monitor side: advertises the monitor, accepts one camera and delivers its samples.
///
/// M1 handles a single camera. A new connection replaces the current one, which is what
/// happens when a camera reconnects before the old connection was noticed as dead.
public final class MonitorReceiver: Sendable {
    public enum Event: Sendable {
        case listening(port: UInt16)
        case cameraConnected(name: String)
        case cameraStatus(CameraStatus)
        /// A new stream started; frames before it cannot be continued.
        case discontinuity
        /// Delivered on the network queue, as soon as the frame is complete.
        case sample(EncodedSample, arrival: Timestamp)
        case cameraDisconnected(reason: String?)
        case failed(String)
    }

    private struct State {
        var listener: MonitorListener?
        var camera: MessageConnection?
        var incoming = IncomingStream()
        var stopped = false
    }

    private let serviceName: String?
    private let port: NWEndpoint.Port
    private let handler: @Sendable (Event) -> Void
    private let state = Mutex(State())

    public init(serviceName: String?, port: NWEndpoint.Port = .any, handler: @escaping @Sendable (Event) -> Void) {
        self.serviceName = serviceName
        self.port = port
        self.handler = handler
    }

    public func start() throws {
        let listener = try MonitorListener(serviceName: serviceName, port: port)
        state.withLock { $0.listener = listener }
        listener.start { [weak self] event in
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
        let (listener, camera) = state.withLock { state in
            state.stopped = true
            defer {
                state.listener = nil
                state.camera = nil
            }
            return (state.listener, state.camera)
        }
        listener?.stop()
        camera?.cancel()
    }

    /// Asks the camera for a keyframe, e.g. after frames had to be dropped.
    public func requestKeyframe() {
        state.withLock { $0.camera }?.send(.requestKeyframe)
    }

    private func accept(_ connection: MessageConnection) {
        let previous = state.withLock { state -> MessageConnection? in
            guard !state.stopped else { return connection }
            defer { state.camera = connection }
            return state.camera
        }
        previous?.cancel()
        if previous === connection { return }
        connection.start { [weak self, weak connection] event in
            guard let self, let connection else { return }
            self.handle(event, from: connection)
        }
    }

    private func handle(_ event: MessageConnection.Event, from connection: MessageConnection) {
        guard state.withLock({ $0.camera === connection }) else { return }
        switch event {
        case .ready, .waiting:
            break
        case .message(let message, let arrival):
            switch message {
            case .hello(let hello):
                guard hello.role == .camera, hello.version == WireMessage.protocolVersion else {
                    connection.cancel()
                    return
                }
                connection.send(.hello(Hello(role: .monitor, deviceName: serviceName ?? "Monitor")))
                state.withLock { $0.incoming.reset() }
                handler(.discontinuity)
                handler(.cameraConnected(name: hello.deviceName))
            case .format(let format):
                state.withLock { $0.incoming.register(format) }
            case .frame(let frame):
                if let sample = state.withLock({ $0.incoming.sample(for: frame) }) {
                    handler(.sample(sample, arrival: arrival))
                }
            case .status(let status):
                handler(.cameraStatus(status))
            case .heartbeat, .requestKeyframe:
                break
            }
        case .closed(let reason):
            let wasCurrent = state.withLock { state -> Bool in
                guard state.camera === connection else { return false }
                state.camera = nil
                return true
            }
            if wasCurrent {
                handler(.cameraDisconnected(reason: reason))
            }
        }
    }
}
