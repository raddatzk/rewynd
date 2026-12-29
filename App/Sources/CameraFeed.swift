import AVFoundation
import Buffer
import Capture
import CoreMedia
import Foundation
import Media
import Observation
import Playback
import Synchronization
import UIKit

/// One camera on the monitor: its buffer, its player and what the tile shows about it.
@MainActor
@Observable
final class CameraFeed: Identifiable {
    enum Connection: Equatable {
        case connected
        /// The camera said it pauses (e.g. iPhone locked) and closed; it comes back by itself.
        case paused
        case lost(reason: String?)

        var isLost: Bool { if case .lost = self { true } else { false } }
    }

    let id: String
    var name: String
    var connection: Connection = .connected
    /// The camera reports that its capture stopped (app in the background, camera taken).
    var interrupted = false
    /// Why, when it is known better than "paused"; this device's own camera knows.
    var pauseNote: String?

    enum Kind { case remote, test, local }
    /// An iPhone over the network, a test picture, or this device's own camera.
    let kind: Kind
    var isTest: Bool { kind == .test }
    private(set) var report = VideoPlayer.Report(status: .noSignal, rotation: 0, displayedFrames: 0, rendererFailures: 0)
    private(set) var statistics = RingBuffer.Statistics()
    private(set) var displayedFramesPerSecond = 0
    private(set) var receivedFramesPerSecond = 0

    @ObservationIgnored let store: StreamStore
    @ObservationIgnored let player: VideoPlayer
    @ObservationIgnored private var lastDisplayedFrames = 0
    @ObservationIgnored private var lastStoredFrames = 0

    init(id: String, name: String, store: StreamStore, kind: Kind = .remote) {
        self.id = id
        self.name = name
        self.store = store
        self.kind = kind
        player = VideoPlayer(store: store)
    }

    func start() {
        player.onReport { [weak self] report in
            Task { @MainActor in self?.report = report }
        }
        player.start()
    }

    func stop() {
        player.stop()
    }

    var loopState: LoopState? {
        if case .looping(let state) = report.status { return state }
        return nil
    }

    /// Once a second, for the diagnostics.
    func refreshStatistics() {
        statistics = store.statistics
        displayedFramesPerSecond = report.displayedFrames - lastDisplayedFrames
        lastDisplayedFrames = report.displayedFrames
        receivedFramesPerSecond = statistics.storedFrames - lastStoredFrames
        lastStoredFrames = statistics.storedFrames
    }
}

/// The buffers of all cameras by camera ID, reachable from the network queue.
///
/// Samples arrive before the main actor has heard of a new camera, so a buffer is created on the
/// first sample, with the mode and limits in force at that moment.
final class StreamRegistry: Sendable {
    private struct State {
        var stores: [String: StreamStore] = [:]
        var throttles: [String: KeyframeRequestThrottle] = [:]
        var mode: PlaybackMode = .live
        var limits: RingBuffer.Limits = .standard
    }

    private let state = Mutex(State())

    func store(for cameraID: String) -> StreamStore {
        state.withLock { state in
            if let store = state.stores[cameraID] { return store }
            let store = StreamStore(limits: state.limits, mode: state.mode)
            state.stores[cameraID] = store
            state.throttles[cameraID] = KeyframeRequestThrottle()
            return store
        }
    }

    /// True if a keyframe should be requested from this camera now (at most once a second).
    func shouldRequestKeyframe(from cameraID: String) -> Bool {
        state.withLock { $0.throttles[cameraID] }?.shouldRequest() ?? false
    }

    func remove(_ cameraID: String) {
        let store = state.withLock { state -> StreamStore? in
            state.throttles[cameraID] = nil
            return state.stores.removeValue(forKey: cameraID)
        }
        store?.removeAll()
    }

    func removeAll() {
        let stores = state.withLock { state -> [StreamStore] in
            defer {
                state.stores = [:]
                state.throttles = [:]
            }
            return Array(state.stores.values)
        }
        stores.forEach { $0.removeAll() }
    }

    /// Applies to every buffer, and to the ones created later.
    func configure(mode: PlaybackMode, limits: RingBuffer.Limits) {
        let stores = state.withLock { state -> [StreamStore] in
            state.mode = mode
            state.limits = limits
            return Array(state.stores.values)
        }
        for store in stores {
            store.mode = mode
            store.limits = limits
        }
    }
}

/// A camera made up on this device: the synthetic test picture, encoded like a real camera's.
final class TestCamera: Sendable {
    let id: String
    let name: String
    private let source: SyntheticVideoSource
    private let encoder: HEVCEncoder

    init(number: Int, store: StreamStore, bitRate: Int) {
        id = "test-\(number)"
        name = String(localized: "Test \(number)")
        // Smaller than a real camera, so several of them can be encoded on one device.
        source = SyntheticVideoSource(width: 1280, height: 720, name: name)
        let clock = SystemClock()
        encoder = HEVCEncoder(settings: .init(averageBitRate: bitRate)) { sample in
            store.append(sample, arrival: clock.now())
        }
    }

    func start() {
        let encoder = encoder
        source.start { frame in encoder.encode(frame) }
    }

    func setBitRate(_ bitRate: Int) {
        encoder.setAverageBitRate(bitRate)
    }

    func stop() {
        source.stop()
        encoder.invalidate()
    }
}

enum CameraSide: String, CaseIterable, Sendable {
    case front, back
}

/// This device's own camera, encoded like an iPhone's and stored without the network.
/// The simulator has no camera and shows a test picture instead.
@MainActor
final class LocalCamera {
    static let id = "local"
    static var name: String {
        UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "This iPad") : String(localized: "This iPhone")
    }

    let side: CameraSide
    /// The rate in use; after `start()` the one the camera actually does.
    private(set) var framesPerSecond: Int
    /// The rates this camera can do, after `start()`.
    private(set) var frameRates = CameraCapture.frameRates
    private let encoder: HEVCEncoder
    private let events: @MainActor @Sendable (CameraCapture.Event) -> Void
    private var capture: CameraCapture?
    private var synthetic: SyntheticVideoSource?

    init(side: CameraSide, framesPerSecond: Int, store: StreamStore, bitRate: Int,
         events: @escaping @MainActor @Sendable (CameraCapture.Event) -> Void) {
        self.side = side
        self.framesPerSecond = framesPerSecond
        self.events = events
        let clock = SystemClock()
        encoder = HEVCEncoder(settings: .init(framesPerSecond: framesPerSecond, averageBitRate: bitRate)) { sample in
            store.append(sample, arrival: clock.now())
        }
    }

    /// Asks for camera access the first time. Throws if the camera cannot be used.
    func start() async throws {
        let encoder = encoder
        #if targetEnvironment(simulator)
        startSynthetic()
        #else
        guard await CameraCapture.requestAccess() else { throw CameraCapture.CaptureError.accessDenied }
        let events = events
        let capture = CameraCapture(position: side == .front ? .front : .back, framesPerSecond: framesPerSecond,
                                    frames: { frame in encoder.encode(frame) },
                                    events: { event in Task { @MainActor in events(event) } })
        try capture.configure()
        self.capture = capture
        frameRates = capture.supportedFrameRates
        framesPerSecond = capture.framesPerSecond
        encoder.setFramesPerSecond(framesPerSecond)
        capture.start()
        #endif
    }

    private func startSynthetic() {
        let encoder = encoder
        let source = SyntheticVideoSource(width: 1280, height: 720, framesPerSecond: framesPerSecond, name: Self.name)
        synthetic = source
        source.start { frame in encoder.encode(frame) }
    }

    /// Switches the rate while running, without a new tile or a gap in the recording.
    /// `done` gets the rate in use.
    func setFramesPerSecond(_ rate: Int, done: @escaping @MainActor @Sendable (Int) -> Void) {
        guard frameRates.contains(rate), rate != framesPerSecond else { return }
        if let capture {
            capture.setFramesPerSecond(rate) { [weak self] actual in
                guard let self else { return }
                self.framesPerSecond = actual
                self.encoder.setFramesPerSecond(actual)
                done(actual)
            }
        } else if synthetic != nil {
            synthetic?.stop()
            framesPerSecond = rate
            encoder.setFramesPerSecond(rate)
            startSynthetic()
            done(rate)
        }
    }

    func setBitRate(_ bitRate: Int) {
        encoder.setAverageBitRate(bitRate)
    }

    func stop() {
        capture?.stop()
        capture = nil
        synthetic?.stop()
        synthetic = nil
        encoder.invalidate()
    }
}

/// Asks a camera for a keyframe at most once a second.
final class KeyframeRequestThrottle: Sendable {
    private let last = Mutex<Timestamp?>(nil)
    private let clock = SystemClock()

    func shouldRequest() -> Bool {
        let now = clock.now()
        return last.withLock { last in
            if let previous = last, now - previous < .seconds(1) { return false }
            last = now
            return true
        }
    }
}
