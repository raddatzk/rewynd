import Foundation
import Network
import Synchronization

/// Camera side: asks a paired monitor to light up, so the user can check it picked the right one.
///
/// Opens a short encrypted connection with the stored key, says hello with `identifyOnly` and
/// closes again once the monitor answered. The monitor's current camera is not affected.
public enum MonitorIdentifier {
    public enum Result: Sendable, Equatable {
        /// The monitor lit up.
        case identified
        /// No answer in time: out of reach, or it no longer knows this camera.
        case noAnswer
        /// The monitor rejected the key.
        case rejected
    }

    public static func identify(_ monitor: DiscoveredMonitor, with known: KnownMonitor, cameraID: String,
                                deviceName: String, timeout: Duration = MessageConnection.defaultHandshakeTimeout,
                                completion: @escaping @Sendable (Result) -> Void) {
        let key = (known.key, PairingKeys.cameraIdentity(known.cameraID))
        let connection = MessageConnection(to: monitor.endpoint, parameters: RewyndNetwork.parameters(keys: [key]),
                                           handshakeTimeout: timeout)
        let finished = Atomic<Bool>(false)
        let finish: @Sendable (Result) -> Void = { result in
            guard !finished.exchange(true, ordering: .relaxed) else { return }
            completion(result)
        }
        connection.start { event in
            switch event {
            case .ready:
                connection.send(.hello(Hello(role: .camera, deviceID: cameraID, deviceName: deviceName, identifyOnly: true)))
            case .message(.hello(let hello), _) where hello.role == .monitor:
                finish(.identified)
                connection.cancel()
            case .authenticationFailed:
                finish(.rejected)
            case .handshakeTimedOut:
                finish(.noAnswer)
            case .closed:
                finish(.noAnswer)
            default:
                break
            }
        }
    }
}
