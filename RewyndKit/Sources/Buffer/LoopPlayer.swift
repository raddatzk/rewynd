import Media

/// What the loop is doing, for the UI.
public struct LoopState: Hashable, Sendable {
    /// Length of the loop.
    public var duration: Duration
    /// Current position from the loop's start.
    public var position: Duration
    /// 1, 0.5 or 0.25 for slow motion.
    public var rate: Double
    public var isPaused: Bool
    /// Memory held by the clip's frames.
    public var byteCount: Int
}

/// A fixed copy of the last seconds of a stream, starting at a keyframe.
///
/// The frames' data is shared with the ring buffer, so a clip costs nothing extra until the ring
/// buffer evicts those frames. The ring buffer keeps receiving and evicting as usual.
struct LoopClip: FrameSequence, Sendable {
    let frames: [EncodedFrame]
    /// Playout time of position zero. Frames before it are only decoded, never shown.
    let origin: Timestamp
    let duration: Duration
    let byteCount: Int

    /// `length` of the buffer up to the frame at `endIndex` (default: the newest), or nil if the buffer is empty.
    init?(buffer: RingBuffer, length: Duration, endIndex requestedEnd: Int? = nil) {
        guard let oldest = buffer.first, !buffer.isEmpty else { return nil }
        let endIndex = requestedEnd.flatMap { buffer.contains($0) ? $0 : nil } ?? buffer.endIndex - 1
        let end = buffer[endIndex].playoutTime
        let start = max(end - length, oldest.playoutTime)
        // Position zero is the first frame at or after the start.
        var startIndex = buffer.index(playingAtOrBefore: start) ?? buffer.firstIndex
        if buffer[startIndex].playoutTime < start, startIndex + 1 <= endIndex {
            startIndex += 1
        }
        // Frames can share a playout time; never start after the end.
        startIndex = min(startIndex, endIndex)
        let keyframe = buffer.keyframeIndex(atOrBefore: startIndex)
        frames = (keyframe...endIndex).map { buffer[$0] }
        origin = buffer[startIndex].playoutTime
        duration = end - origin
        byteCount = frames.reduce(0) { $0 + $1.byteCount }
        let count = frames.count
        let lastFrame = count > 1 ? frames[count - 1].playoutTime - frames[count - 2].playoutTime : .milliseconds(33)
        // The last frame is due at `duration` and must be shown for one frame before wrapping.
        period = duration + max(lastFrame, .milliseconds(1))
    }

    /// Time for one round: the duration plus the display time of the last frame.
    let period: Duration

    var firstIndex: Int { 0 }
    func contains(_ index: Int) -> Bool { frames.indices.contains(index) }
    subscript(index: Int) -> EncodedFrame { frames[index] }

    func keyframeIndex(atOrBefore index: Int) -> Int {
        var position = index
        while position > 0 && !frames[position].isKeyframe {
            position -= 1
        }
        return position
    }

    /// The newest frame due at `position`.
    func index(at position: Duration) -> Int {
        let time = origin + position
        var low = 0
        var high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].playoutTime <= time { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }

    /// Index of the first frame that is shown, at position zero.
    var firstShownIndex: Int { index(at: .zero) }

    func position(of index: Int) -> Duration {
        max(frames[index].playoutTime - origin, .zero)
    }
}

/// Plays a loop clip: wraps around, pauses, scrubs, steps frames, slow motion.
struct LoopPlayer: Sendable {
    /// Slow motion never needs more catch-up than normal speed.
    static let maximumCatchUp = PlaybackCursor.maximumCatchUp

    let clip: LoopClip
    private(set) var position: Duration = .zero
    var rate: Double = 1
    var isPaused = false
    private var currentIndex: Int?
    /// Set by frame steps, so the exact frame is shown even if two frames share a playout time.
    private var steppedIndex: Int?
    private var lastTick: Timestamp?

    init(clip: LoopClip) {
        self.clip = clip
    }

    var state: LoopState {
        LoopState(duration: clip.duration, position: min(position, clip.duration), rate: rate, isPaused: isPaused,
                  byteCount: clip.byteCount)
    }

    /// The renderer lost its state: the next step seeks.
    mutating func resetRendering() {
        currentIndex = nil
    }

    mutating func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused { steppedIndex = nil }
    }

    mutating func seek(to newPosition: Duration) {
        position = min(max(newPosition, .zero), clip.duration)
        steppedIndex = nil
    }

    /// Pauses and moves by whole frames. Stays within the loop.
    mutating func step(by frames: Int) {
        isPaused = true
        let from = steppedIndex ?? currentIndex ?? clip.index(at: position)
        let target = min(max(from + frames, clip.firstShownIndex), clip.frames.count - 1)
        steppedIndex = target
        position = clip.position(of: target)
    }

    mutating func advance(now: Timestamp) -> PlaybackStep {
        if let lastTick, !isPaused {
            let elapsed = Double((now - lastTick).nanoseconds) * rate
            position += .nanoseconds(Int64(elapsed))
            if position >= clip.period {
                // Wrap around to the start of the loop.
                position = .nanoseconds(position.nanoseconds % clip.period.nanoseconds)
            }
        }
        lastTick = now

        let target = steppedIndex ?? clip.index(at: position)
        let (flush, frames) = FrameScheduling.schedule(from: currentIndex, to: target, in: clip,
                                                       maximumCatchUp: Self.maximumCatchUp)
        currentIndex = target
        return PlaybackStep(flush: flush, frames: frames, status: .looping(state))
    }
}
