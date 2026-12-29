import Capture
import Foundation
import Media
import Network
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

/// Camera role: pairs with a monitor, captures, encodes and streams to it.
@MainActor
@Observable
final class CameraModel {
    enum LinkState: Equatable {
        case idle
        /// A code was scanned; waiting for that monitor to show up in Bonjour.
        case searching(String)
        case connecting(String)
        case connected(String)
        case reconnecting(String, reason: String?)
        /// The app is in the background (e.g. the iPhone is locked); reconnects on return.
        case paused(String)
    }

    private(set) var monitors: [DiscoveredMonitor] = []
    private(set) var knownMonitorIDs: Set<String> = []
    private(set) var linkState: LinkState = .idle
    private(set) var browseProblem: NetworkProblem?
    /// No monitor showed up for a while: time to explain why.
    private(set) var searchingLong = false
    let wifi = WiFiStatus()
    private(set) var captureMessage: String?
    /// Shown when pairing failed or the monitor no longer knows us.
    private(set) var pairingMessage: String?
    private(set) var statistics = CameraLink.Statistics()
    private(set) var capture: CameraCapture?
    let usesTestSource: Bool
    /// The rate in use. The choice is remembered per monitor, and the last one for the next start.
    private(set) var framesPerSecond: Int
    /// The rates this camera can do; the choice is only offered with more than one.
    private(set) var frameRates: [Int] = [30]
    private static let frameRateKey = "cameraFramesPerSecond"
    private static let monitorFrameRatesKey = "cameraFramesPerSecondByMonitor"

    /// A paired monitor the user tapped; connecting waits for their confirmation.
    struct Confirmation: Identifiable, Equatable {
        enum Identify: Equatable { case lighting, identified, noAnswer }
        var monitor: DiscoveredMonitor
        var identify: Identify
        var id: String { monitor.monitorID ?? monitor.name }
    }

    var confirmation: Confirmation? {
        didSet { updateScanning() }
    }

    @ObservationIgnored private let slot = LinkSlot()
    @ObservationIgnored private let encoder: HEVCEncoder
    @ObservationIgnored private let store: any PairingStore = KeychainPairingStore()
    @ObservationIgnored private let cameraID = DeviceIdentity.id()
    @ObservationIgnored private var synthetic: SyntheticVideoSource?
    @ObservationIgnored private var browser: MonitorBrowser?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private let deviceName = UIDevice.current.name
    /// A scanned code whose monitor has not been found yet.
    @ObservationIgnored private var pendingCode: PairingCode?
    /// The scanner reports a code with nearly every frame; this lets only the first one through.
    @ObservationIgnored private var scanFilter = ScannedCodeFilter()
    /// Identifies the current link, so events from a stopped one are ignored.
    @ObservationIgnored private var linkToken = UUID()
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    init() {
        #if targetEnvironment(simulator)
        usesTestSource = true
        #else
        usesTestSource = UserDefaults.standard.bool(forKey: "testSource")
        #endif
        let stored = UserDefaults.standard.integer(forKey: Self.frameRateKey)
        let rate = CameraCapture.frameRates.contains(stored) ? stored : CameraCapture.frameRates[0]
        framesPerSecond = rate
        let slot = slot
        encoder = HEVCEncoder(settings: .init(framesPerSecond: rate)) { sample in
            slot.link?.send(sample)
        }
        refreshKnownMonitors()
    }

    var isLinked: Bool {
        if case .idle = linkState { return false }
        return true
    }

    func start() async {
        observeLifecycle()
        startBrowsing()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.monitors.isEmpty else { return }
            self.searchingLong = true
        }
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
        wifi.stop()
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        lifecycleObservers = []
        endLink()
        browser?.stop()
        browser = nil
        capture?.stopScanningCodes()
        capture?.stop()
        synthetic?.stop()
        statisticsTask?.cancel()
        encoder.invalidate()
    }

    /// Text typed in by the user.
    func submit(code text: String) {
        // A new code may replace a link that is not streaming (e.g. a monitor that no longer answers).
        if case .connected = linkState { return }
        guard let code = PairingCode(text: text) else {
            pairingMessage = String(localized: "That's not a Rewynd code.")
            return
        }
        startPairing(with: code)
    }

    /// A code from the camera image. Only counts while nothing else is going on.
    private func scanned(_ text: String) {
        let idle = linkState == .idle && confirmation == nil
        guard let code = scanFilter.accept(text, isIdle: idle) else { return }
        startPairing(with: code)
    }

    private func startPairing(with code: PairingCode) {
        pairingMessage = nil
        confirmation = nil
        endLink()
        pendingCode = code
        linkState = .searching(code.monitorName)
        updateScanning()
        connectIfPossible()
    }

    /// Tapping a monitor in the list. A paired one lights up and the user confirms; others need the QR code.
    func select(_ monitor: DiscoveredMonitor) {
        guard knownMonitor(for: monitor) != nil else {
            pairingMessage = String(localized: "This camera isn't paired with \(monitor.name) yet. Scan the QR code on the monitor.")
            return
        }
        pairingMessage = nil
        confirmation = Confirmation(monitor: monitor, identify: .lighting)
        identify(monitor)
    }

    /// Lights the monitor in the confirmation up (again).
    func identifyAgain() {
        guard let monitor = confirmation?.monitor else { return }
        confirmation?.identify = .lighting
        identify(monitor)
    }

    func confirmConnect() {
        guard let chosen = confirmation?.monitor else { return }
        // Use the newest address in case the monitor was renamed meanwhile.
        let monitor = monitors.first { $0.monitorID != nil && $0.monitorID == chosen.monitorID } ?? chosen
        guard let known = knownMonitor(for: monitor) else { return }
        confirmation = nil
        connect(to: monitor, credential: .known(known))
    }

    func cancelConfirmation() {
        confirmation = nil
    }

    func disconnect() {
        pendingCode = nil
        scanFilter.reset()
        endLink()
    }

    private func knownMonitor(for monitor: DiscoveredMonitor) -> KnownMonitor? {
        guard let id = monitor.monitorID else { return nil }
        return store.knownMonitors().first { $0.monitorID == id }
    }

    private func identify(_ monitor: DiscoveredMonitor) {
        guard let known = knownMonitor(for: monitor) else { return }
        MonitorIdentifier.identify(monitor, with: known, deviceName: deviceName) { [weak self] result in
            Task { @MainActor in
                guard let self, self.confirmation?.monitor == monitor else { return }
                switch result {
                case .identified:
                    self.confirmation?.identify = .identified
                case .noAnswer:
                    self.confirmation?.identify = .noAnswer
                case .rejected:
                    self.store.forgetMonitor(known.monitorID)
                    self.refreshKnownMonitors()
                    self.confirmation = nil
                    self.pairingMessage = String(localized: "\(monitor.name) no longer knows this camera. Please scan the QR code again.")
                }
            }
        }
    }

    /// 60 fps makes motion and slow motion smoother; 30 fps saves battery and keeps the device cooler.
    /// Remembered for the monitor connected now, so it is chosen again when connecting to it.
    func setFramesPerSecond(_ rate: Int) {
        guard frameRates.contains(rate) else { return }
        UserDefaults.standard.set(rate, forKey: Self.frameRateKey)
        if let id = slot.link?.monitor.monitorID {
            var rates = Self.monitorFrameRates
            rates[id] = rate
            UserDefaults.standard.set(rates, forKey: Self.monitorFrameRatesKey)
        }
        switchFrameRate(to: rate)
    }

    private static var monitorFrameRates: [String: Int] {
        UserDefaults.standard.dictionary(forKey: monitorFrameRatesKey) as? [String: Int] ?? [:]
    }

    /// The rate last used with this monitor, if any and if this camera can do it.
    private func rememberedFrameRate(for monitor: DiscoveredMonitor) -> Int? {
        guard let id = monitor.monitorID, let rate = Self.monitorFrameRates[id], frameRates.contains(rate) else { return nil }
        return rate
    }

    private func switchFrameRate(to rate: Int) {
        guard rate != framesPerSecond else { return }
        if let capture {
            capture.setFramesPerSecond(rate) { [weak self] actual in
                self?.applied(framesPerSecond: actual)
            }
        } else if let synthetic {
            synthetic.stop()
            let source = SyntheticVideoSource(framesPerSecond: rate)
            self.synthetic = source
            source.start(handler: deliver)
            applied(framesPerSecond: rate)
        }
    }

    private func applied(framesPerSecond rate: Int) {
        framesPerSecond = rate
        encoder.setFramesPerSecond(rate)
    }

    func cancelSearch() {
        pendingCode = nil
        scanFilter.reset()
        if case .searching = linkState { linkState = .idle }
        updateScanning()
    }

    // MARK: Internals

    private func connect(to monitor: DiscoveredMonitor, credential: CameraLink.Credential) {
        endLink()
        pairingMessage = nil
        let token = UUID()
        let link = CameraLink(monitor: monitor, credential: credential, cameraID: cameraID, deviceName: deviceName,
                              store: store) { [weak self] event in
            Task { @MainActor in
                // Events of a link that was replaced meanwhile must not touch the new one.
                guard let self, self.linkToken == token else { return }
                self.handle(event, monitor: monitor)
            }
        }
        linkToken = token
        slot.link = link
        if let rate = rememberedFrameRate(for: monitor) {
            switchFrameRate(to: rate)
        }
        linkState = .connecting(monitor.name)
        link.start()
        updateScanning()
    }

    private func endLink() {
        slot.link?.stop()
        slot.link = nil
        linkToken = UUID()
        linkState = .idle
        updateScanning()
    }

    /// Connects to a scanned monitor once it shows up. Paired monitors are never connected
    /// without the user's confirmation, since several monitors may be set up side by side.
    private func connectIfPossible() {
        guard slot.link == nil, let code = pendingCode,
              let monitor = monitors.first(where: { $0.monitorID == code.monitorID }) else { return }
        pendingCode = nil
        connect(to: monitor, credential: .pairing(code))
    }

    private func observeLifecycle() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enterBackground() }
        })
        lifecycleObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                                     queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enterForeground() }
        })
    }

    /// iOS suspends the app shortly after it leaves the screen. Tell the monitor and close
    /// cleanly, with a little background time so the message goes out.
    private func enterBackground() {
        guard let link = slot.link else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "Pause stream")
        link.pause()
        linkState = .paused(link.monitor.name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func enterForeground() {
        guard let link = slot.link, case .paused(let name) = linkState else { return }
        linkState = .reconnecting(name, reason: nil)
        encoder.requestKeyframe()
        link.resume()
    }

    /// A renamed monitor shows up under a new Bonjour name: keep the link and the confirmation on it.
    private func followRenamedMonitors() {
        if let link = slot.link, let id = link.monitor.monitorID,
           let current = monitors.first(where: { $0.monitorID == id }) {
            link.update(monitor: current)
        }
        if let id = confirmation?.monitor.monitorID, let current = monitors.first(where: { $0.monitorID == id }),
           current != confirmation?.monitor {
            confirmation?.monitor = current
        }
    }

    private func refreshKnownMonitors() {
        knownMonitorIDs = Set(store.knownMonitors().map(\.monitorID))
    }

    /// The scanner only runs while nothing else is going on: no link, no search, no confirmation.
    private func updateScanning() {
        guard let capture else { return }
        if linkState == .idle && confirmation == nil {
            capture.startScanningCodes { [weak self] text in
                Task { @MainActor in self?.scanned(text) }
            }
        } else {
            capture.stopScanningCodes()
        }
    }

    private func startBrowsing() {
        let browser = MonitorBrowser()
        self.browser = browser
        browser.start { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                switch event {
                case .monitors(let monitors):
                    self.monitors = monitors
                    self.browseProblem = nil
                    if !monitors.isEmpty { self.searchingLong = false }
                    self.followRenamedMonitors()
                    self.connectIfPossible()
                case .failed(let reason):
                    self.browseProblem = reason
                }
            }
        }
    }

    /// Hands camera frames to the encoder.
    private var deliver: @Sendable (CapturedFrame) -> Void {
        let slot = slot
        let encoder = encoder
        return { frame in
            // Only spend battery on encoding while a monitor is connected.
            guard slot.link != nil else { return }
            encoder.encode(frame)
        }
    }

    private func startSource() async {
        if usesTestSource {
            let source = SyntheticVideoSource(framesPerSecond: framesPerSecond)
            synthetic = source
            frameRates = CameraCapture.frameRates
            source.start(handler: deliver)
            return
        }

        guard await CameraCapture.requestAccess() else {
            captureMessage = Self.text(for: .accessDenied)
            return
        }
        let capture = CameraCapture(framesPerSecond: framesPerSecond, frames: deliver) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        do {
            try capture.configure()
            self.capture = capture
            frameRates = capture.supportedFrameRates
            applied(framesPerSecond: capture.framesPerSecond)
            capture.start()
            updateScanning()
        } catch let error as CameraCapture.CaptureError {
            captureMessage = Self.text(for: error)
        } catch {
            captureMessage = error.localizedDescription
        }
    }

    private func handle(_ event: CameraLink.Event, monitor: DiscoveredMonitor) {
        let monitor = slot.link?.monitor ?? monitor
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
            pairingMessage = nil
            updateScanning()
        case .paired:
            refreshKnownMonitors()
        case .rejected:
            let wasKnown: Bool
            switch slot.link?.credential {
            case .known: wasKnown = true
            case .pairing(let code):
                wasKnown = false
                // An expired or used code stays in view: don't try it again and again.
                scanFilter.refuse(code)
            case nil: wasKnown = false
            }
            pairingMessage = wasKnown
                ? String(localized: "\(monitor.name) no longer knows this camera. Please scan the QR code again.")
                : String(localized: "The code is invalid or has expired. Please scan the current QR code.")
            refreshKnownMonitors()
            endLink()
        case .notAnswering:
            pairingMessage = String(localized: "\(monitor.name) isn't responding. Is the monitor locked or the app closed? If it forgot this camera, please scan the QR code again.")
        case .disconnected(let reason):
            linkState = .reconnecting(monitor.name, reason: reason)
            updateScanning()
        case .keyframeNeeded:
            encoder.requestKeyframe()
        case .bitRate(let bitsPerSecond):
            encoder.setAverageBitRate(bitsPerSecond)
        case .monitorFull:
            if case .pairing(let code) = slot.link?.credential {
                // Scanning it again would only be turned away again.
                scanFilter.refuse(code)
            }
            pairingMessage = String(localized: "\(monitor.name) already shows \(MonitorReceiver.maximumCameras) cameras. Disconnect one of them first.")
            endLink()
        case .dismissed(let forgotten):
            // Paired monitors are only joined on a tap, so this stays apart until someone wants it back.
            if forgotten {
                refreshKnownMonitors()
                pairingMessage = String(localized: "\(monitor.name) forgot this camera. Scan the QR code again to connect it.")
            } else {
                pairingMessage = String(localized: "\(monitor.name) disconnected this camera. Tap the monitor to connect it again.")
            }
            endLink()
        }
    }

    private func handle(_ event: CameraCapture.Event) {
        switch event {
        case .running, .interruptionEnded:
            captureMessage = nil
            slot.link?.send(status: .running)
            encoder.requestKeyframe()
        case .interrupted(let reason):
            captureMessage = Self.text(for: reason)
            slot.link?.send(status: .interrupted)
        case .failed(let reason):
            captureMessage = reason
        }
    }

    static func text(for reason: CameraCapture.InterruptionReason) -> String {
        switch reason {
        case .background: String(localized: "App in the background")
        case .usedByAnotherApp: String(localized: "Another app is using the camera")
        case .multipleForegroundApps: String(localized: "Camera unavailable while several apps are in the foreground")
        case .systemPressure: String(localized: "Device too warm, camera paused")
        case .other: String(localized: "Camera interrupted")
        }
    }

    private static func text(for error: CameraCapture.CaptureError) -> String {
        switch error {
        case .noCamera: String(localized: "This device has no back camera.")
        case .cannotAddInput, .cannotAddOutput: String(localized: "The camera couldn't be set up.")
        case .accessDenied: String(localized: "No access to the camera. Allow it in Settings.")
        }
    }
}
