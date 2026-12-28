import Foundation
import Media
import Testing
@testable import Buffer

@Suite("PlaybackCursor")
struct PlaybackCursorTests {
    @Test func reportsNoSignalWhenEmpty() {
        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        let step = cursor.advance(in: RingBuffer(), now: .zero + .seconds(5))
        #expect(step.status == .noSignal)
        #expect(step.frames.isEmpty)
    }

    @Test func reportsFillingUntilTheDelayIsReached() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        let start = Timestamp(nanoseconds: 1_000_000_000)
        feed(&buffer, &generator, frames: 30 * 10, start: start)

        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        let step = cursor.advance(in: buffer, now: start + .seconds(10))
        #expect(step.status == .filling(remaining: .seconds(10)))
        #expect(step.frames.isEmpty)
    }

    @Test func firstStepSeeksFromTheKeyframe() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 25)

        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        // 20 s behind 25.5 s is 5.5 s: frame 165, its keyframe is 150.
        let step = cursor.advance(in: buffer, now: .zero + .milliseconds(25_500))
        #expect(step.flush)
        #expect(step.frames.map(\.index) == Array(150...165))
        #expect(step.frames.filter(\.display).map(\.index) == [165])
        #expect(step.frames.first?.frame.isKeyframe == true)
        if case .playing(let lag) = step.status {
            #expect(lag > Duration.seconds(19))
            #expect(lag < Duration.seconds(21))
        } else {
            Issue.record("Expected playing, got \(step.status)")
        }
    }

    @Test func laterStepsContinueWithoutFlush() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 25)

        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        _ = cursor.advance(in: buffer, now: .zero + .milliseconds(25_500))
        let step = cursor.advance(in: buffer, now: .zero + .milliseconds(25_500) + .frames(2))
        #expect(!step.flush)
        #expect(step.frames.map(\.index) == [166, 167])
        let allDisplayed = step.frames.allSatisfy(\.display)
        #expect(allDisplayed)

        let idle = cursor.advance(in: buffer, now: .zero + .milliseconds(25_500) + .frames(2) + .milliseconds(5))
        #expect(idle.frames.isEmpty)
        #expect(!idle.flush)
    }

    @Test func liveShowsTheNewestFrame() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        let last = feed(&buffer, &generator, frames: 100)

        var cursor = PlaybackCursor(mode: .live)
        let step = cursor.advance(in: buffer, now: last + .milliseconds(10))
        #expect(step.flush)
        #expect(step.frames.map(\.index) == Array(90...99))
        #expect(step.frames.last?.display == true)
        #expect(step.status == .playing(lag: .milliseconds(10)))
    }

    @Test func switchingModesSeeks() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        let last = feed(&buffer, &generator, frames: 30 * 30)
        let now = last + .milliseconds(1)

        var cursor = PlaybackCursor(mode: .live)
        _ = cursor.advance(in: buffer, now: now)

        cursor.mode = .delayed(.seconds(20))
        let back = cursor.advance(in: buffer, now: now)
        #expect(back.flush)
        #expect(back.frames.last?.index == 299)

        cursor.mode = .live
        let forward = cursor.advance(in: buffer, now: now)
        #expect(forward.flush)
        #expect(forward.frames.last?.index == 899)
        #expect(forward.frames.first?.index == 870)
    }

    @Test func largeJumpsSeekInsteadOfCatchingUp() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 40)

        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        _ = cursor.advance(in: buffer, now: .zero + .seconds(25))
        // The display was blocked for 3 seconds.
        let step = cursor.advance(in: buffer, now: .zero + .seconds(28))
        #expect(step.flush)
        #expect(step.frames.first?.frame.isKeyframe == true)
        #expect(step.frames.last?.index == 240)
    }

    @Test func reportsAStallWhereTheCameraWasAway() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 10)
        // Camera gone for 5 s, then back with a new session.
        buffer.markDiscontinuity()
        var resumed = StreamGenerator()
        feed(&buffer, &resumed, frames: 30 * 20, start: .zero + .seconds(15))

        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        let before = cursor.advance(in: buffer, now: .zero + .seconds(29))
        if case .playing = before.status {} else { Issue.record("Expected playing, got \(before.status)") }

        let during = cursor.advance(in: buffer, now: .zero + .seconds(32))
        if case .stalled = during.status {} else { Issue.record("Expected stalled, got \(during.status)") }
        // It catches up to the last frame before the gap and stays there.
        #expect(during.frames.last?.index == 299)
        #expect(cursor.advance(in: buffer, now: .zero + .seconds(33)).frames.isEmpty)

        let after = cursor.advance(in: buffer, now: .zero + .seconds(35) + .milliseconds(100))
        if case .playing = after.status {} else { Issue.record("Expected playing, got \(after.status)") }
        #expect(after.frames.first?.frame.isKeyframe == true)
    }

    @Test func seeksWhenItsFrameWasEvicted() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 30)

        var cursor = PlaybackCursor(mode: .delayed(.seconds(25)))
        _ = cursor.advance(in: buffer, now: .zero + .seconds(30))
        buffer.setLimits(.init(maxBytes: .max, maxDuration: .seconds(10)))
        cursor.mode = .delayed(.seconds(5))
        let step = cursor.advance(in: buffer, now: .zero + .seconds(30))
        #expect(step.flush)
        #expect(step.frames.last?.index == 750)
    }

    /// 30 minutes at 30 fps, display ticking at 60 Hz with a 20 s delay:
    /// every frame is shown exactly once, in order, and only the very first step flushes.
    @Test func thirtyMinutesShowEveryFrameOnce() {
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        var buffer = RingBuffer()
        var cursor = PlaybackCursor(mode: .delayed(.seconds(20)))
        let tick: Duration = .nanoseconds(16_666_667)
        let totalFrames = 30 * 60 * 30
        var now = Timestamp.zero
        var shown: [UInt64] = []
        shown.reserveCapacity(totalFrames)
        var flushes = 0

        while Int(generator.sequence) < totalFrames || now < Timestamp.zero + .seconds(1800 + 21) {
            while Int(generator.sequence) < totalFrames && Timestamp(nanoseconds: generator.presentationTime) <= now {
                buffer.append(generator.next(), arrival: now)
            }
            let step = cursor.advance(in: buffer, now: now)
            if step.flush { flushes += 1 }
            shown += step.frames.filter(\.display).map(\.frame.sample.sequence)
            now = now + tick
        }

        #expect(flushes == 1)
        #expect(shown.first == 0)
        #expect(shown.count == totalFrames)
        #expect(shown == Array(0..<UInt64(totalFrames)))
    }
}
