import Media

/// What the replay is doing, for the UI.
///
/// The replay holds a window of the stream; the part between `rangeStart` and `rangeEnd` is
/// played. All positions count from the window's start.
public struct LoopState: Hashable, Sendable {
    /// Length of the whole window.
    public var duration: Duration
    /// Current position in the window.
    public var position: Duration
    /// The played part of the window.
    public var rangeStart: Duration
    public var rangeEnd: Duration
    /// Start over at `rangeStart` after `rangeEnd`; otherwise stop there.
    public var autoRepeat: Bool
    /// 1, 0.5 or 0.25 for slow motion.
    public var rate: Double
    public var isPaused: Bool
    /// Memory held by the clip's frames.
    public var byteCount: Int

    /// The played part never gets shorter than this (or the whole window, if that is shorter).
    public static let minimumRange: Duration = .milliseconds(500)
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

    /// The part of the buffer between two instants on the monitor's clock. Position zero is
    /// `start` itself, so clips of several cameras cut at the same instants share one timeline.
    /// Nil if the buffer holds no frame due by `end`.
    init?(buffer: RingBuffer, from start: Timestamp, to end: Timestamp) {
        guard end > start, let endIndex = buffer.index(playingAtOrBefore: end) else { return nil }
        // The frame shown at `start`, or the oldest one if the buffer begins later.
        let shownAtStart = min(buffer.index(playingAtOrBefore: start) ?? buffer.firstIndex, endIndex)
        let keyframe = buffer.keyframeIndex(atOrBefore: shownAtStart)
        frames = (keyframe...endIndex).map { buffer[$0] }
        origin = start
        duration = end - start
        byteCount = frames.reduce(0) { $0 + $1.byteCount }
        period = duration + LoopPlayer.endHold
    }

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

/// Plays a part of a clip: repeats or stops at its end, pauses, scrubs, steps frames, slow motion.
struct LoopPlayer: Sendable {
    /// Slow motion never needs more catch-up than normal speed.
    static let maximumCatchUp = PlaybackCursor.maximumCatchUp
    static let minimumRange = LoopState.minimumRange
    /// How long the last frame of the part stays before it starts again: one frame at 30 fps.
    /// The same for every camera, so replays of several cameras wrap at the same moment.
    static let endHold: Duration = .nanoseconds(33_333_333)

    let clip: LoopClip
    private(set) var position: Duration = .zero
    private(set) var rangeStart: Duration = .zero
    private(set) var rangeEnd: Duration
    var autoRepeat = true
    var rate: Double = 1
    var isPaused = false
    private var currentIndex: Int?
    /// Set by frame steps, so the exact frame is shown even if two frames share a playout time.
    private var steppedIndex: Int?
    private var lastTick: Timestamp?

    /// - Parameter selection: Length of the part played at first, ending at the clip's end. Nil: all of it.
    init(clip: LoopClip, selection: Duration? = nil) {
        self.clip = clip
        rangeEnd = clip.duration
        if let selection {
            rangeStart = max(clip.duration - selection, .zero)
        }
        position = rangeStart
    }

    var state: LoopState {
        LoopState(duration: clip.duration, position: min(position, clip.duration),
                  rangeStart: rangeStart, rangeEnd: rangeEnd, autoRepeat: autoRepeat,
                  rate: rate, isPaused: isPaused, byteCount: clip.byteCount)
    }

    /// Moves the played part. A handle stops `minimumRange` before the other one; the position
    /// moves into the part if it was outside.
    mutating func setRange(start: Duration, end: Duration) {
        let minimum = min(Self.minimumRange, clip.duration)
        var newStart = min(max(start, .zero), clip.duration)
        var newEnd = min(max(end, .zero), clip.duration)
        if newEnd - newStart < minimum {
            if newStart != rangeStart && newEnd == rangeEnd {
                newStart = max(newEnd - minimum, .zero)
            } else {
                newEnd = min(newStart + minimum, clip.duration)
            }
            if newEnd - newStart < minimum {
                // Against an edge of the window.
                newStart = max(newEnd - minimum, .zero)
                newEnd = min(newStart + minimum, clip.duration)
            }
        }
        rangeStart = newStart
        rangeEnd = newEnd
        if position < rangeStart || position > rangeEnd {
            position = rangeStart
            steppedIndex = nil
        }
    }

    /// Position at which the part ends: its last frame is shown for one frame before that.
    private var rangeLimit: Duration {
        rangeEnd + Self.endHold
    }

    /// First frame of the part.
    private var firstIndexInRange: Int {
        var index = clip.index(at: rangeStart)
        if clip.position(of: index) < rangeStart, index + 1 < clip.frames.count,
           clip.position(of: index + 1) <= rangeEnd {
            index += 1
        }
        return max(index, clip.firstShownIndex)
    }

    /// The renderer lost its state: the next step seeks.
    mutating func resetRendering() {
        currentIndex = nil
    }

    mutating func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused {
            steppedIndex = nil
            // Stopped at the end: play starts the part again.
            if position >= rangeEnd { position = rangeStart }
        }
    }

    mutating func seek(to newPosition: Duration) {
        position = min(max(newPosition, rangeStart), rangeEnd)
        steppedIndex = nil
    }

    /// Pauses and moves by whole frames. Stays within the played part.
    mutating func step(by frames: Int) {
        isPaused = true
        let from = steppedIndex ?? currentIndex ?? clip.index(at: position)
        let last = max(clip.index(at: rangeEnd), firstIndexInRange)
        let target = min(max(from + frames, firstIndexInRange), last)
        steppedIndex = target
        position = min(max(clip.position(of: target), rangeStart), rangeEnd)
    }

    mutating func advance(now: Timestamp) -> PlaybackStep {
        if let lastTick, !isPaused {
            let elapsed = Double((now - lastTick).nanoseconds) * rate
            position += .nanoseconds(Int64(elapsed))
            let limit = rangeLimit
            if position >= limit {
                if autoRepeat {
                    // Start the part again, keeping the time that ran past its end.
                    let length = max((limit - rangeStart).nanoseconds, 1)
                    position = rangeStart + .nanoseconds((position - rangeStart).nanoseconds % length)
                } else {
                    // Stop on the last frame of the part.
                    position = rangeEnd
                    isPaused = true
                }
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
