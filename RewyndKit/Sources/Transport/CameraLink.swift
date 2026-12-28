import Foundation
import Media
import Network
import Synchronization

/// Camera side: keeps a connection to one monitor and streams samples to it.
///
/// If the connection drops, it reconnects to the same monitor every couple of seconds
/// until `stop()` is called.
public final class CameraLink: Sendable {
    public enum Event: Sendable {
        case connecting
        case connected(monitorName: String)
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
        var connection: MessageConnection?
        var isReady = false
        var outgoing = OutgoingStream()
        var pacer = SendPacer()
        var stopped = false
        var statistics = Statistics()
        var status: CameraStatus = .running
    }

    public static let retryDelay: Duration = .seconds(2)

    public let monitor: DiscoveredMonitor
    private let deviceName: String
    private let handler: @Sendable (Event) -> Void
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "rewynd.camera-link")

    public init(monitor: DiscoveredMonitor, deviceName: String, handler: @escaping @Sendable (Event) -> Void) {
        self.monitor = monitor
        self.deviceName = deviceName
        self.handler = handler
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
        let connection = MessageConnection(to: monitor.endpoint)
        let proceed = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.connection = connection
            state.isReady = false
            state.outgoing.reset()
            state.pacer = SendPacer()
            return true
        }
        guard proceed else { return }
        handler(.connecting)
        connection.start { [weak self, weak connection] event in
            guard let self, let connection else { return }
            self.handle(event, from: connection)
        }
    }

    private func handle(_ event: MessageConnection.Event, from connection: MessageConnection) {
        switch event {
        case .ready:
            connection.send(.hello(Hello(role: .camera, deviceName: deviceName)))
        case .waiting:
            break
        case .message(let message, _):
            switch message {
            case .hello(let hello) where hello.role == .monitor:
                let status = state.withLock { state -> CameraStatus? in
                    guard state.connection === connection else { return nil }
                    state.isReady = true
                    return state.status
                }
                guard let status else { return }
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
                return !state.stopped
            }
            guard shouldRetry else { return }
            handler(.disconnected(reason: reason))
            queue.asyncAfter(deadline: .now() + .seconds(Int(Self.retryDelay.seconds))) { [weak self] in
                self?.connect()
            }
        }
    }
}
