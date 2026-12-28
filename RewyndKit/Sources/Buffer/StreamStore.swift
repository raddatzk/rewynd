import Media
import Synchronization

/// The buffer and playback position of one camera, safe to use from several threads.
///
/// The network side calls `append`, the display side calls `advance`.
public final class StreamStore: Sendable {
    private struct State {
        var buffer: RingBuffer
        var cursor: PlaybackCursor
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
            state.cursor.advance(in: state.buffer, now: now)
        }
    }

    public var mode: PlaybackMode {
        get { state.withLock { $0.cursor.mode } }
        set { state.withLock { $0.cursor.mode = newValue } }
    }

    /// Call after the renderer lost its state; the next step starts with a seek.
    public func resetCursor() {
        state.withLock { $0.cursor.reset() }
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
            state.buffer.removeAll()
            state.cursor.reset()
        }
    }
}
