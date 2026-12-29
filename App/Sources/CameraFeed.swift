import Buffer
import Capture
import CoreMedia
import Foundation
import Media
import Observation
import Playback
import Synchronization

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
    /// Generated on this device, for trying the grid without cameras.
    let isTest: Bool
    private(set) var report = VideoPlayer.Report(status: .noSignal, rotation: 0, displayedFrames: 0, rendererFailures: 0)
    private(set) var statistics = RingBuffer.Statistics()
    private(set) var displayedFramesPerSecond = 0
    private(set) var receivedFramesPerSecond = 0

    @ObservationIgnored let store: StreamStore
    @ObservationIgnored let player: VideoPlayer
    @ObservationIgnored private var lastDisplayedFrames = 0
    @ObservationIgnored private var lastStoredFrames = 0

    init(id: String, name: String, store: StreamStore, isTest: Bool = false) {
        self.id = id
        self.name = name
        self.store = store
        self.isTest = isTest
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
