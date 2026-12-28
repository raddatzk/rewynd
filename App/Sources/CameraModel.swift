import Capture
import Foundation
import Media
import Observation
import Synchronization
import Transport
import UIKit

/// Holds the current link so encoder output can reach it from any thread.
final class LinkSlot: Sendable {
    private let value = Mutex<CameraLink?>(nil)

    var link: CameraLink? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

/// Camera role: captures, encodes and streams to one monitor.
@MainActor
@Observable
final class CameraModel {
    enum LinkState: Equatable {
        case idle
        case connecting(String)
        case connected(String)
        case reconnecting(String, reason: String?)
    }

    private(set) var monitors: [DiscoveredMonitor] = []
    private(set) var linkState: LinkState = .idle
    private(set) var browseError: String?
    private(set) var captureMessage: String?
    private(set) var statistics = CameraLink.Statistics()
    private(set) var capture: CameraCapture?
    let usesTestSource: Bool

    @ObservationIgnored private let slot = LinkSlot()
    @ObservationIgnored private let encoder: HEVCEncoder
    @ObservationIgnored private var synthetic: SyntheticVideoSource?
    @ObservationIgnored private var browser: MonitorBrowser?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private let deviceName = UIDevice.current.name

    init() {
        #if targetEnvironment(simulator)
        usesTestSource = true
        #else
        usesTestSource = UserDefaults.standard.bool(forKey: "testSource")
        #endif
        let slot = slot
        encoder = HEVCEncoder { sample in
            slot.link?.send(sample)
        }
    }

    func start() async {
        startBrowsing()
        await startSource()
        statisticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.statistics = self.slot.link?.statistics ?? CameraLink.Statistics()
            }
        }
    }

    func stop() {
        disconnect()
        browser?.stop()
        browser = nil
        capture?.stop()
        synthetic?.stop()
        statisticsTask?.cancel()
        encoder.invalidate()
    }

    func connect(to monitor: DiscoveredMonitor) {
        disconnect()
        let link = CameraLink(monitor: monitor, deviceName: deviceName) { [weak self] event in
            Task { @MainActor in self?.handle(event, monitor: monitor) }
        }
        slot.link = link
        linkState = .connecting(monitor.name)
        link.start()
    }

    func disconnect() {
        slot.link?.stop()
        slot.link = nil
        linkState = .idle
    }

    // MARK: Internals

    private func startBrowsing() {
        let browser = MonitorBrowser()
        self.browser = browser
        browser.start { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .monitors(let monitors):
                    self.monitors = monitors
                    self.browseError = nil
                case .failed(let reason):
                    self.browseError = reason
                }
            }
        }
    }

    private func startSource() async {
        let slot = slot
        let encoder = encoder
        let deliver: @Sendable (CapturedFrame) -> Void = { frame in
            // Only spend battery on encoding while a monitor is connected.
            guard slot.link != nil else { return }
            encoder.encode(frame)
        }

        if usesTestSource {
            let source = SyntheticVideoSource()
            synthetic = source
            source.start(handler: deliver)
            return
        }

        guard await CameraCapture.requestAccess() else {
            captureMessage = CameraCapture.CaptureError.accessDenied.localizedDescription
            return
        }
        let capture = CameraCapture(frames: deliver) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        do {
            try capture.configure()
            self.capture = capture
            capture.start()
        } catch {
            captureMessage = error.localizedDescription
        }
    }

    private func handle(_ event: CameraLink.Event, monitor: DiscoveredMonitor) {
        guard slot.link?.monitor == monitor else { return }
        switch event {
        case .connecting:
            if case .connected = linkState {
                linkState = .reconnecting(monitor.name, reason: nil)
            } else if case .reconnecting = linkState {
                // Keep showing the reason.
            } else {
                linkState = .connecting(monitor.name)
            }
        case .connected(let name):
            linkState = .connected(name)
        case .disconnected(let reason):
            linkState = .reconnecting(monitor.name, reason: reason)
        case .keyframeNeeded:
            encoder.requestKeyframe()
        }
    }

    private func handle(_ event: CameraCapture.Event) {
        switch event {
        case .running, .interruptionEnded:
            captureMessage = nil
            slot.link?.send(status: .running)
            encoder.requestKeyframe()
        case .interrupted(let reason):
            captureMessage = reason
            slot.link?.send(status: .interrupted)
        case .failed(let reason):
            captureMessage = reason
        }
    }
}
