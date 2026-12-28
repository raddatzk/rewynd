import Foundation
import Media
import Testing
@testable import Buffer

@Suite("RingBuffer")
struct RingBufferTests {
    @Test func dropsFramesUntilTheFirstKeyframe() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        _ = generator.next() // keyframe lost
        #expect(buffer.append(generator.next(), arrival: .zero) == .droppedAwaitingKeyframe)
        #expect(buffer.isEmpty)

        generator.skip(28)
        #expect(buffer.append(generator.next(), arrival: .zero) == .stored(index: 0))
        #expect(buffer.first?.isKeyframe == true)
    }

    @Test func storesFramesWithStableIndices() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 90)
        #expect(buffer.count == 90)
        #expect(buffer.firstIndex == 0)
        #expect(buffer.endIndex == 90)
        #expect(buffer[45].sample.sequence == 45)
        #expect(buffer.byteCount == 3 * 120_000 + 87 * 30_000)
    }

    @Test func evictsWholeGroupsWhenTooLong() {
        var buffer = RingBuffer(limits: .init(maxBytes: .max, maxDuration: .seconds(10)))
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 30)

        #expect(buffer.span <= .seconds(10))
        #expect(buffer.span > .seconds(9))
        #expect(buffer.first?.isKeyframe == true)
        #expect(buffer.firstIndex % 30 == 0)
        #expect(buffer.endIndex == 900)
        // The frame with index 600 is still the frame with sequence 600.
        #expect(buffer[600].sample.sequence == 600)
    }

    @Test func evictsWholeGroupsWhenTooBig() {
        let groupBytes = 120_000 + 29 * 30_000
        var buffer = RingBuffer(limits: .init(maxBytes: 3 * groupBytes + 10, maxDuration: .seconds(600)))
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 300)

        #expect(buffer.byteCount <= 3 * groupBytes + 10)
        #expect(buffer.count == 90)
        #expect(buffer.first?.isKeyframe == true)
        #expect(buffer.statistics.evictedFrames == 210)
    }

    @Test func keepsTheNewestGroupEvenIfItAloneIsTooBig() {
        var buffer = RingBuffer(limits: .init(maxBytes: 1, maxDuration: .seconds(600)))
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 45)
        #expect(buffer.count == 15)
        #expect(buffer.first?.sample.sequence == 30)
    }

    @Test func memoryStaysBoundedForAnHour() {
        // 8 Mbit/s at 30 fps: about 33 kB per frame.
        var generator = StreamGenerator(keyframeBytes: 100_000, frameBytes: 31_000)
        var buffer = RingBuffer()
        var peakBytes = 0
        var peakSlots = 0
        for minute in 1...60 {
            feed(&buffer, &generator, frames: 30 * 60)
            peakBytes = max(peakBytes, buffer.byteCount)
            peakSlots = max(peakSlots, buffer.allocatedSlots)
            if minute >= 3 {
                #expect(buffer.span <= .seconds(180))
                #expect(buffer.span > .seconds(178))
            }
        }
        #expect(peakBytes <= RingBuffer.Limits.standard.maxBytes)
        // 3 minutes of frames plus compaction slack, not an hour of them.
        #expect(peakSlots <= 2 * 180 * 30 + 1024)
        #expect(buffer.first?.isKeyframe == true)
    }

    @Test func gapDropsFramesUntilNextKeyframe() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 40)
        generator.skip(5)
        // Frames 45 to 59 follow a gap and cannot be decoded.
        for _ in 45..<60 {
            #expect(buffer.append(generator.next(), arrival: .zero) == .droppedAwaitingKeyframe)
        }
        #expect(buffer.append(generator.next(), arrival: .seconds(2)) == .stored(index: 40))
        #expect(buffer[40].sample.sequence == 60)
        #expect(buffer.statistics.droppedFrames == 15)
    }

    @Test func restartedSequenceIsADiscontinuity() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 40)

        var restarted = StreamGenerator()
        _ = restarted.next()
        // Sequence 1 after 39: not a keyframe, must wait.
        #expect(buffer.append(restarted.next(), arrival: .seconds(5)) == .droppedAwaitingKeyframe)
        restarted.skip(28)
        #expect(buffer.append(restarted.next(), arrival: .seconds(6)) == .stored(index: 40))
    }

    @Test func formatChangeNeedsAKeyframe() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 10)
        generator.format.id = 2
        #expect(buffer.append(generator.next(), arrival: .seconds(1)) == .droppedAwaitingKeyframe)
        #expect(buffer.append(generator.next(forceKeyframe: true), arrival: .seconds(1)) == .stored(index: 10))
    }

    @Test func findsFramesByPlayoutTime() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        let start = Timestamp(nanoseconds: 1_000_000_000)
        feed(&buffer, &generator, frames: 90, start: start)

        #expect(buffer.index(playingAtOrBefore: start - .milliseconds(1)) == nil)
        #expect(buffer.index(playingAtOrBefore: start) == 0)
        #expect(buffer.index(playingAtOrBefore: start + .frames(10)) == 10)
        #expect(buffer.index(playingAtOrBefore: start + .frames(10) + .milliseconds(5)) == 10)
        #expect(buffer.index(playingAtOrBefore: start + .seconds(100)) == 89)
    }

    @Test func findsTheKeyframeBeforeAFrame() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 90)
        #expect(buffer.keyframeIndex(atOrBefore: 0) == 0)
        #expect(buffer.keyframeIndex(atOrBefore: 29) == 0)
        #expect(buffer.keyframeIndex(atOrBefore: 30) == 30)
        #expect(buffer.keyframeIndex(atOrBefore: 75) == 60)
    }

    @Test func shrinkingLimitsEvictsImmediately() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 30 * 60)
        buffer.setLimits(.init(maxBytes: .max, maxDuration: .seconds(20)))
        #expect(buffer.span <= .seconds(20))
        #expect(buffer.first?.isKeyframe == true)
    }

    @Test func removeAllKeepsIndicesGrowing() {
        var buffer = RingBuffer()
        var generator = StreamGenerator()
        feed(&buffer, &generator, frames: 40)
        buffer.removeAll()
        #expect(buffer.isEmpty)
        #expect(buffer.byteCount == 0)
        #expect(buffer.firstIndex == 40)
        generator.skip(20)
        #expect(buffer.append(generator.next(), arrival: .seconds(3)) == .stored(index: 40))
    }

    @Test func memoryWarningKeepsTheLongestDelay() {
        let limits = RingBuffer.Limits.standard
        var stats = RingBuffer.Statistics()
        stats.byteCount = 180_000_000
        stats.span = .seconds(180) // 1 MB/s, i.e. 8 Mbit/s
        let once = limits.reducedForMemoryWarning(statistics: stats, minimumDuration: .seconds(135))
        let twice = once.reducedForMemoryWarning(statistics: stats, minimumDuration: .seconds(135))
        let often = (0..<10).reduce(limits) { current, _ in
            current.reducedForMemoryWarning(statistics: stats, minimumDuration: .seconds(135))
        }
        for reduced in [once, twice, often] {
            #expect(reduced.maxDuration >= .seconds(135))
            // Room for 135 s at the measured rate.
            #expect(reduced.maxBytes >= 135 * 1_000_000)
        }
        #expect(once.maxBytes < limits.maxBytes)
    }

    @Test func memoryWarningUsesAHigherMeasuredRate() {
        var stats = RingBuffer.Statistics()
        stats.byteCount = 120 * 2_000_000 // 16 Mbit/s for 120 s
        stats.span = .seconds(120)
        let reduced = RingBuffer.Limits(maxBytes: 512 * 1024 * 1024, maxDuration: .seconds(180))
            .reducedForMemoryWarning(statistics: stats, minimumDuration: .seconds(135))
        #expect(reduced.maxBytes >= 135 * 2_000_000)
    }
}
