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

@Suite("Loopback", .serialized)
struct LoopbackTests {
    static let format = WireProtocolTests.format

    func sample(_ sequence: UInt64, size: Int = 5_000) -> EncodedSample {
        EncodedSample(sequence: sequence, presentationTime: Int64(sequence) * 33_333_333, isKeyframe: sequence % 30 == 0,
                      rotation: 90, format: Self.format, data: Data(repeating: UInt8(sequence % 256), count: size + Int(sequence)))
    }

    func startMonitor(log: EventLog<MonitorReceiver.Event>, port: NWEndpoint.Port = .any) async throws -> (MonitorReceiver, UInt16) {
        let receiver = MonitorReceiver(serviceName: nil, port: port) { log.append($0) }
        try receiver.start()
        var port: UInt16 = 0
        let ready = await log.wait { events in
            for case .listening(let p) in events { port = p; return true }
            return false
        }
        try #require(ready && port != 0)
        return (receiver, port)
    }

    func link(to port: UInt16, log: EventLog<CameraLink.Event>) -> CameraLink {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        return CameraLink(monitor: DiscoveredMonitor(name: "test", endpoint: endpoint), deviceName: "Test Camera") { log.append($0) }
    }

    @Test func streamsFramesFromCameraToMonitor() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog)
        defer { receiver.stop() }

        let camera = link(to: port, log: cameraLog)
        camera.start()
        defer { camera.stop() }

        let connected = await cameraLog.wait { $0.contains { if case .connected = $0 { true } else { false } } }
        try #require(connected)
        #expect(await monitorLog.wait { $0.contains { if case .cameraConnected(let name) = $0 { name == "Test Camera" } else { false } } })

        for sequence in 0..<90 {
            camera.send(sample(UInt64(sequence)))
        }
        camera.send(status: .interrupted)

        func received(_ events: [MonitorReceiver.Event]) -> [EncodedSample] {
            events.compactMap { if case .sample(let sample, _) = $0 { sample } else { nil } }
        }
        #expect(await monitorLog.wait { received($0).count == 90 })
        let samples = received(monitorLog.all)
        #expect(samples.map(\.sequence) == Array(0..<90))
        #expect(samples.allSatisfy { $0.format == Self.format && $0.rotation == 90 })
        #expect(samples[45].data == sample(45).data)
        #expect(await monitorLog.wait { $0.contains { if case .cameraStatus(.interrupted) = $0 { true } else { false } } })
        #expect(camera.statistics.sentFrames == 90)
    }

    /// Far more than the network queue may hold: frames are dropped, but only in a way
    /// that leaves every received frame decodable.
    @Test func floodingDropsWholeRunsUntilAKeyframe() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog)
        defer { receiver.stop() }
        let camera = link(to: port, log: cameraLog)
        camera.start()
        defer { camera.stop() }
        try #require(await cameraLog.wait { $0.contains { if case .connected = $0 { true } else { false } } })

        for sequence in 0..<600 {
            camera.send(sample(UInt64(sequence), size: 100_000))
            if sequence % 30 == 29 {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let stats = camera.statistics
        #expect(stats.droppedFrames > 0)
        #expect(stats.sentFrames + stats.droppedFrames == 600)

        func received(_ events: [MonitorReceiver.Event]) -> [EncodedSample] {
            events.compactMap { if case .sample(let sample, _) = $0 { sample } else { nil } }
        }
        #expect(await monitorLog.wait { received($0).count == stats.sentFrames })
        let samples = received(monitorLog.all)
        #expect(samples.first?.isKeyframe == true)
        for (previous, next) in zip(samples, samples.dropFirst()) where next.sequence != previous.sequence + 1 {
            #expect(next.isKeyframe, "gap \(previous.sequence) -> \(next.sequence) not at a keyframe")
        }
        #expect(cameraLog.all.contains { if case .keyframeNeeded = $0 { true } else { false } })
    }

    @Test func monitorNoticesWhenTheCameraLeaves() async throws {
        let monitorLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (receiver, port) = try await startMonitor(log: monitorLog)
        defer { receiver.stop() }

        let camera = link(to: port, log: cameraLog)
        camera.start()
        try #require(await monitorLog.wait { $0.contains { if case .cameraConnected = $0 { true } else { false } } })
        camera.stop()
        #expect(await monitorLog.wait { $0.contains { if case .cameraDisconnected = $0 { true } else { false } } })
    }

    @Test func cameraReconnectsWhenTheMonitorComesBack() async throws {
        let firstLog = EventLog<MonitorReceiver.Event>()
        let cameraLog = EventLog<CameraLink.Event>()
        let (first, port) = try await startMonitor(log: firstLog)

        let camera = link(to: port, log: cameraLog)
        camera.start()
        defer { camera.stop() }
        try #require(await cameraLog.wait { $0.contains { if case .connected = $0 { true } else { false } } })

        first.stop()
        #expect(await cameraLog.wait { $0.contains { if case .disconnected = $0 { true } else { false } } })

        let secondLog = EventLog<MonitorReceiver.Event>()
        let (second, _) = try await startMonitor(log: secondLog, port: NWEndpoint.Port(rawValue: port)!)
        defer { second.stop() }
        #expect(await secondLog.wait(timeout: .seconds(15)) { $0.contains { if case .cameraConnected = $0 { true } else { false } } })
        #expect(await cameraLog.wait { events in
            events.filter { if case .connected = $0 { true } else { false } }.count == 2
        })
    }
}
