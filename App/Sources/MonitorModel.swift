import Buffer
import Capture
import CoreImage.CIFilterBuiltins
import Foundation
import Media
import Observation
import Playback
import Synchronization
import SwiftUI
import Transport
import UIKit

/// Monitor role: pairs cameras, receives up to four, buffers each and plays them live, delayed or
/// as a replay. Mode, delay and replay apply to all cameras together.
@MainActor
@Observable
final class MonitorModel {
    /// What the monitor shows when not in a replay.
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
    /// Set right away when a replay starts or ends, so the switcher does not wait for the players.
    private(set) var looping = false
    /// A camera asked this monitor to light up: its name, until the highlight ends.
    private(set) var identifyingCamera: String?
    /// The cameras in their places, in the order they first came. A lost camera keeps its place.
    private(set) var feeds: [CameraFeed] = []
    /// The camera shown full screen; nil shows the grid.
    private(set) var focusedID: String?
    /// A camera was turned away because the monitor is full: its name, shown for a few seconds.
    private(set) var rejectedCamera: String?
    private(set) var memoryFootprint: UInt64 = 0
    private(set) var availableMemory = 0
    private(set) var memoryWarnings = 0
    private(set) var listenProblem: NetworkProblem?
    let wifi = WiFiStatus()
    private(set) var pairingCode: PairingCode?
    /// Cameras paired with this monitor, by name.
    private(set) var knownCameras: [KnownCamera] = []
    var knownCameraCount: Int { knownCameras.count }
    private(set) var lastPairedCamera: String?

    var mode: Mode = .live {
        didSet { applyMode() }
    }

    /// Seconds. Shared by all cameras. The replay covers twice this, up to now.
    var delaySeconds: Int = MonitorModel.storedSeconds("delaySeconds") {
        didSet {
            UserDefaults.standard.set(delaySeconds, forKey: "delaySeconds")
            applyMode()
        }
    }

    /// Small pictures along the replay window, oldest first. Empty until rendered.
    private(set) var filmstrip: [FilmstripPicture] = []

    var delay: Duration { .seconds(delaySeconds) }

    var hasCamera: Bool { !feeds.isEmpty }

    /// The enlarged camera; with a single camera, that one.
    var focusedFeed: CameraFeed? {
        if let focusedID, let feed = feeds.first(where: { $0.id == focusedID }) { return feed }
        return feeds.count == 1 ? feeds[0] : nil
    }

    /// The camera last enlarged. It leads the replay (filmstrip, frame steps) and keeps leading
    /// in the grid until another one is enlarged.
    private(set) var leaderID: String?
    /// Until one is chosen: the camera whose replay covers the window best, picked when the
    /// replay starts. A camera that paused or joined late would leave gaps in the filmstrip.
    private var autoLeaderID: String?

    /// The camera whose state the controls, the filmstrip and the diagnostics follow.
    var referenceFeed: CameraFeed? {
        if let focusedFeed { return focusedFeed }
        for id in [leaderID, looping ? autoLeaderID : nil].compactMap({ $0 }) {
            if let feed = feeds.first(where: { $0.id == id }) { return feed }
        }
        return feeds.first
    }

    /// Which camera's pictures the filmstrip shows; nil with one camera, where it is obvious.
    var filmstripCamera: CameraFeed? { feeds.count > 1 ? referenceFeed : nil }

    var loopState: LoopState? { referenceFeed?.loopState }

    var isLooping: Bool { looping }

    /// What the switcher shows as selected.
    var displayMode: DisplayMode {
        if looping { return .loop }
        return mode == .live ? .live : .delayed
    }

    /// Room for more cameras, real or test.
    var freeSlots: Int { MonitorReceiver.maximumCameras - feeds.count }

    var testCameraCount: Int { testCameras.count }

    /// This device's camera as one more tile. Remembered.
    private(set) var usesOwnCamera = UserDefaults.standard.bool(forKey: "ownCamera")
    /// Front or back; the back camera when someone else holds the monitor and films.
    var ownCameraSide = CameraSide(rawValue: UserDefaults.standard.string(forKey: "ownCameraSide") ?? "") ?? .front {
        didSet {
            UserDefaults.standard.set(ownCameraSide.rawValue, forKey: "ownCameraSide")
            if ownCameraSide != oldValue, localCamera != nil { startLocalCamera() }
        }
    }
    /// Why the own camera could not be turned on.
    private(set) var ownCameraProblem: String?
    /// The own camera's rate in use (the chosen one where the camera can do it). The choice is remembered.
    private(set) var ownCameraFramesPerSecond = MonitorModel.storedOwnFrameRate
    /// The rates the own camera can do; known once it runs.
    private(set) var ownCameraFrameRates = CameraCapture.frameRates
    private static let ownFrameRateKey = "ownCameraFramesPerSecond"
    private static var storedOwnFrameRate: Int {
        let stored = UserDefaults.standard.integer(forKey: ownFrameRateKey)
        return CameraCapture.frameRates.contains(stored) ? stored : CameraCapture.frameRates[0]
    }

    /// 60 fps makes slow motion of the own camera smoother; 30 fps keeps the device cooler.
    func setOwnCameraFramesPerSecond(_ rate: Int) {
        guard ownCameraFrameRates.contains(rate) else { return }
        UserDefaults.standard.set(rate, forKey: Self.ownFrameRateKey)
        ownCameraFramesPerSecond = rate
        localCamera?.setFramesPerSecond(rate) { [weak self] actual in
            self?.ownCameraFramesPerSecond = actual
        }
    }

    /// Videos saved so far of the ones asked for, while saving.
    private(set) var saveProgress: (done: Int, total: Int)?
    /// What saving did, shown for a few seconds.
    private(set) var saveNote: String?
    @ObservationIgnored private var saveNoteTask: Task<Void, Never>?

    @ObservationIgnored private let registry = StreamRegistry()
    @ObservationIgnored private let pairingStore: any PairingStore = KeychainPairingStore()
    @ObservationIgnored private let monitorID = DeviceIdentity.id()
    @ObservationIgnored private var receiver: MonitorReceiver?
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var identifyTask: Task<Void, Never>?
    @ObservationIgnored private var identifyingCameraID: String?
    @ObservationIgnored private var rejectedTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    @ObservationIgnored private var filmstripTask: Task<Void, Never>?
    @ObservationIgnored private var testCameras: [TestCamera] = []
    @ObservationIgnored private var localCamera: LocalCamera?

    init() {
        var color = UserDefaults.standard.string(forKey: "monitorColorHex") ?? ""
        if Color(hex: color) == nil {
            color = IdentityColor.random()
            UserDefaults.standard.set(color, forKey: "monitorColorHex")
        }
        monitorColor = color
        monitorName = UserDefaults.standard.string(forKey: "monitorName") ?? ""
        refreshKnownCameras()
        applyMode()
    }

    func start() {
        guard receiver == nil else { return }
        let registry = registry
        let receiver = MonitorReceiver(name: monitorName, monitorID: monitorID, color: monitorColor,
                                       store: pairingStore) { [weak self] event in
            switch event {
            case .sample(let cameraID, let sample, let arrival):
                // Straight into the buffer, on the network queue.
                if registry.store(for: cameraID).append(sample, arrival: arrival) == .droppedAwaitingKeyframe,
                   registry.shouldRequestKeyframe(from: cameraID) {
                    Task { @MainActor in self?.receiver?.requestKeyframe(cameraID: cameraID) }
                }
            case .discontinuity(let cameraID):
                registry.store(for: cameraID).markDiscontinuity()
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

        if usesOwnCamera { startLocalCamera() }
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
        testCameras.forEach { $0.stop() }
        testCameras = []
        localCamera?.stop()
        localCamera = nil
        feeds.forEach { $0.stop() }
        feeds = []
        focusedID = nil
        leaderID = nil
        autoLeaderID = nil
        registry.removeAll()
        statisticsTask?.cancel()
        if let memoryObserver {
            NotificationCenter.default.removeObserver(memoryObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        looping = false
        filmstripTask?.cancel()
        filmstrip = []
        stopIdentifying()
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
        refreshKnownCameras()
    }

    /// Takes one camera off. It stays paired and comes back when started again on the camera.
    func disconnect(_ id: String) {
        receiver?.disconnect(cameraID: id)
        remove(id)
    }

    /// Deletes one camera's pairing; it needs the QR code again. The others stay.
    func forget(_ id: String) {
        receiver?.forgetCamera(id)
        remove(id)
        refreshKnownCameras()
    }

    /// The name a camera shows now, else the one it had when it paired.
    func name(of camera: KnownCamera) -> String {
        feeds.first { $0.id == camera.cameraID }?.name ?? camera.name
    }

    func isConnected(_ id: String) -> Bool {
        feeds.contains { $0.id == id && $0.connection == .connected }
    }

    private func refreshKnownCameras() {
        knownCameras = pairingStore.knownCameras().sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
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

    // MARK: Grid

    /// Enlarges a camera; nil goes back to the grid.
    func focus(_ id: String?) {
        guard focusedID != id else { return }
        focusedID = id
        // Brought to the front, it leads from now on, also back in the grid.
        if let id { leaderID = id }
        if looping { renderFilmstrip() }
    }

    /// Takes a tile away: a lost camera's, or a test camera with it. A camera gets a new place if it comes back.
    func remove(_ id: String) {
        if let index = testCameras.firstIndex(where: { $0.id == id }) {
            testCameras.remove(at: index).stop()
        }
        if id == LocalCamera.id {
            localCamera?.stop()
            localCamera = nil
            usesOwnCamera = false
            UserDefaults.standard.set(false, forKey: "ownCamera")
        }
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        let feed = feeds.remove(at: index)
        feed.stop()
        registry.remove(id)
        if focusedID == id { focusedID = nil }
        if leaderID == id { leaderID = nil }
        if autoLeaderID == id { autoLeaderID = nil }
        applyMode()
        if looping { renderFilmstrip() }
    }

    /// Turns this device's camera on as a tile, or off.
    func setOwnCamera(_ on: Bool) {
        ownCameraProblem = nil
        if on {
            guard localCamera != nil || freeSlots > 0 else {
                ownCameraProblem = String(localized: "All \(MonitorReceiver.maximumCameras) places are taken.")
                return
            }
            usesOwnCamera = true
            UserDefaults.standard.set(true, forKey: "ownCamera")
            startLocalCamera()
        } else {
            withAnimation(.snappy) { remove(LocalCamera.id) }
        }
    }

    /// Starts the camera on the chosen side; a running one is replaced, its tile stays.
    private func startLocalCamera() {
        let hasTile = feeds.contains { $0.id == LocalCamera.id }
        guard hasTile || freeSlots > 0 else {
            usesOwnCamera = false
            return
        }
        localCamera?.stop()
        let store = registry.store(for: LocalCamera.id)
        store.markDiscontinuity()
        let camera = LocalCamera(side: ownCameraSide, framesPerSecond: Self.storedOwnFrameRate, store: store,
                                 bitRate: currentBitRate(adding: hasTile ? 0 : 1)) {
            [weak self] event in self?.handleLocalCapture(event)
        }
        localCamera = camera
        let feed = addFeed(id: LocalCamera.id, name: LocalCamera.name, kind: .local)
        feed.interrupted = false
        feed.pauseNote = nil
        applyMode()
        Task { [weak self] in
            do {
                try await camera.start()
                guard let self, self.localCamera === camera else { return }
                // The other side may not do 60 fps: show what it really films at.
                self.ownCameraFrameRates = camera.frameRates
                self.ownCameraFramesPerSecond = camera.framesPerSecond
            } catch {
                guard let self, self.localCamera === camera else { return }
                self.remove(LocalCamera.id)
                self.ownCameraProblem = Self.text(for: error, side: camera.side)
            }
        }
    }

    private func handleLocalCapture(_ event: CameraCapture.Event) {
        guard let feed = feeds.first(where: { $0.id == LocalCamera.id }) else { return }
        switch event {
        case .running, .interruptionEnded:
            feed.interrupted = false
            feed.pauseNote = nil
        case .interrupted(let reason):
            feed.interrupted = true
            feed.pauseNote = CameraModel.text(for: reason)
        case .failed:
            feed.interrupted = true
            feed.pauseNote = String(localized: "The camera reports an error.")
        }
    }

    private static func text(for error: Error, side: CameraSide) -> String {
        switch error as? CameraCapture.CaptureError {
        case .accessDenied:
            String(localized: "No access to the camera. Allow it in Settings.")
        case .noCamera:
            side == .front ? String(localized: "This device has no front camera.")
                           : String(localized: "This device has no back camera.")
        default:
            String(localized: "The camera couldn't be set up.")
        }
    }

    /// Test cameras fill free places; 0 removes them.
    func setTestCameraCount(_ count: Int) {
        let target = max(0, min(count, testCameras.count + freeSlots))
        while testCameras.count > target, let camera = testCameras.last {
            remove(camera.id)
        }
        while testCameras.count < target {
            var number = 1
            while testCameras.contains(where: { $0.id == "test-\(number)" }) { number += 1 }
            let store = registry.store(for: "test-\(number)")
            let camera = TestCamera(number: number, store: store, bitRate: currentBitRate(adding: 1))
            testCameras.append(camera)
            addFeed(id: camera.id, name: camera.name, kind: .test)
            camera.start()
        }
        applyMode()
    }

    // MARK: Replay

    /// The switcher: live, delayed or replay.
    ///
    /// The replay holds twice the delay up to now and starts with the last delay's worth: from
    /// the frame the delayed picture was showing, one attempt at the exercise, with room to look
    /// further back. All cameras
    /// freeze the same instants on the monitor's clock, so they replay in step.
    func select(_ target: DisplayMode) {
        switch target {
        case .loop:
            guard !looping else { return }
            looping = startReplay()
            if looping {
                autoLeaderID = mostCompleteReplay()
                renderFilmstrip()
            }
        case .live, .delayed:
            if looping {
                feeds.forEach { $0.store.stopLoop() }
                looping = false
                autoLeaderID = nil
                filmstripTask?.cancel()
                filmstrip = []
            }
            mode = target == .live ? .live : .delayed
        }
    }

    private func startReplay() -> Bool {
        let stores = feeds.map(\.store)
        // Up to now: the attempt made during the delay has not been on screen yet.
        guard let end = stores.compactMap(\.newestPlayoutTime).max() else { return false }
        // Back to the oldest frame any camera has, so no camera's history is cut short.
        let oldest = stores.compactMap(\.oldestPlayoutTime).min() ?? end
        let start = max(end - delay * 2, oldest)
        var started = false
        for store in stores where store.startLoop(from: start, to: end, selection: delay) {
            started = true
        }
        return started
    }

    /// The camera with the most keyframes in its replay, i.e. the fewest gaps; the first on a tie.
    private func mostCompleteReplay() -> String? {
        var best: (id: String, count: Int)?
        for feed in feeds {
            let count = feed.store.loopKeyframes.count
            if count > (best?.count ?? 0) { best = (feed.id, count) }
        }
        return best?.id
    }

    func setLoopPaused(_ paused: Bool) { feeds.forEach { $0.store.setLoopPaused(paused) } }
    func setLoopRate(_ rate: Double) { feeds.forEach { $0.store.setLoopRate(rate) } }
    func seekLoop(to seconds: Double) { feeds.forEach { $0.store.seekLoop(to: .seconds(seconds)) } }
    func setLoopAutoRepeat(_ autoRepeat: Bool) { feeds.forEach { $0.store.setLoopAutoRepeat(autoRepeat) } }
    func setLoopRange(start: Double, end: Double) {
        feeds.forEach { $0.store.setLoopRange(start: .seconds(start), end: .seconds(end)) }
    }

    // MARK: Saving

    /// What "Sichern" saves without asking: the enlarged or only camera. Nil in the grid, where
    /// the user picks, since several videos fill the storage quickly.
    var saveTargetWithoutAsking: CameraFeed? {
        focusedFeed
    }

    /// Estimated size of the selected part of these cameras' replays, in bytes.
    func saveSize(of feeds: [CameraFeed]) -> Int {
        feeds.reduce(0) { $0 + ($1.store.replaySelection?.byteCount ?? 0) }
    }

    /// Saves the selected part of the replay of these cameras into Photos, one video each.
    func save(_ feeds: [CameraFeed]) {
        guard saveProgress == nil, !feeds.isEmpty else { return }
        // Taken now: the handles may move while the files are written.
        let clock = SystemClock()
        let jobs = feeds.compactMap { feed -> (ReplaySelection, Date)? in
            guard let selection = feed.store.replaySelection else { return nil }
            let age = clock.now() - selection.startPlayoutTime
            return (selection, Date().addingTimeInterval(-(age / .seconds(1))))
        }
        guard !jobs.isEmpty else { return }
        saveProgress = (0, jobs.count)
        Task {
            var saved = 0
            var endedEarly = false
            var failure: PhotoSaver.Failure?
            if await PhotoSaver.requestAccess() {
                for (selection, date) in jobs {
                    do {
                        endedEarly = try await PhotoSaver.save(selection, date: date) || endedEarly
                        saved += 1
                    } catch {
                        failure = .failed
                    }
                    saveProgress = (saved, jobs.count)
                }
            } else {
                failure = .denied
            }
            saveProgress = nil
            showSaveNote(saved: saved, endedEarly: endedEarly, failure: failure)
        }
    }

    private func showSaveNote(saved: Int, endedEarly: Bool, failure: PhotoSaver.Failure?) {
        switch (saved, failure) {
        case (_, .denied?):
            saveNote = String(localized: "No access to Photos. Allow it in Settings under Rewynd › Photos.")
        case (0, _):
            saveNote = String(localized: "The video could not be saved.")
        case (_, .failed?):
            saveNote = String(localized: "Saved \(saved) videos to Photos, one failed.")
        default:
            saveNote = saved == 1 ? String(localized: "Video saved to Photos.")
                                  : String(localized: "Saved \(saved) videos to Photos.")
            if endedEarly {
                saveNote! += " " + String(localized: "The camera was turned meanwhile, so one video is shorter.")
            }
        }
        saveNoteTask?.cancel()
        saveNoteTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.saveNote = nil
        }
    }

    /// Frame steps follow the reference camera's frames; the others go to the same instant.
    func stepLoop(by frames: Int) {
        guard let reference = referenceFeed else { return }
        reference.store.stepLoop(by: frames)
        guard let position = reference.store.loopState?.position else { return }
        for feed in feeds where feed !== reference {
            feed.store.seekLoop(to: position)
            feed.store.setLoopPaused(true)
        }
    }

    /// How many pictures the filmstrip shows at most; keyframes come once a second.
    static let filmstripCount = 16

    private func renderFilmstrip() {
        filmstripTask?.cancel()
        filmstrip = []
        guard let keyframes = referenceFeed?.store.loopKeyframes, !keyframes.isEmpty else { return }
        // Evenly spread over the window.
        let count = min(Self.filmstripCount, keyframes.count)
        let picked = (0..<count).map { keyframes[$0 * keyframes.count / count] }
        filmstripTask = Task { [weak self] in
            let images = await Task.detached(priority: .userInitiated) {
                ThumbnailRenderer.render(picked.map(\.sample))
            }.value
            guard !Task.isCancelled, let self, self.looping else { return }
            self.filmstrip = zip(picked, images).compactMap { keyframe, image in
                image.map { FilmstripPicture(position: keyframe.position.seconds, image: $0) }
            }
        }
    }

    // MARK: Internals

    private static func storedSeconds(_ key: String) -> Int {
        let value = UserDefaults.standard.integer(forKey: key)
        return durationRange.contains(value) ? value : 20
    }

    /// Mode and buffer size for every camera. The buffer holds the delay and a replay of twice
    /// the delay at the bit rate the cameras send with; less after memory warnings.
    private func applyMode() {
        let playback: PlaybackMode = mode == .live ? .live : .delayed(delay)
        var limits = RingBuffer.Limits.replay(delay: delay, bitRate: currentBitRate())
        if memoryWarnings > 0 {
            let statistics = referenceFeed?.store.statistics ?? RingBuffer.Statistics()
            for _ in 0..<memoryWarnings {
                limits = limits.reducedForMemoryWarning(statistics: statistics, minimumDuration: delay + .seconds(15))
            }
        }
        registry.configure(mode: playback, limits: limits)
        let bitRate = currentBitRate()
        testCameras.forEach { $0.setBitRate(bitRate) }
        localCamera?.setBitRate(bitRate)
        // Cameras on this device take places the iPhones can no longer have.
        receiver?.setLocalCameraCount(testCameras.count + (localCamera == nil ? 0 : 1))
    }

    /// What each camera sends with this many cameras (real ones are told the same by the receiver).
    private func currentBitRate(adding extra: Int = 0) -> Int {
        Int(MonitorReceiver.bitRate(forCameraCount: feeds.count + extra))
    }

    @discardableResult
    private func addFeed(id: String, name: String, kind: CameraFeed.Kind = .remote) -> CameraFeed {
        if let feed = feeds.first(where: { $0.id == id }) {
            feed.name = name
            feed.connection = .connected
            feed.interrupted = false
            return feed
        }
        let feed = CameraFeed(id: id, name: name, store: registry.store(for: id), kind: kind)
        feeds.append(feed)
        feed.start()
        applyMode()
        return feed
    }

    private func handle(_ event: MonitorReceiver.Event) {
        switch event {
        case .listening:
            listenProblem = nil
        case .cameraConnected(let name, let cameraID):
            addFeed(id: cameraID, name: name)
            // The camera that asked is here now: the light has done its job.
            if identifyingCameraID == cameraID { stopIdentifying() }
        case .identifyRequested(let cameraName, let cameraID):
            // A late request from a camera already shown would only cover the pictures.
            if feeds.contains(where: { $0.id == cameraID && $0.connection == .connected }) { return }
            identifyingCamera = cameraName
            identifyingCameraID = cameraID
            identifyTask?.cancel()
            identifyTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.stopIdentifying()
            }
        case .cameraPaired(let camera):
            lastPairedCamera = camera.name
            // The used code is no longer valid; show the new one.
            pairingCode = receiver?.pairingCode
            refreshKnownCameras()
        case .cameraStatus(let cameraID, let status):
            feeds.first { $0.id == cameraID }?.interrupted = status == .interrupted
        case .cameraDisconnected(let cameraID, let reason):
            guard let feed = feeds.first(where: { $0.id == cameraID }) else { return }
            // A camera that announced a pause and then closed is not lost: it comes back.
            feed.connection = feed.interrupted ? .paused : .lost(reason: reason)
            feed.interrupted = false
        case .cameraRejectedFull(let name):
            rejectedCamera = name
            rejectedTask?.cancel()
            rejectedTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.rejectedCamera = nil
            }
        case .failed(let reason):
            listenProblem = reason
        case .sample, .discontinuity:
            break
        }
    }

    private func stopIdentifying() {
        identifyTask?.cancel()
        identifyTask = nil
        identifyingCamera = nil
        identifyingCameraID = nil
    }

    private func refreshStatistics() {
        feeds.forEach { $0.refreshStatistics() }
        memoryFootprint = Diagnostics.memoryFootprint()
        availableMemory = Diagnostics.availableMemory()
    }

    /// Shrinks the buffers, but never below what the delay itself needs. The replay then holds
    /// less than twice the delay.
    private func handleMemoryWarning() {
        memoryWarnings += 1
        applyMode()
    }
}

/// One picture of the replay's filmstrip.
struct FilmstripPicture: Identifiable {
    /// Seconds from the start of the replay window.
    var position: Double
    var image: CGImage
    var id: Double { position }
}
