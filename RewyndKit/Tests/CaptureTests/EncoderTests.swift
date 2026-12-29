import CoreMedia
import Foundation
import Media
import Synchronization
import Testing
@testable import Capture

@Suite("HEVC encoder", .serialized)
struct EncoderTests {
    /// Runs `frames` synthetic frames through a real VideoToolbox encoder.
    func encode(frames: Int, settings: HEVCEncoder.Settings = .init(), forceKeyframeAt: Int? = nil) -> [EncodedSample] {
        let source = SyntheticVideoSource()
        let samples = Mutex<[EncodedSample]>([])
        let encoder = HEVCEncoder(settings: settings) { sample in
            samples.withLock { $0.append(sample) }
        }
        for index in 0..<frames {
            if index == forceKeyframeAt { encoder.requestKeyframe() }
            let time = CMTime(value: CMTimeValue(index), timescale: 30)
            guard let frame = source.makeFrame(index: index, presentationTime: time,
                                               date: Date(timeIntervalSince1970: Double(index) / 30)) else {
                Issue.record("Synthetic source produced no frame")
                return []
            }
            encoder.encode(frame)
        }
        encoder.flush()
        encoder.invalidate()
        return samples.withLock { $0 }
    }

    /// Stopping a camera while frames are still being encoded must not hang.
    @Test func invalidateWhileFramesAreInFlightReturns() async throws {
        let source = SyntheticVideoSource()
        let encoder = HEVCEncoder(settings: .init()) { _ in }
        for index in 0..<30 {
            let time = CMTime(value: CMTimeValue(index), timescale: 30)
            if let frame = source.makeFrame(index: index, presentationTime: time) { encoder.encode(frame) }
        }
        let done = Atomic(false)
        Thread { encoder.invalidate(); done.store(true, ordering: .relaxed) }.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while !done.load(ordering: .relaxed), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let finished = done.load(ordering: .relaxed)
        #expect(finished)
    }

    @Test func producesAStreamTheMonitorCanUse() throws {
        let samples = encode(frames: 90)
        try #require(samples.count == 90)

        #expect(samples.map(\.sequence) == Array(0..<90))
        #expect(samples[0].isKeyframe)
        let format = samples[0].format
        #expect(format.codec == StreamFormat.hevc)
        #expect(format.width == 1920 && format.height == 1080)
        #expect(format.parameterSets.count == 3)
        #expect(format.nalLengthSize == 4)
        #expect(samples.allSatisfy { $0.format.id == format.id })
        #expect(samples.allSatisfy { !$0.data.isEmpty })
    }

    @Test func noFrameReordering() {
        let samples = encode(frames: 60)
        let times = samples.map(\.presentationTime)
        #expect(times == times.sorted())
        #expect(Set(times).count == times.count)
    }

    @Test func aboutOneKeyframePerSecond() {
        let samples = encode(frames: 150)
        let keyframes = samples.enumerated().filter { $0.element.isKeyframe }.map(\.offset)
        #expect(keyframes.first == 0)
        // At most 30 frames apart.
        for (a, b) in zip(keyframes, keyframes.dropFirst()) {
            #expect(b - a <= 30, "keyframes \(keyframes)")
        }
        #expect(keyframes.count >= 5)
    }

    @Test func honoursKeyframeRequests() {
        let samples = encode(frames: 30, forceKeyframeAt: 17)
        #expect(samples.count == 30)
        #expect(samples.count > 17 && samples[17].isKeyframe)
    }

    @Test func bitrateIsInTheRightBallpark() {
        let samples = encode(frames: 150)
        let bits = samples.reduce(0) { $0 + $1.data.count } * 8
        let megabitsPerSecond = Double(bits) / 5 / 1_000_000
        // A mostly static test picture needs far less than 8 Mbit/s; it must never be far above.
        #expect(megabitsPerSecond < 16, "\(megabitsPerSecond) Mbit/s")
    }
}
