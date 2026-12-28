import Buffer
import CoreImage.CIFilterBuiltins
import Foundation
import Media
import Observation
import Playback
import Synchronization
import SwiftUI
import Transport
import UIKit

/// Monitor role: pairs cameras, receives one, buffers it and plays it live, delayed or as a loop.
@MainActor
@Observable
final class MonitorModel {
    enum CameraState: Equatable {
        case waiting
        case connected(String)
        case lost(String, reason: String?)
        /// The camera said it pauses (e.g. iPhone locked) and closed; it comes back by itself.
        case paused(String)
    }

    /// What the monitor shows when not looping.
    enum Mode: Hashable {
        case live
        case delayed
    }

    static let durationRange = 5...120
    static let durationStep = 5

    /// Shown on this monitor and on cameras; chosen by the user, since all iPads report "iPad".
    /// Chosen by the user on first start; empty until then.
    private(set) var monitorName: String
    /// Identification colour as hex, random on first start, changeable in the settings.
    private(set) var monitorColor: String
    /// The monitor has no name yet: ask before starting.
    var needsName: Bool { monitorName.isEmpty }
    var identityColor: Color { Color(hex: monitorColor) ?? Theme.delayed }
    /// Set right away when a loop starts or ends, so the switcher does not wait for the player.
    private(set) var looping = false
    /// A camera asked this monitor to light up: its name, until the highlight ends.
    private(set) var identifyingCamera: String?
    private(set) var cameraState: CameraState = .waiting
    private(set) var cameraInterrupted = false
    private(set) var report = VideoPlayer.Report(status: .noSignal, rotation: 0, displayedFrames: 0, rendererFailures: 0)
    private(set) var bufferStatistics = RingBuffer.Statistics()
    private(set) var displayedFramesPerSecond = 0
    private(set) var receivedFramesPerSecond = 0
    private(set) var memoryFootprint: UInt64 = 0
    private(set) var availableMemory = 0
    private(set) var memoryWarnings = 0
    private(set) var listenProblem: NetworkProblem?
    let wifi = WiFiStatus()
    private(set) var pairingCode: PairingCode?
    private(set) var knownCameraCount = 0
    private(set) var lastPairedCamera: String?

    var mode: Mode = .live {
        didSet { applyMode() }
    }

    /// Seconds. Shared by all cameras.
    var delaySeconds: Int = MonitorModel.storedSeconds("delaySeconds") {
        didSet {
            UserDefaults.standard.set(delaySeconds, forKey: "delaySeconds")
            applyMode()
        }
    }

    /// Seconds. Shared by all cameras.
    var loopSeconds: Int = MonitorModel.storedSeconds("loopSeconds") {
        didSet { UserDefaults.standard.set(loopSeconds, forKey: "loopSeconds") }
    }

    var delay: Duration { .seconds(delaySeconds) }

    var loopState: LoopState? {
        if case .looping(let state) = report.status { return state }
        return nil
    }

    var isLooping: Bool { looping }

    /// What the switcher shows as selected.
    var displayMode: DisplayMode {
        if looping { return .loop }
        return mode == .live ? .live : .delayed
    }

    @ObservationIgnored let store = StreamStore(mode: .live)
    @ObservationIgnored let player: VideoPlayer
    @ObservationIgnored private let pairingStore: any PairingStore = KeychainPairingStore()
    @ObservationIgnored private let monitorID = DeviceIdentity.id()
    @ObservationIgnored private var receiver: MonitorReceiver?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var lastDisplayedFrames = 0
    @ObservationIgnored private var lastStoredFrames = 0
    @ObservationIgnored private var identifyTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?

    init() {
        var color = UserDefaults.standard.string(forKey: "monitorColorHex") ?? ""
        if Color(hex: color) == nil {
            color = IdentityColor.random()
            UserDefaults.standard.set(color, forKey: "monitorColorHex")
        }
        monitorColor = color
        monitorName = UserDefaults.standard.string(forKey: "monitorName") ?? ""
        player = VideoPlayer(store: store)
        knownCameraCount = pairingStore.knownCameras().count
    }

    func start() {
        guard receiver == nil else { return }
        let store = store
        let keyframeRequests = KeyframeRequestThrottle()
        let receiver = MonitorReceiver(name: monitorName, monitorID: monitorID, color: monitorColor,
                                       store: pairingStore) { [weak self] event in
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
        pairingCode = receiver.pairingCode
        do {
            try receiver.start()
        } catch {
            listenProblem = .other(error.localizedDescription)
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
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // iOS may have suspended or torn down the listener while the iPad was locked.
            MainActor.assumeIsolated { self?.receiver?.resume() }
        }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    func stop() {
        wifi.stop()
        receiver?.stop()
        receiver = nil
        player.stop()
        statisticsTask?.cancel()
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        store.removeAll()
        looping = false
    }

    /// The name asked for on first start.
    func setInitialName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        monitorName = String(trimmed.prefix(40))
        UserDefaults.standard.set(monitorName, forKey: "monitorName")
    }

    /// Renames and recolours the monitor; cameras see it within seconds.
    func rename(to name: String, color: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName = trimmed.isEmpty ? monitorName : String(trimmed.prefix(40))
        guard newName != monitorName || color != monitorColor else { return }
        monitorName = newName
        monitorColor = color
        UserDefaults.standard.set(newName, forKey: "monitorName")
        UserDefaults.standard.set(color, forKey: "monitorColorHex")
        receiver?.rename(to: newName, color: color)
        pairingCode = receiver?.pairingCode
    }

    func forgetAllCameras() {
        receiver?.forgetAllCameras()
        knownCameraCount = 0
    }

    /// The QR code to show, sharp at any size.
    func pairingImage() -> UIImage? {
        guard let pairingCode else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(pairingCode.text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }

    // MARK: Loop

    /// The switcher: live, delayed or loop.
    func select(_ target: DisplayMode) {
        switch target {
        case .loop:
            guard !looping else { return }
            looping = store.startLoop(length: .seconds(loopSeconds))
        case .live, .delayed:
            if looping {
                store.stopLoop()
                looping = false
            }
            mode = target == .live ? .live : .delayed
        }
    }

    func setLoopPaused(_ paused: Bool) { store.setLoopPaused(paused) }
    func setLoopRate(_ rate: Double) { store.setLoopRate(rate) }
    func seekLoop(to seconds: Double) { store.seekLoop(to: .milliseconds(Int64(seconds * 1000))) }
    func stepLoop(by frames: Int) { store.stepLoop(by: frames) }

    // MARK: Internals

    private static func storedSeconds(_ key: String) -> Int {
        let value = UserDefaults.standard.integer(forKey: key)
        return durationRange.contains(value) ? value : 20
    }

    private func applyMode() {
        store.mode = mode == .live ? .live : .delayed(delay)
    }

    private func handle(_ event: MonitorReceiver.Event) {
        switch event {
        case .listening:
            listenProblem = nil
        case .cameraConnected(let name, _):
            cameraState = .connected(name)
            cameraInterrupted = false
        case .identifyRequested(let cameraName):
            identifyingCamera = cameraName
            identifyTask?.cancel()
            identifyTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.identifyingCamera = nil
            }
        case .cameraPaired(let camera):
            lastPairedCamera = camera.name
            // The used code is no longer valid; show the new one.
            pairingCode = receiver?.pairingCode
            knownCameraCount = pairingStore.knownCameras().count
        case .cameraStatus(let status):
            cameraInterrupted = status == .interrupted
        case .cameraDisconnected(let reason):
            if case .connected(let name) = cameraState {
                // A camera that announced a pause and then closed is not lost: it comes back.
                cameraState = cameraInterrupted ? .paused(name) : .lost(name, reason: reason)
            }
            cameraInterrupted = false
        case .failed(let reason):
            listenProblem = reason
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

    /// Shrinks the buffer, but never below what the longest delay needs.
    private func handleMemoryWarning() {
        memoryWarnings += 1
        let minimum = Duration.seconds(Self.durationRange.upperBound + 15)
        store.limits = store.limits.reducedForMemoryWarning(statistics: store.statistics, minimumDuration: minimum)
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
