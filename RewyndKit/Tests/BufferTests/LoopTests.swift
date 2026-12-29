import Foundation
import Media
import Testing
@testable import Buffer

@Suite("Loop")
struct LoopTests {
    /// 60 s of stream, arrival = presentation time.
    func filledBuffer(seconds: Int = 60) -> (RingBuffer, StreamGenerator, Timestamp) {
        var buffer = RingBuffer()
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        let last = feed(&buffer, &generator, frames: 30 * seconds)
        return (buffer, generator, last)
    }

    @Test func clipHoldsTheLastSecondsFromAKeyframe() throws {
        let (buffer, _, last) = filledBuffer()
        let clip = try #require(LoopClip(buffer: buffer, length: .seconds(20)))
        #expect(clip.frames.first?.isKeyframe == true)
        #expect(clip.frames.last?.sample.sequence == 1799)
        #expect(clip.duration <= .seconds(20) && clip.duration > .milliseconds(19_990))
        #expect(clip.origin == buffer[1199].playoutTime)
        _ = last
        // 20 s from frame 1199 on: decoding starts at the keyframe 1170.
        #expect(clip.frames.first?.sample.sequence == 1170)
        #expect(clip.frames[clip.firstShownIndex].sample.sequence == 1199)
    }

    @Test func clipIsLimitedToWhatTheBufferHas() throws {
        let (buffer, _, _) = filledBuffer(seconds: 10)
        let clip = try #require(LoopClip(buffer: buffer, length: .seconds(60)))
        #expect(clip.frames.count == 300)
        #expect(clip.duration < .seconds(10))
    }

    @Test func emptyBufferHasNoLoop() {
        let store = StreamStore(mode: .live)
        #expect(!store.startLoop(window: .seconds(20)))
        #expect(store.loopState == nil)
    }

    @Test func nothingIsLostWhileLooping() throws {
        var (buffer, generator, last) = filledBuffer()
        let clip = try #require(LoopClip(buffer: buffer, length: .seconds(20)))
        let clipSequences = clip.frames.map(\.sample.sequence)

        // Five more minutes arrive while the loop is watched; the ring buffer evicts as usual.
        feed(&buffer, &generator, frames: 30 * 300, start: last + .frames(1) - .nanoseconds(generator.presentationTime))
        #expect(buffer.span <= .seconds(180))
        #expect(buffer.last?.sample.sequence == UInt64(1800 + 9000 - 1))
        #expect(buffer.statistics.droppedFrames == 0)
        // The clip still has every one of its frames.
        #expect(clip.frames.map(\.sample.sequence) == clipSequences)
    }

    @Test func playsEveryFrameAndWrapsAround() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(5))))
        let tick: Duration = .nanoseconds(16_666_667)
        var now = last
        var shown: [UInt64] = []
        var flushes = 0
        for _ in 0..<(60 * 12) { // 12 seconds: more than two rounds
            let step = player.advance(now: now)
            if step.flush { flushes += 1 }
            shown += step.frames.filter(\.display).map(\.frame.sample.sequence)
            now = now + tick
        }
        // 5 s before frame 1799 is frame 1649.
        let firstRound = Array(1649...1799).map(UInt64.init)
        #expect(Array(shown.prefix(firstRound.count)) == firstRound)
        #expect(shown.filter { $0 == 1649 }.count == 3)
        // One seek at the start and one per wrap.
        #expect(flushes == 3)
    }

    @Test func slowMotionShowsFewerFramesPerSecond() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(20))))
        player.rate = 0.25
        var now = last
        var shown = 0
        for _ in 0..<(60 * 4) { // 4 seconds real time = 1 second of video
            shown += player.advance(now: now).frames.filter(\.display).count
            now = now + .nanoseconds(16_666_667)
        }
        #expect(shown >= 29 && shown <= 31)
        #expect(player.state.position > .milliseconds(990) && player.state.position < .milliseconds(1010))
    }

    @Test func pauseFreezesThePicture() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(20))))
        _ = player.advance(now: last)
        _ = player.advance(now: last + .seconds(1))
        player.setPaused(true)
        let position = player.state.position
        let step = player.advance(now: last + .seconds(5))
        #expect(step.frames.isEmpty)
        #expect(player.state.position == position)
        player.setPaused(false)
        #expect(player.advance(now: last + .seconds(6)).frames.count == 30)
    }

    @Test func stepsSingleFramesBothWays() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(20))))
        _ = player.advance(now: last)
        _ = player.advance(now: last + .milliseconds(500)) // shows sequence 1214

        player.step(by: 1)
        let forward = player.advance(now: last + .seconds(2))
        #expect(player.state.isPaused)
        #expect(!forward.flush)
        #expect(forward.frames.map(\.frame.sample.sequence) == [1215])

        player.step(by: -1)
        let back = player.advance(now: last + .seconds(3))
        #expect(back.flush)
        #expect(back.frames.first?.frame.isKeyframe == true)
        #expect(back.frames.filter(\.display).map(\.frame.sample.sequence) == [1214])

        // Never steps before the loop's start.
        player.step(by: -1000)
        let start = player.advance(now: last + .seconds(4))
        #expect(start.frames.filter(\.display).map(\.frame.sample.sequence) == [1199])
    }

    @Test func scrubbingSeeksToThePosition() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(20))))
        player.setPaused(true)
        _ = player.advance(now: last)
        player.seek(to: .seconds(10))
        let step = player.advance(now: last + .milliseconds(100))
        #expect(step.frames.filter(\.display).map(\.frame.sample.sequence) == [1499])
        player.seek(to: .seconds(99))
        #expect(player.state.position == player.state.duration)
    }

    /// The case from the device test: delay 10 s, an attempt in seconds 1 to 8, replay at 10 s.
    /// The attempt has not been on screen yet; the replay must contain all of it, selected.
    @Test func fromTheDelayTheReplayHoldsTheAttemptNotYetShown() throws {
        let store = StreamStore(mode: .delayed(.seconds(10)))
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        // 60 s of stream; the attempt is in the last 10 s, from 51 s to 58 s.
        for _ in 0..<(30 * 60) {
            store.append(generator.next(), arrival: Timestamp(nanoseconds: generator.presentationTime))
        }
        let now = Timestamp.seconds(60)
        let shown = try #require(store.advance(now: now).frames.last?.frame.sample.sequence)
        #expect(shown == 1499) // 50 s: the delayed picture, before the attempt

        #expect(store.startLoop(window: .seconds(20), selection: .seconds(10)))
        let state = try #require(store.loopState)
        #expect(state.duration > .milliseconds(19_900))
        // The selection starts at the picture that was shown and runs to now.
        var played: Set<UInt64> = []
        var tick = now
        for _ in 0..<(60 * 11) {
            tick = tick + .nanoseconds(16_666_667)
            for frame in store.advance(now: tick).frames where frame.display {
                played.insert(frame.frame.sample.sequence)
            }
        }
        let attempt = Set(UInt64(51 * 30)..<UInt64(58 * 30))
        #expect(attempt.isSubset(of: played))
        #expect(played.max() == 1799)
        #expect(played.min()! >= shown - 1)
    }

    @Test func fromLiveTheLoopEndsAtTheNewestFrame() {
        let store = StreamStore(mode: .live)
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        for _ in 0..<(30 * 60) {
            store.append(generator.next(), arrival: Timestamp(nanoseconds: generator.presentationTime))
        }
        _ = store.advance(now: .seconds(60))
        #expect(store.startLoop(window: .seconds(10)))
        var last: UInt64 = 0
        var tick = Timestamp.seconds(60)
        for _ in 0..<(60 * 11) {
            tick = tick + .nanoseconds(16_666_667)
            last = max(last, store.advance(now: tick).frames.last?.frame.sample.sequence ?? 0)
        }
        #expect(last == 1799)
    }

    @Test func fastForwardSkipsAhead() throws {
        let (buffer, _, last) = filledBuffer()
        var player = LoopPlayer(clip: try #require(LoopClip(buffer: buffer, length: .seconds(20))))
        player.rate = 2
        var now = last
        for _ in 0..<60 { // 1 s real time
            _ = player.advance(now: now)
            now = now + .nanoseconds(16_666_667)
        }
        #expect(player.state.position > .milliseconds(1_950) && player.state.position < .milliseconds(2_050))
    }

    /// Regression: frames that share a playout time (after a reconnect) made the clip start after its end.
    @Test func framesSharingAPlayoutTimeDoNotTrap() throws {
        var buffer = RingBuffer()
        var first = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        buffer.append(first.next(), arrival: .seconds(10))
        // The camera reconnects; its new frames would be due earlier and are clamped to the same time.
        buffer.markDiscontinuity()
        var second = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        buffer.append(second.next(), arrival: .seconds(5))
        #expect(buffer[0].playoutTime == buffer[1].playoutTime)

        let clip = try #require(LoopClip(buffer: buffer, length: .seconds(20), endIndex: 0))
        #expect(clip.frames.count == 1)
        #expect(clip.frames.first?.isKeyframe == true)
    }

    @Test func leavingTheLoopReturnsToTheDelay() {
        let store = StreamStore(mode: .delayed(.seconds(20)))
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        for _ in 0..<(30 * 60) {
            store.append(generator.next(), arrival: Timestamp(nanoseconds: generator.presentationTime))
        }
        let now = Timestamp.seconds(60)
        _ = store.advance(now: now)
        #expect(store.startLoop(window: .seconds(10)))
        let looping = store.advance(now: now)
        #expect(looping.flush)
        if case .looping(let state) = looping.status {
            #expect(state.duration > .milliseconds(9900))
        } else {
            Issue.record("Expected looping, got \(looping.status)")
        }

        store.stopLoop()
        #expect(store.loopState == nil)
        #expect(store.mode == .delayed(.seconds(20)))
        let back = store.advance(now: now + .milliseconds(10))
        #expect(back.flush)
        #expect(back.frames.last?.frame.sample.sequence == 1199)
    }

    // MARK: Replay range

    func replayPlayer(window: Int = 20, selection: Int? = 10) throws -> (LoopPlayer, Timestamp) {
        let (buffer, _, last) = filledBuffer()
        let clip = try #require(LoopClip(buffer: buffer, length: .seconds(window)))
        return (LoopPlayer(clip: clip, selection: selection.map { .seconds($0) }), last)
    }

    @Test func selectionStartsInTheMiddleOfTheWindow() throws {
        let (player, _) = try replayPlayer()
        let state = player.state
        #expect(state.rangeEnd == state.duration)
        #expect(state.rangeStart == state.duration - .seconds(10))
        #expect(state.position == state.rangeStart)
    }

    @Test func autoRepeatStartsThePartAgain() throws {
        var (player, now) = try replayPlayer()
        let start = player.state.rangeStart
        _ = player.advance(now: now)
        var wrapped = false
        var previous = player.state.position
        for _ in 0..<(30 * 12) {
            now = now + .frames(1)
            _ = player.advance(now: now)
            let position = player.state.position
            #expect(position >= start)
            if position < previous { wrapped = true }
            previous = position
        }
        #expect(wrapped)
        #expect(!player.state.isPaused)
    }

    @Test func withoutAutoRepeatItStopsAtTheEnd() throws {
        var (player, now) = try replayPlayer()
        player.autoRepeat = false
        _ = player.advance(now: now)
        for _ in 0..<(30 * 12) {
            now = now + .frames(1)
            _ = player.advance(now: now)
        }
        #expect(player.state.isPaused)
        #expect(player.state.position == player.state.rangeEnd)
        // Play starts the part again.
        player.setPaused(false)
        #expect(player.state.position == player.state.rangeStart)
    }

    @Test func rangeIsClampedAndNeverTooShort() throws {
        var (player, _) = try replayPlayer()
        let duration = player.state.duration
        player.setRange(start: .seconds(-5), end: duration + .seconds(5))
        #expect(player.state.rangeStart == .zero)
        #expect(player.state.rangeEnd == duration)
        // The start handle stops before the end handle.
        player.setRange(start: duration, end: duration)
        #expect(player.state.rangeEnd == duration)
        #expect(player.state.rangeStart == duration - LoopPlayer.minimumRange)
        // The end handle stops after the start handle.
        player.setRange(start: .seconds(5), end: .seconds(5))
        player.setRange(start: .seconds(5), end: .seconds(2))
        #expect(player.state.rangeStart == .seconds(5))
        #expect(player.state.rangeEnd == .seconds(5) + LoopPlayer.minimumRange)
    }

    @Test func seekAndStepsStayInTheRange() throws {
        var (player, now) = try replayPlayer()
        player.setRange(start: .seconds(4), end: .seconds(8))
        player.seek(to: .seconds(1))
        #expect(player.state.position == .seconds(4))
        player.seek(to: .seconds(15))
        #expect(player.state.position == .seconds(8))
        _ = player.advance(now: now)
        for _ in 0..<10 { player.step(by: 1) }
        #expect(player.state.position <= .seconds(8))
        for _ in 0..<400 { player.step(by: -1) }
        #expect(player.state.position >= .seconds(4))
        #expect(player.state.position < .seconds(4) + .frames(1))
        now = now + .frames(1)
        _ = player.advance(now: now)
    }

    @Test func positionMovesIntoAMovedRange() throws {
        var (player, _) = try replayPlayer()
        player.setRange(start: .seconds(2), end: .seconds(5))
        #expect(player.state.position == .seconds(2))
    }

    @Test func storeListsKeyframesOfTheReplay() throws {
        let store = StreamStore(mode: .live)
        var generator = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        for _ in 0..<(30 * 30) {
            let sample = generator.next()
            store.append(sample, arrival: Timestamp(nanoseconds: sample.presentationTime))
        }
        #expect(store.startLoop(window: .seconds(20), selection: .seconds(10)))
        let keyframes = store.loopKeyframes
        #expect(keyframes.count >= 20 && keyframes.count <= 22)
        #expect(keyframes.allSatisfy { $0.sample.isKeyframe })
        #expect(zip(keyframes, keyframes.dropFirst()).allSatisfy { $0.position < $1.position })
        let state = try #require(store.loopState)
        #expect(state.rangeStart == state.duration - .seconds(10))
    }

    @Test func replayLimitsHoldThreeTimesTheDelay() {
        let limits = RingBuffer.Limits.replay(delay: .seconds(120))
        #expect(limits.maxDuration == .seconds(375))
        #expect(limits.maxBytes >= 375 * 1_000_000)
        #expect(RingBuffer.Limits.replay(delay: .seconds(5)).maxDuration == .seconds(60))
    }

    // MARK: Several cameras

    @Test func storesCutAtTheSameInstantsReplayInStep() throws {
        // Two cameras whose frames arrive out of phase.
        let first = StreamStore(mode: .delayed(.seconds(10)))
        let second = StreamStore(mode: .delayed(.seconds(10)))
        var firstSource = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        var secondSource = StreamGenerator(keyframeBytes: 10, frameBytes: 1)
        let phase: Duration = .milliseconds(13)
        for _ in 0..<(30 * 60) {
            let a = firstSource.next()
            first.append(a, arrival: Timestamp(nanoseconds: a.presentationTime))
            let b = secondSource.next()
            second.append(b, arrival: Timestamp(nanoseconds: b.presentationTime) + phase)
        }
        let end = Timestamp.seconds(50)
        let start = end - .seconds(20)
        #expect(first.startLoop(from: start, to: end, selection: .seconds(10)))
        #expect(second.startLoop(from: start, to: end, selection: .seconds(10)))
        #expect(first.loopState?.rangeStart == second.loopState?.rangeStart)
        #expect(first.loopState?.duration == second.loopState?.duration)

        // Same commands, same clock: same position, and the frames shown are of the same moment.
        first.setLoopRate(0.5)
        second.setLoopRate(0.5)
        var now = Timestamp.seconds(100)
        var lastFirst: Timestamp?
        var lastSecond: Timestamp?
        for tick in 0..<(120 * 30) {
            // The players tick a little apart, as two display timers do.
            let a = first.advance(now: now)
            let b = second.advance(now: now + .milliseconds(3))
            lastFirst = a.frames.last(where: \.display)?.frame.playoutTime ?? lastFirst
            lastSecond = b.frames.last(where: \.display)?.frame.playoutTime ?? lastSecond
            if tick % 300 == 299, let lastFirst, let lastSecond {
                let gap = abs((lastFirst - lastSecond).nanoseconds)
                #expect(gap <= Duration.frames(1).nanoseconds + phase.nanoseconds)
            }
            now = now + .nanoseconds(8_333_333)
        }
        let difference = abs((first.loopState!.position - second.loopState!.position).nanoseconds)
        #expect(difference <= Duration.milliseconds(5).nanoseconds)
    }

    @Test func clipCutAtInstantsStartsAtTheGivenTime() throws {
        let (buffer, _, _) = filledBuffer()
        let start = buffer[600].playoutTime + .milliseconds(10)
        let end = buffer[1200].playoutTime
        let clip = try #require(LoopClip(buffer: buffer, from: start, to: end))
        #expect(clip.origin == start)
        #expect(clip.duration == end - start)
        #expect(clip.frames.first?.isKeyframe == true)
        // Position zero shows the frame due at the start.
        #expect(clip.frames[clip.firstShownIndex].sample.sequence == 600)
    }

    @Test func clipStartingBeforeTheBufferShowsItsFirstFrame() throws {
        let (buffer, _, _) = filledBuffer(seconds: 10)
        let first = try #require(buffer.first)
        let clip = try #require(LoopClip(buffer: buffer, from: first.playoutTime - .seconds(5), to: first.playoutTime + .seconds(5)))
        #expect(clip.frames[clip.firstShownIndex].sample.sequence == 0)
        #expect(clip.duration == .seconds(10))
    }

    @Test func replayLimitsFollowTheBitRate() {
        let four = RingBuffer.Limits.replay(delay: .seconds(120), bitRate: 4_000_000)
        #expect(four.maxDuration == .seconds(375))
        #expect(four.maxBytes >= 375 * 500_000)
        #expect(four.maxBytes < RingBuffer.Limits.replay(delay: .seconds(120)).maxBytes)
    }
}
