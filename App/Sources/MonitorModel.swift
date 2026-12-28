import Buffer
import Foundation
import Media
import Observation
import Playback
import Synchronization
import Transport
import UIKit

/// Monitor role: receives one camera, buffers it and plays it live or delayed.
@MainActor
@Observable
final class MonitorModel {
    enum CameraState: Equatable {
        case waiting
        case connected(String)
        case lost(String, reason: String?)
    }

    /// Fixed in M1; adjustable from M2 on.
    static let delay: Duration = .seconds(20)

    private(set) var serviceName: String
    private(set) var cameraState: CameraState = .waiting
    private(set) var cameraInterrupted = false
    private(set) var report = VideoPlayer.Report(status: .noSignal, rotation: 0, displayedFrames: 0, rendererFailures: 0)
    private(set) var bufferStatistics = RingBuffer.Statistics()
    private(set) var displayedFramesPerSecond = 0
    private(set) var receivedFramesPerSecond = 0
    private(set) var memoryFootprint: UInt64 = 0
    private(set) var availableMemory = 0
    private(set) var memoryWarnings = 0
    private(set) var listenError: String?
    var mode: PlaybackMode = .live {
        didSet { store.mode = mode }
    }

    @ObservationIgnored let store = StreamStore(mode: .live)
    @ObservationIgnored let player: VideoPlayer
    @ObservationIgnored private var receiver: MonitorReceiver?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var lastDisplayedFrames = 0
    @ObservationIgnored private var lastStoredFrames = 0

    init() {
        serviceName = UIDevice.current.name
        player = VideoPlayer(store: store)
    }

    func start() {
        let store = store
        let keyframeRequests = KeyframeRequestThrottle()
        let receiver = MonitorReceiver(serviceName: serviceName) { [weak self] event in
            switch event {
            case .sample(let sample, let arrival):
                // Straight into the buffer, on the network queue.
                if store.append(sample, arrival: arrival) == .droppedAwaitingKeyframe, keyframeRequests.shouldRequest() {
                    Task { @MainActor in self?.receiver?.requestKeyframe() }
                }
            case .discontinuity:
                store.markDiscontinuity()
            default:
                Task { @MainActor in self?.handle(event) }
            }
        }
        self.receiver = receiver
        do {
            try receiver.start()
        } catch {
            listenError = error.localizedDescription
        }

        player.onReport { [weak self] report in
            Task { @MainActor in self?.report = report }
        }
        player.start()
        statisticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.refreshStatistics()
            }
        }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    func stop() {
        receiver?.stop()
        receiver = nil
        player.stop()
        statisticsTask?.cancel()
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
        store.removeAll()
    }

    private func handle(_ event: MonitorReceiver.Event) {
        switch event {
        case .listening:
            listenError = nil
        case .cameraConnected(let name):
            cameraState = .connected(name)
            cameraInterrupted = false
        case .cameraStatus(let status):
            cameraInterrupted = status == .interrupted
        case .cameraDisconnected(let reason):
            if case .connected(let name) = cameraState {
                cameraState = .lost(name, reason: reason)
            }
            cameraInterrupted = false
        case .failed(let reason):
            listenError = reason
        case .sample, .discontinuity:
            break
        }
    }

    private func refreshStatistics() {
        bufferStatistics = store.statistics
        memoryFootprint = Diagnostics.memoryFootprint()
        availableMemory = Diagnostics.availableMemory()
        displayedFramesPerSecond = report.displayedFrames - lastDisplayedFrames
        lastDisplayedFrames = report.displayedFrames
        receivedFramesPerSecond = bufferStatistics.storedFrames - lastStoredFrames
        lastStoredFrames = bufferStatistics.storedFrames
    }

    /// Shrinks the buffer, but never below what the delay needs.
    private func handleMemoryWarning() {
        memoryWarnings += 1
        let current = store.limits
        let minimum = Self.delay + .seconds(15)
        let reduced = max(minimum, current.maxDuration / 2)
        store.limits = RingBuffer.Limits(maxBytes: max(current.maxBytes / 2, 32 * 1024 * 1024), maxDuration: reduced)
    }
}

/// Asks the camera for a keyframe at most once a second.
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
