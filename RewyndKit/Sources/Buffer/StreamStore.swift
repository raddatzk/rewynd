import Media
import Synchronization

/// A keyframe of a replay, for a filmstrip picture.
public struct LoopKeyframe: Sendable {
    /// Position in the replay window.
    public var position: Duration
    public var sample: EncodedSample
}

/// The buffer and playback position of one camera, safe to use from several threads.
///
/// The network side calls `append`, the display side calls `advance`.
public final class StreamStore: Sendable {
    private struct State {
        var buffer: RingBuffer
        var cursor: PlaybackCursor
        var loop: LoopPlayer?
    }

    private let state: Mutex<State>

    public init(limits: RingBuffer.Limits = .standard, mode: PlaybackMode) {
        state = Mutex(State(buffer: RingBuffer(limits: limits), cursor: PlaybackCursor(mode: mode)))
    }

    @discardableResult
    public func append(_ sample: EncodedSample, arrival: Timestamp) -> RingBuffer.AppendResult {
        state.withLock { $0.buffer.append(sample, arrival: arrival) }
    }

    public func markDiscontinuity() {
        state.withLock { $0.buffer.markDiscontinuity() }
    }

    public func advance(now: Timestamp) -> PlaybackStep {
        state.withLock { state in
            if state.loop != nil {
                return state.loop!.advance(now: now)
            }
            return state.cursor.advance(in: state.buffer, now: now)
        }
    }

    // MARK: Loop

    /// Freezes the last `window` of the stream for a replay and plays its last `selection`.
    /// False if nothing was received yet.
    ///
    /// The window ends at the newest frame, also in delayed mode: what was done during the delay
    /// has not been shown yet, and that is what the replay is for.
    @discardableResult
    public func startLoop(window: Duration, selection: Duration? = nil) -> Bool {
        guard let end = newestPlayoutTime, let oldest = oldestPlayoutTime else { return false }
        return startLoop(from: max(end - window, oldest), to: end, selection: selection)
    }

    /// Freezes the part between two instants on the monitor's clock for a replay. Several stores
    /// cut at the same instants replay in step: their positions mean the same moment.
    /// False if no frame is due by `end`.
    @discardableResult
    public func startLoop(from start: Timestamp, to end: Timestamp, selection: Duration? = nil) -> Bool {
        state.withLock { state in
            guard let clip = LoopClip(buffer: state.buffer, from: start, to: end) else { return false }
            state.loop = LoopPlayer(clip: clip, selection: selection)
            return true
        }
    }

    /// Playout time of the newest frame held: where a replay started now ends.
    public var newestPlayoutTime: Timestamp? {
        state.withLock { $0.buffer.last?.playoutTime }
    }

    /// Playout time of the oldest frame held.
    public var oldestPlayoutTime: Timestamp? {
        state.withLock { $0.buffer.first?.playoutTime }
    }

    /// The replay's keyframes with their position in the window, for a filmstrip.
    public var loopKeyframes: [LoopKeyframe] {
        state.withLock { state in
            guard let clip = state.loop?.clip else { return [] }
            return clip.frames.indices.compactMap { index in
                let frame = clip.frames[index]
                return frame.isKeyframe ? LoopKeyframe(position: clip.position(of: index), sample: frame.sample) : nil
            }
        }
    }

    /// The frames of the replay's selection, for saving: from the keyframe before the start
    /// handle to the last frame before the end handle. Nil without a replay.
    public var replaySelection: ReplaySelection? {
        state.withLock { state in
            guard let loop = state.loop else { return nil }
            return ReplaySelection(clip: loop.clip, start: loop.state.rangeStart, end: loop.state.rangeEnd)
        }
    }

    public func setLoopRange(start: Duration, end: Duration) {
        state.withLock { $0.loop?.setRange(start: start, end: end) }
    }

    public func setLoopAutoRepeat(_ autoRepeat: Bool) {
        state.withLock { $0.loop?.autoRepeat = autoRepeat }
    }

    /// Back to the mode before the loop.
    public func stopLoop() {
        state.withLock { state in
            state.loop = nil
            state.cursor.reset()
        }
    }

    public var loopState: LoopState? {
        state.withLock { $0.loop?.state }
    }

    public func setLoopPaused(_ paused: Bool) {
        state.withLock { $0.loop?.setPaused(paused) }
    }

    public func setLoopRate(_ rate: Double) {
        state.withLock { $0.loop?.rate = rate }
    }

    public func seekLoop(to position: Duration) {
        state.withLock { $0.loop?.seek(to: position) }
    }

    public func stepLoop(by frames: Int) {
        state.withLock { $0.loop?.step(by: frames) }
    }

    public var mode: PlaybackMode {
        get { state.withLock { $0.cursor.mode } }
        set { state.withLock { $0.cursor.mode = newValue } }
    }

    /// Call after the renderer lost its state; the next step starts with a seek.
    public func resetCursor() {
        state.withLock { state in
            state.cursor.reset()
            state.loop?.resetRendering()
        }
    }

    public var limits: RingBuffer.Limits {
        get { state.withLock { $0.buffer.limits } }
        set { state.withLock { $0.buffer.setLimits(newValue) } }
    }

    public var statistics: RingBuffer.Statistics {
        state.withLock { $0.buffer.statistics }
    }

    public func removeAll() {
        state.withLock { state in
            state.loop = nil
            state.buffer.removeAll()
            state.cursor.reset()
        }
    }
}
