import Foundation
import Media
import Network
import Synchronization
import Testing
@testable import Transport

/// Collects events from callbacks and lets a test wait for them.
final class EventLog<Event: Sendable>: Sendable {
    private let events = Mutex<[Event]>([])

    func append(_ event: Event) {
        events.withLock { $0.append(event) }
    }

    var all: [Event] { events.withLock { $0 } }

    /// Waits until `condition` holds for the collected events.
    func wait(timeout: Duration = .seconds(10), until condition: ([Event]) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(all) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(all)
    }
}

extension Array where Element == CameraLink.Event {
    func connectedCount() -> Int { filter { if case .connected = $0 { true } else { false } }.count }
    var wasRejected: Bool { contains { if case .rejected = $0 { true } else { false } } }
}

extension Array where Element == MonitorReceiver.Event {
    var samples: [EncodedSample] { compactMap { if case .sample(_, let sample, _) = $0 { sample } else { nil } } }
    func connectedCount() -> Int { filter { if case .cameraConnected = $0 { true } else { false } }.count }
    var cameraLeft: Bool { contains { if case .cameraDisconnected = $0 { true } else { false } } }
}

extension EventLog where Event == CameraLink.Event {
    func connectedCount() -> Int { all.connectedCount() }
    var wasRejected: Bool { all.wasRejected }
}

extension EventLog where Event == MonitorReceiver.Event {
    var samples: [EncodedSample] { all.samples }
    func connectedCount() -> Int { all.connectedCount() }
    var cameraLeft: Bool { all.cameraLeft }
}

/// A monitor and cameras over real TCP and TLS on localhost.
@Suite("Loopback", .serialized)
struct LoopbackTests {
    static let format = WireProtocolTests.format
    let monitorID = "monitor-under-test"

    func sample(_ sequence: UInt64, size: Int = 5_000) -> EncodedSample {
        EncodedSample(sequence: sequence, presentationTime: Int64(sequence) * 33_333_333, isKeyframe: sequence % 30 == 0,
                      rotation: 90, format: Self.format, data: Data(repeating: UInt8(sequence % 256), count: size + Int(sequence)))
    }

    func startMonitor(log: EventLog<MonitorReceiver.Event>, store: some PairingStore,
                      port: NWEndpoint.Port = .any) async throws -> (MonitorReceiver, UInt16) {
        let receiver = MonitorReceiver(name: nil, monitorID: monitorID, store: store, port: port) { log.append($0) }
        try receiver.start()
        var port: UInt16 = 0
        let ready = await log.wait { events in
            for case .listening(let p) in events { port = p; return true }
            return false
        }
        try #require(ready && port != 0)
        return (receiver, port)
    }

    func link(to port: UInt16, credential: CameraLink.Credential, store: some PairingStore,
              cameraID: String = "camera-1", log: EventLog<CameraLink.Event>) -> CameraLink {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        return CameraLink(monitor: DiscoveredMonitor(name: "test", monitorID: monitorID, endpoint: endpoint),
                          credential: credential, cameraID: cameraID, deviceName: "Test Camera", store: store) { log.append($0) }
    }

    /// Pairs a camera with the receiver's code and returns once it streams.
    func pairedCamera(port: UInt16, receiver: MonitorReceiver, store: some PairingStore,
                      log: EventLog<CameraLink.Event>) async throws -> CameraLink {
        let camera = link(to: port, credential: .pairing(receiver.pairingCode), store: store, log: log)
        camera.start()
        try #require(await log.wait { $0.connectedCount() == 1 })
        return camera
    }

    @Test func pairsWithTheCodeAndStreams() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }

        let camera = try await pairedCamera(port: port, receiver: receiver, store: cameraStore, log: cameraLog)
        defer { camera.stop() }

        // Both sides remember the same key, which is not the session's pairing key.
        let known = try #require(cameraStore.knownMonitors().first)
        #expect(known.monitorID == monitorID)
        #expect(monitorStore.knownCameras().map(\.key) == [known.key])
        #expect(known.key != receiver.pairingCode.key)
        #expect(camera.credential == .known(known))

        for sequence in 0..<90 {
            camera.send(sample(UInt64(sequence)))
        }
        #expect(await monitorLog.wait { $0.samples.count == 90 })
        #expect(monitorLog.samples.map(\.sequence) == Array(0..<90))
        #expect(monitorLog.samples[45].data == sample(45).data)
    }

    @Test func knownCameraReconnectsWithoutTheCode() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let firstLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (first, port) = try await startMonitor(log: firstLog, store: monitorStore)
        let camera = try await pairedCamera(port: port, receiver: first, store: cameraStore, log: cameraLog)
        defer { camera.stop() }

        // A new monitor session has a new pairing code, but still knows the camera.
        first.stop()
        #expect(await cameraLog.wait { $0.contains { if case .disconnected = $0 { true } else { false } } })
        let secondLog = EventLog<MonitorReceiver.Event>()
        let (second, _) = try await startMonitor(log: secondLog, store: monitorStore, port: NWEndpoint.Port(rawValue: port)!)
        defer { second.stop() }
        #expect(second.pairingCode.key != first.pairingCode.key)

        #expect(await secondLog.wait(timeout: .seconds(15)) { $0.connectedCount() == 1 })
        #expect(await cameraLog.wait { $0.connectedCount() == 2 })
        #expect(!cameraLog.wasRejected)
    }

    @Test func unknownKeyIsRejected() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }

        // A code from another monitor session.
        let stale = PairingCode(monitorID: monitorID, monitorName: "old", key: PairingKeys.random())
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = link(to: port, credential: .pairing(stale), store: InMemoryPairingStore(), log: cameraLog)
        camera.start()
        defer { camera.stop() }

        #expect(await cameraLog.wait { $0.contains { if case .rejected = $0 { true } else { false } } })
        #expect(cameraLog.connectedCount() == 0)
        #expect(monitorLog.connectedCount() == 0)
        #expect(monitorLog.samples.isEmpty)
    }

    @Test func forgottenCameraIsRejectedAndForgetsTheMonitor() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let pairingLog = EventLog<CameraLink.Event>()
        let pairing = try await pairedCamera(port: port, receiver: receiver, store: cameraStore, log: pairingLog)
        pairing.stop()
        let known = try #require(cameraStore.knownMonitors().first)

        receiver.forgetAllCameras()
        #expect(monitorStore.knownCameras().isEmpty)

        let cameraLog = EventLog<CameraLink.Event>()
        let camera = link(to: port, credential: .known(known), store: cameraStore, log: cameraLog)
        camera.start()
        defer { camera.stop() }
        #expect(await cameraLog.wait { $0.contains { if case .rejected = $0 { true } else { false } } })
        #expect(cameraStore.knownMonitors().isEmpty)
    }

    @Test func wrongKeyForAKnownIdentityIsRejected() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let pairingLog = EventLog<CameraLink.Event>()
        let pairing = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: pairingLog)
        pairing.stop()

        // The paired camera's ID, but a guessed key.
        let pairedID = try #require(monitorStore.knownCameras().first?.cameraID)
        let forged = KnownMonitor(monitorID: monitorID, name: "test", cameraID: pairedID, key: PairingKeys.random())
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = link(to: port, credential: .known(forged), store: InMemoryPairingStore(), log: cameraLog)
        camera.start()
        defer { camera.stop() }
        #expect(await cameraLog.wait { $0.wasRejected })
        #expect(cameraLog.connectedCount() == 0, "events: \(cameraLog.all)")
    }

    @Test func strangerCannotPushTheCurrentCameraOff() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: cameraLog)
        defer { camera.stop() }

        let stranger = link(to: port, credential: .pairing(PairingCode(monitorID: monitorID, monitorName: "x", key: PairingKeys.random())),
                            store: InMemoryPairingStore(), cameraID: "stranger", log: EventLog())
        stranger.start()
        defer { stranger.stop() }
        try await Task.sleep(for: .seconds(1))

        camera.send(sample(0))
        #expect(await monitorLog.wait { $0.samples.count == 1 })
        #expect(!monitorLog.cameraLeft)
        #expect(monitorLog.connectedCount() == 1)
    }

    @Test func identifyLightsUpTheMonitorWithoutTakingOver() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        // One camera streams.
        let streaming = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        defer { streaming.stop() }
        // A second camera pairs, disconnects, and later only asks the monitor to light up.
        let secondLog = EventLog<CameraLink.Event>()
        let second = link(to: port, credential: .pairing(receiver.pairingCode), store: cameraStore, cameraID: "camera-2", log: secondLog)
        second.start()
        try #require(await secondLog.wait { $0.connectedCount() == 1 })
        second.stop()
        let known = try #require(cameraStore.knownMonitors().first)
        // Let the first camera take over again.
        streaming.stop()
        let again = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        defer { again.stop() }
        let connectedBefore = monitorLog.connectedCount()

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let result = await withCheckedContinuation { continuation in
            MonitorIdentifier.identify(DiscoveredMonitor(name: "test", monitorID: monitorID, endpoint: endpoint), with: known,
                                       deviceName: "Second") { continuation.resume(returning: $0) }
        }
        #expect(result == .identified)
        #expect(await monitorLog.wait { $0.contains { if case .identifyRequested(let name, _) = $0 { name == "Second" } else { false } } })
        // The streaming camera is still the current one.
        again.send(sample(0))
        #expect(await monitorLog.wait { $0.samples.contains { $0.sequence == 0 } })
        #expect(monitorLog.connectedCount() == connectedBefore)
    }

    @Test func identifyWithAnUnknownKeyIsNoAnswer() async throws {
        let (receiver, port) = try await startMonitor(log: EventLog(), store: InMemoryPairingStore())
        defer { receiver.stop() }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let forged = KnownMonitor(monitorID: monitorID, name: "x", cameraID: "nobody", key: PairingKeys.random())
        let result = await withCheckedContinuation { continuation in
            MonitorIdentifier.identify(DiscoveredMonitor(name: "test", monitorID: monitorID, endpoint: endpoint), with: forged,
                                       deviceName: "x", timeout: .seconds(2)) { continuation.resume(returning: $0) }
        }
        #expect(result != .identified)
    }

    @Test func eachPairingGetsItsOwnIDAndANewCode() async throws {
        let monitorStore = InMemoryPairingStore()
        let (receiver, port) = try await startMonitor(log: EventLog(), store: monitorStore)
        defer { receiver.stop() }
        let firstCode = receiver.pairingCode
        let firstStore = InMemoryPairingStore()
        let first = try await pairedCamera(port: port, receiver: receiver, store: firstStore, log: EventLog())
        first.stop()

        // The code that was just used no longer pairs.
        #expect(receiver.pairingCode.key != firstCode.key)
        let staleLog = EventLog<CameraLink.Event>()
        let stale = link(to: port, credential: .pairing(firstCode), store: InMemoryPairingStore(), cameraID: "camera-x", log: staleLog)
        stale.start()
        defer { stale.stop() }
        #expect(await staleLog.wait { $0.wasRejected })

        // Another camera claiming the same device ID gets a separate entry.
        let secondStore = InMemoryPairingStore()
        let second = try await pairedCamera(port: port, receiver: receiver, store: secondStore, log: EventLog())
        second.stop()
        let ids = Set(monitorStore.knownCameras().map(\.cameraID))
        #expect(ids.count == 2)
        #expect(firstStore.knownMonitors().first?.cameraID != secondStore.knownMonitors().first?.cameraID)
        #expect(!ids.contains("camera-1"))

        // The first camera's key still works.
        let knownFirst = try #require(firstStore.knownMonitors().first)
        let againLog = EventLog<CameraLink.Event>()
        let again = link(to: port, credential: .known(knownFirst), store: firstStore, log: againLog)
        again.start()
        defer { again.stop() }
        #expect(await againLog.wait { $0.connectedCount() == 1 })
    }

    @Test func forgettingCutsOffAtOnceEvenRightAfterPairing() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: cameraStore, log: cameraLog)
        defer { camera.stop() }

        // Right after pairing the listener is still restarting with the new key: forget now.
        receiver.forgetAllCameras()
        #expect(await monitorLog.wait { $0.cameraLeft })
        #expect(await cameraLog.wait { $0.contains { if case .disconnected = $0 { true } else { false } } })
        // Reconnecting with the forgotten key must fail.
        #expect(await cameraLog.wait(timeout: .seconds(15)) { $0.wasRejected })
        #expect(cameraLog.connectedCount() == 1)
    }

    @Test func manyQuickKeyChangesAllReachTheListener() async throws {
        let monitorStore = InMemoryPairingStore()
        let (receiver, port) = try await startMonitor(log: EventLog(), store: monitorStore)
        defer { receiver.stop() }
        // Pair three cameras back to back; every pairing changes the keys.
        var stores: [InMemoryPairingStore] = []
        for _ in 0..<3 {
            let store = InMemoryPairingStore()
            let camera = try await pairedCamera(port: port, receiver: receiver, store: store, log: EventLog())
            camera.stop()
            stores.append(store)
        }
        // Each camera's key must be accepted afterwards.
        for store in stores {
            let known = try #require(store.knownMonitors().first)
            let log = EventLog<CameraLink.Event>()
            let camera = link(to: port, credential: .known(known), store: store, log: log)
            camera.start()
            #expect(await log.wait { $0.connectedCount() == 1 })
            camera.stop()
        }
    }

    @Test func silentConnectionsDoNotBlockPairing() async throws {
        let (receiver, port) = try await startMonitor(log: EventLog(), store: InMemoryPairingStore())
        defer { receiver.stop() }
        // Eight plain TCP connections that never say anything.
        var silent: [NWConnection] = []
        for _ in 0..<8 {
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            connection.start(queue: DispatchQueue(label: "silent"))
            silent.append(connection)
        }
        defer { silent.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(300))
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        camera.stop()
    }

    @Test func linkFollowsARenamedMonitor() async throws {
        let monitorStore = InMemoryPairingStore()
        let cameraStore = InMemoryPairingStore()
        let (first, firstPort) = try await startMonitor(log: EventLog(), store: monitorStore)
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: firstPort, receiver: first, store: cameraStore, log: cameraLog)
        defer { camera.stop() }

        // The monitor now answers somewhere else (as after a rename, which changes the Bonjour name).
        first.stop()
        let (second, secondPort) = try await startMonitor(log: EventLog(), store: monitorStore)
        defer { second.stop() }
        let moved = DiscoveredMonitor(name: "renamed", monitorID: monitorID,
                                      endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: secondPort)!))
        camera.update(monitor: moved)
        #expect(await cameraLog.wait(timeout: .seconds(15)) { $0.connectedCount() == 2 })
        #expect(camera.monitor.name == "renamed")
    }

    @Test func linkIgnoresUpdatesForOtherMonitors() async throws {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        let camera = CameraLink(monitor: DiscoveredMonitor(name: "a", monitorID: "A", endpoint: endpoint),
                                credential: .pairing(PairingCode(monitorID: "A", monitorName: "a", key: PairingKeys.random())),
                                cameraID: "c", deviceName: "c", store: InMemoryPairingStore()) { _ in }
        camera.update(monitor: DiscoveredMonitor(name: "b", monitorID: "B", endpoint: endpoint))
        #expect(camera.monitor.name == "a")
    }

    @Test func pauseTellsTheMonitorAndResumeComesBackAtOnce() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: cameraLog)
        defer { camera.stop() }

        // The iPhone is locked.
        camera.pause()
        #expect(await monitorLog.wait { $0.contains { if case .cameraStatus(_, .interrupted) = $0 { true } else { false } } })
        #expect(await monitorLog.wait { $0.cameraLeft })
        // Nothing retries while in the background.
        try await Task.sleep(for: .seconds(3))
        #expect(cameraLog.connectedCount() == 1)
        #expect(monitorLog.connectedCount() == 1)

        // Unlocked: back without waiting for the retry delay.
        let resumed = ContinuousClock.now
        camera.resume()
        #expect(await cameraLog.wait { $0.connectedCount() == 2 })
        #expect(ContinuousClock.now - resumed < .seconds(1.5))
        #expect(await monitorLog.wait { $0.connectedCount() == 2 })

        // And it streams again.
        camera.send(sample(0))
        #expect(await monitorLog.wait { $0.samples.contains { $0.sequence == 0 } })
    }

    @Test func resumeTwiceOpensOneConnection() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: cameraLog)
        defer { camera.stop() }
        camera.pause()
        #expect(await monitorLog.wait { $0.cameraLeft })
        camera.resume()
        camera.resume()
        #expect(await cameraLog.wait { $0.connectedCount() == 2 })
        try await Task.sleep(for: .seconds(3))
        #expect(cameraLog.connectedCount() == 2)
        #expect(monitorLog.connectedCount() == 2)
    }

    @Test func monitorRefreshKeepsTheCameraAndAcceptsNewOnes() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        defer { camera.stop() }

        // The iPad comes back from being locked.
        receiver.resume()
        try await Task.sleep(for: .milliseconds(500))
        camera.send(sample(0))
        #expect(await monitorLog.wait { $0.samples.contains { $0.sequence == 0 } })
        #expect(!monitorLog.cameraLeft)

        // New connections are accepted by the fresh listener.
        let other = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        other.stop()
    }

    /// Far more than the network queue may hold: frames are dropped, but only in a way
    /// that leaves every received frame decodable.
    @Test func floodingDropsWholeRunsUntilAKeyframe() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: cameraLog)
        defer { camera.stop() }

        for sequence in 0..<600 {
            camera.send(sample(UInt64(sequence), size: 100_000))
            if sequence % 30 == 29 {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let stats = camera.statistics
        #expect(stats.droppedFrames > 0)
        #expect(stats.sentFrames + stats.droppedFrames == 600)

        #expect(await monitorLog.wait { $0.samples.count == stats.sentFrames })
        let samples = monitorLog.samples
        #expect(samples.first?.isKeyframe == true)
        for (previous, next) in zip(samples, samples.dropFirst()) where next.sequence != previous.sequence + 1 {
            #expect(next.isKeyframe, "gap \(previous.sequence) -> \(next.sequence) not at a keyframe")
        }
    }

    @Test func monitorNoticesWhenTheCameraLeaves() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let camera = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        camera.stop()
        #expect(await monitorLog.wait { $0.cameraLeft })
    }

    // MARK: Several cameras

    func lastBitRate(_ log: EventLog<CameraLink.Event>) -> Int? {
        log.all.compactMap { if case .bitRate(let rate) = $0 { rate } else { nil } }.last
    }

    func samples(from cameraID: String, in log: EventLog<MonitorReceiver.Event>) -> [EncodedSample] {
        log.all.compactMap { if case .sample(let id, let sample, _) = $0, id == cameraID { sample } else { nil } }
    }

    @Test func fourCamerasStreamAtOnceAndShareTheBitRate() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }

        var cameras: [(CameraLink, EventLog<CameraLink.Event>)] = []
        for _ in 0..<MonitorReceiver.maximumCameras {
            let log = EventLog<CameraLink.Event>()
            cameras.append((try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: log), log))
        }
        defer { cameras.forEach { $0.0.stop() } }
        #expect(receiver.connectedCameraIDs.count == 4)
        for (_, log) in cameras {
            #expect(await log.wait { _ in self.lastBitRate(log) == 4_000_000 })
        }

        for (camera, _) in cameras {
            for sequence in 0..<30 { camera.send(sample(UInt64(sequence))) }
        }
        let ids = Array(receiver.connectedCameraIDs)
        for id in ids {
            #expect(await monitorLog.wait { _ in self.samples(from: id, in: monitorLog).count == 30 })
            #expect(samples(from: id, in: monitorLog).map(\.sequence) == Array(0..<30))
        }
    }

    @Test func fifthCameraIsTurnedAwayWithoutUsingTheCode() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        var cameras: [CameraLink] = []
        for _ in 0..<MonitorReceiver.maximumCameras {
            cameras.append(try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog()))
        }
        defer { cameras.forEach { $0.stop() } }

        let code = receiver.pairingCode
        let fifthLog = EventLog<CameraLink.Event>()
        let fifth = link(to: port, credential: .pairing(code), store: InMemoryPairingStore(), cameraID: "camera-5", log: fifthLog)
        fifth.start()
        defer { fifth.stop() }
        #expect(await fifthLog.wait { $0.contains { if case .monitorFull = $0 { true } else { false } } })
        #expect(await monitorLog.wait { $0.contains { if case .cameraRejectedFull = $0 { true } else { false } } })
        // Nobody was pushed off, nothing was paired, the code still works.
        #expect(receiver.connectedCameraIDs.count == 4)
        #expect(monitorStore.knownCameras().count == 4)
        #expect(receiver.pairingCode.key == code.key)
        // And the link does not keep knocking.
        try await Task.sleep(for: .seconds(2))
        #expect(fifthLog.all.filter { if case .connecting = $0 { true } else { false } }.count == 1)
    }

    @Test func oneCameraLeavingDoesNotDisturbTheOthers() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: InMemoryPairingStore())
        defer { receiver.stop() }
        let firstLog = EventLog<CameraLink.Event>()
        let secondLog = EventLog<CameraLink.Event>()
        let first = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: firstLog)
        let firstID = try #require(receiver.connectedCameraIDs.first)
        let second = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: secondLog)
        defer { second.stop() }
        let secondID = try #require(receiver.connectedCameraIDs.subtracting([firstID]).first)
        #expect(await secondLog.wait { _ in self.lastBitRate(secondLog) == 6_000_000 })

        first.stop()
        #expect(await monitorLog.wait { events in
            events.contains { if case .cameraDisconnected(let id, _) = $0 { id == firstID } else { false } }
        })
        #expect(!monitorLog.all.contains { if case .cameraDisconnected(let id, _) = $0 { id == secondID } else { false } })
        // The one left gets the whole connection and keeps streaming.
        #expect(await secondLog.wait { _ in self.lastBitRate(secondLog) == 8_000_000 })
        for sequence in 0..<10 { second.send(sample(UInt64(sequence))) }
        #expect(await monitorLog.wait { _ in self.samples(from: secondID, in: monitorLog).count == 10 })
    }

    @Test func reconnectingCameraKeepsItsOwnPlace() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let firstStore = InMemoryPairingStore()
        let first = try await pairedCamera(port: port, receiver: receiver, store: firstStore, log: EventLog())
        let second = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: EventLog())
        defer { second.stop() }
        let before = receiver.connectedCameraIDs
        let firstID = try #require(firstStore.knownMonitors().first?.cameraID)
        #expect(before.contains(firstID))

        // The same camera comes back with its key (e.g. a second link after an app restart).
        first.stop()
        let againLog = EventLog<CameraLink.Event>()
        let again = link(to: port, credential: .known(try #require(firstStore.knownMonitors().first)),
                         store: firstStore, log: againLog)
        again.start()
        defer { again.stop() }
        #expect(await againLog.wait { $0.connectedCount() == 1 })
        #expect(await monitorLog.wait { _ in receiver.connectedCameraIDs == before })
    }

    func dismissal(_ log: EventLog<CameraLink.Event>) -> Bool? {
        log.all.compactMap { if case .dismissed(let forgotten) = $0 { forgotten } else { nil } }.last
    }

    @Test func disconnectedCameraStaysAwayButPairedAndTheOthersGoOn() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let firstStore = InMemoryPairingStore()
        let firstLog = EventLog<CameraLink.Event>()
        let secondLog = EventLog<CameraLink.Event>()
        let first = try await pairedCamera(port: port, receiver: receiver, store: firstStore, log: firstLog)
        defer { first.stop() }
        let firstID = try #require(firstStore.knownMonitors().first?.cameraID)
        let second = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: secondLog)
        defer { second.stop() }
        let secondID = try #require(receiver.connectedCameraIDs.subtracting([firstID]).first)

        receiver.disconnect(cameraID: firstID)
        #expect(await firstLog.wait { _ in self.dismissal(firstLog) == false })
        #expect(receiver.connectedCameraIDs == [secondID])
        #expect(await secondLog.wait { _ in self.lastBitRate(secondLog) == 8_000_000 })
        // It does not knock again on its own, and both sides keep the key.
        try await Task.sleep(for: .seconds(2))
        #expect(firstLog.all.filter { if case .connecting = $0 { true } else { false } }.count == 1)
        #expect(receiver.connectedCameraIDs == [secondID])
        #expect(monitorStore.knownCameras().count == 2)
        let known = try #require(firstStore.knownMonitors().first)

        // Started again on the camera, it comes back without the code.
        let againLog = EventLog<CameraLink.Event>()
        let again = link(to: port, credential: .known(known), store: firstStore, log: againLog)
        again.start()
        defer { again.stop() }
        #expect(await againLog.wait { $0.connectedCount() == 1 })
        #expect(await monitorLog.wait { _ in receiver.connectedCameraIDs == [firstID, secondID] })
    }

    @Test func pausedCameraDisconnectedWhileAwayStopsWhenItComesBack() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let cameraStore = InMemoryPairingStore()
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = try await pairedCamera(port: port, receiver: receiver, store: cameraStore, log: cameraLog)
        defer { camera.stop() }
        let cameraID = try #require(cameraStore.knownMonitors().first?.cameraID)

        // Locked: the place is taken off at the monitor while the iPhone is away.
        camera.pause()
        #expect(await monitorLog.wait { $0.cameraLeft })
        receiver.disconnect(cameraID: cameraID)

        // Unlocked: told it was disconnected, and it stays away, still paired.
        camera.resume()
        #expect(await cameraLog.wait { _ in self.dismissal(cameraLog) == false })
        try await Task.sleep(for: .seconds(2))
        #expect(cameraLog.connectedCount() == 1)
        #expect(receiver.connectedCameraIDs.isEmpty)
        #expect(monitorStore.knownCameras().map(\.cameraID) == [cameraID])
        let known = try #require(cameraStore.knownMonitors().first)

        // Connected again on the camera: back without the code.
        let againLog = EventLog<CameraLink.Event>()
        let again = link(to: port, credential: .known(known), store: cameraStore, log: againLog)
        again.start()
        defer { again.stop() }
        #expect(await againLog.wait { $0.connectedCount() == 1 })
        #expect(await monitorLog.wait { _ in receiver.connectedCameraIDs == [cameraID] })
    }

    @Test func forgettingOneCameraLeavesTheOthersPaired() async throws {
        let monitorStore = InMemoryPairingStore()
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog, store: monitorStore)
        defer { receiver.stop() }
        let firstStore = InMemoryPairingStore()
        let firstLog = EventLog<CameraLink.Event>()
        let first = try await pairedCamera(port: port, receiver: receiver, store: firstStore, log: firstLog)
        defer { first.stop() }
        let known = try #require(firstStore.knownMonitors().first)
        let secondLog = EventLog<CameraLink.Event>()
        let second = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: secondLog)
        defer { second.stop() }

        receiver.forgetCamera(known.cameraID)
        #expect(await firstLog.wait { _ in self.dismissal(firstLog) == true })
        #expect(firstStore.knownMonitors().isEmpty)
        #expect(monitorStore.knownCameras().map(\.cameraID) == receiver.connectedCameraIDs.sorted())
        #expect(receiver.connectedCameraIDs.count == 1)
        #expect(!receiver.connectedCameraIDs.contains(known.cameraID))

        // Its old key no longer opens the monitor.
        let againLog = EventLog<CameraLink.Event>()
        let again = link(to: port, credential: .known(known), store: InMemoryPairingStore(), log: againLog)
        again.start()
        defer { again.stop() }
        #expect(await againLog.wait { $0.wasRejected })
        // The other camera never noticed.
        #expect(secondLog.all.filter { if case .disconnected = $0 { true } else { false } }.isEmpty)
    }

    @Test func camerasOnTheMonitorTakePlacesAndShareTheBitRate() async throws {
        let monitorStore = InMemoryPairingStore()
        let (receiver, port) = try await startMonitor(log: EventLog(), store: monitorStore)
        defer { receiver.stop() }
        receiver.setLocalCameraCount(3)
        let firstLog = EventLog<CameraLink.Event>()
        let first = try await pairedCamera(port: port, receiver: receiver, store: InMemoryPairingStore(), log: firstLog)
        defer { first.stop() }
        #expect(await firstLog.wait { _ in self.lastBitRate(firstLog) == 4_000_000 })

        // Three local places and one camera: the monitor is full.
        let secondLog = EventLog<CameraLink.Event>()
        let second = link(to: port, credential: .pairing(receiver.pairingCode), store: InMemoryPairingStore(),
                          cameraID: "camera-2", log: secondLog)
        second.start()
        defer { second.stop() }
        #expect(await secondLog.wait { $0.contains { if case .monitorFull = $0 { true } else { false } } })
        #expect(monitorStore.knownCameras().count == 1)

        // Fewer local cameras: more bit rate for the one that streams.
        receiver.setLocalCameraCount(0)
        #expect(await firstLog.wait { _ in self.lastBitRate(firstLog) == 8_000_000 })
    }

}

/// Over Bonjour a rejected key does not fail the connection, it hangs in `preparing`.
/// These run against a real Bonjour advertisement on this Mac.
@Suite("Bonjour", .serialized)
struct BonjourTests {
    func advertisedMonitor(store: some PairingStore, log: EventLog<MonitorReceiver.Event>) async throws -> (MonitorReceiver, DiscoveredMonitor, MonitorBrowser) {
        let monitorID = "bonjour-\(UUID().uuidString.prefix(8))"
        let receiver = MonitorReceiver(name: "Rewynd Test \(monitorID)", monitorID: monitorID, color: "#3366FF", store: store) { log.append($0) }
        try receiver.start()
        let browserLog = EventLog<MonitorBrowser.Event>()
        let browser = MonitorBrowser()
        browser.start { browserLog.append($0) }
        var found: DiscoveredMonitor?
        _ = await browserLog.wait { events in
            for case .monitors(let list) in events {
                if let monitor = list.first(where: { $0.monitorID == monitorID }) { found = monitor; return true }
            }
            return false
        }
        return (receiver, try #require(found), browser)
    }

    @Test func pairsAndStreamsOverBonjour() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let (receiver, monitor, browser) = try await advertisedMonitor(store: InMemoryPairingStore(), log: monitorLog)
        defer { receiver.stop(); browser.stop() }
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = CameraLink(monitor: monitor, credential: .pairing(receiver.pairingCode), cameraID: "c1",
                                deviceName: "Cam", store: InMemoryPairingStore()) { cameraLog.append($0) }
        camera.start()
        defer { camera.stop() }
        #expect(await cameraLog.wait { $0.connectedCount() == 1 })
    }

    @Test func staleCodeIsRejectedAfterTheHandshakeTimeout() async throws {
        let (receiver, monitor, browser) = try await advertisedMonitor(store: InMemoryPairingStore(), log: EventLog())
        defer { receiver.stop(); browser.stop() }
        let stale = PairingCode(monitorID: monitor.monitorID!, monitorName: "x", key: PairingKeys.random())
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = CameraLink(monitor: monitor, credential: .pairing(stale), cameraID: "c2", deviceName: "Cam",
                                store: InMemoryPairingStore(), handshakeTimeout: .seconds(1)) { cameraLog.append($0) }
        camera.start()
        defer { camera.stop() }
        #expect(await cameraLog.wait(timeout: .seconds(5)) { $0.wasRejected })
        #expect(cameraLog.connectedCount() == 0)
    }

    @Test func forgottenCameraIsReportedButKeepsItsKey() async throws {
        let (receiver, monitor, browser) = try await advertisedMonitor(store: InMemoryPairingStore(), log: EventLog())
        defer { receiver.stop(); browser.stop() }
        let cameraStore = InMemoryPairingStore()
        let known = KnownMonitor(monitorID: monitor.monitorID!, name: monitor.name, cameraID: "c3", key: PairingKeys.random())
        cameraStore.save(known)
        let cameraLog = EventLog<CameraLink.Event>()
        let camera = CameraLink(monitor: monitor, credential: .known(known), cameraID: "c3", deviceName: "Cam",
                                store: cameraStore, handshakeTimeout: .seconds(1)) { cameraLog.append($0) }
        camera.start()
        defer { camera.stop() }
        #expect(await cameraLog.wait(timeout: .seconds(15)) { $0.contains { if case .notAnswering = $0 { true } else { false } } })
        #expect(cameraLog.connectedCount() == 0)
        // A timeout is no proof of rejection: the key stays.
        #expect(cameraStore.knownMonitors() == [known])
    }

    @Test func advertisesNameAndColourAndRenames() async throws {
        let (receiver, monitor, browser) = try await advertisedMonitor(store: InMemoryPairingStore(), log: EventLog())
        defer { receiver.stop(); browser.stop() }
        #expect(monitor.color == "#3366FF")

        let browserLog = EventLog<MonitorBrowser.Event>()
        let second = MonitorBrowser()
        second.start { browserLog.append($0) }
        defer { second.stop() }
        receiver.rename(to: "Halle links \(monitor.monitorID!.suffix(4))", color: "#FF8800")
        #expect(await browserLog.wait { events in
            for case .monitors(let list) in events {
                if list.contains(where: { $0.monitorID == monitor.monitorID && $0.name.hasPrefix("Halle links") && $0.color == "#FF8800" }) {
                    return true
                }
            }
            return false
        })
        #expect(receiver.pairingCode.monitorName.hasPrefix("Halle links"))
    }

    /// A browser that already sees the monitor must also pick up a new colour under the same name.
    @Test func runningBrowserSeesColourChange() async throws {
        let (receiver, monitor, browser) = try await advertisedMonitor(store: InMemoryPairingStore(), log: EventLog())
        defer { receiver.stop(); browser.stop() }

        let browserLog = EventLog<MonitorBrowser.Event>()
        let watcher = MonitorBrowser()
        watcher.start { browserLog.append($0) }
        defer { watcher.stop() }
        func sees(_ color: String) async -> Bool {
            await browserLog.wait { events in
                guard case .monitors(let list) = events.last(where: { if case .monitors = $0 { true } else { false } }) else { return false }
                return list.contains { $0.monitorID == monitor.monitorID && $0.color == color }
            }
        }
        #expect(await sees("#3366FF"))
        receiver.rename(to: monitor.name, color: "#FF8800")
        #expect(await sees("#FF8800"))
    }
}
