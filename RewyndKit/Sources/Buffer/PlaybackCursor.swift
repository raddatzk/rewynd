import Media

/// What the monitor shows. All modes are positions in the same buffer.
public enum PlaybackMode: Hashable, Sendable {
    /// The newest frame, for aligning the camera.
    case live
    /// Constantly behind by the given duration.
    case delayed(Duration)
}

/// A frame the renderer must decode, and show unless `display` is false.
public struct ScheduledFrame: Sendable {
    public var index: Int
    public var frame: EncodedFrame
    /// False for frames that are only decoded to reach the target after a seek.
    public var display: Bool
}

public enum PlaybackStatus: Hashable, Sendable {
    /// Nothing received yet.
    case noSignal
    /// Delayed mode, but the buffer does not reach back far enough yet.
    case filling(remaining: Duration)
    /// Showing frames. `lag` is how long ago the shown frame arrived.
    case playing(lag: Duration)
    /// No frame for the current position: the camera was not sending at that time.
    case stalled(lag: Duration)
    /// Playing a loop clip.
    case looping(LoopState)
}

/// The renderer's work for one tick.
public struct PlaybackStep: Sendable {
    /// Discard everything queued in the decoder before enqueueing `frames`.
    public var flush: Bool
    /// In decode order.
    public var frames: [ScheduledFrame]
    public var status: PlaybackStatus
}

/// Decides which frames to hand to the renderer, tick by tick.
public struct PlaybackCursor: Sendable {
    /// When more frames than this are due at once, seek instead of decoding them all.
    public static let maximumCatchUp = 45
    /// A shown frame older than this relative to its slot means the stream stalled.
    public static let stallTolerance: Duration = .milliseconds(500)

    public var mode: PlaybackMode
    /// Absolute buffer index of the last frame handed out.
    public private(set) var currentIndex: Int?

    public init(mode: PlaybackMode) {
        self.mode = mode
    }

    /// Forget the position, e.g. after the renderer was recreated.
    public mutating func reset() {
        currentIndex = nil
    }

    public mutating func advance(in buffer: RingBuffer, now: Timestamp) -> PlaybackStep {
        guard let oldest = buffer.first, let newest = buffer.last else {
            currentIndex = nil
            return PlaybackStep(flush: false, frames: [], status: .noSignal)
        }

        let target: Int
        let staleness: Duration
        switch mode {
        case .live:
            target = buffer.endIndex - 1
            staleness = now - newest.arrival
        case .delayed(let delay):
            let position = now - delay
            guard let index = buffer.index(playingAtOrBefore: position) else {
                return PlaybackStep(flush: false, frames: [], status: .filling(remaining: oldest.playoutTime - position))
            }
            target = index
            staleness = position - buffer[index].playoutTime
        }

        let (flush, frames) = FrameScheduling.schedule(from: currentIndex, to: target, in: buffer,
                                                       maximumCatchUp: Self.maximumCatchUp)
        currentIndex = target

        let lag = now - buffer[target].arrival
        let status: PlaybackStatus = staleness > Self.stallTolerance ? .stalled(lag: lag) : .playing(lag: lag)
        return PlaybackStep(flush: flush, frames: frames, status: status)
    }
}
