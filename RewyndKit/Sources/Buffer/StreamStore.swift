import Media
import Synchronization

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

    /// Freezes `length` seconds and plays them in a loop. False if nothing was received yet.
    ///
    /// In delayed mode the loop ends at the frame being shown, so it repeats what was just watched.
    /// In live mode it ends at the newest frame.
    @discardableResult
    public func startLoop(length: Duration) -> Bool {
        state.withLock { state in
            let end: Int? = switch state.cursor.mode {
            case .live: nil
            case .delayed: state.cursor.currentIndex
            }
            guard let clip = LoopClip(buffer: state.buffer, length: length, endIndex: end) else { return false }
            state.loop = LoopPlayer(clip: clip)
            return true
        }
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
