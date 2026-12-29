import Media

/// Compressed frames of one camera, oldest first, bounded in bytes and duration.
///
/// Invariants:
/// - The oldest stored frame is always a keyframe.
/// - Every stored frame can be decoded by starting at the nearest keyframe before it.
/// - Frames are sorted by playout time.
///
/// Frames are addressed by an absolute index that never changes while the frame is stored.
/// Evicted frames simply fall below `firstIndex`.
///
/// Not thread-safe. Owners wrap it in a lock, see `StreamStore`.
public struct RingBuffer: Sendable {
    public struct Limits: Hashable, Sendable {
        public var maxBytes: Int
        public var maxDuration: Duration

        public init(maxBytes: Int, maxDuration: Duration) {
            self.maxBytes = maxBytes
            self.maxDuration = maxDuration
        }

        /// 3 minutes. At 8 Mbit/s that is about 180 MB; the byte limit leaves room for peaks.
        public static let standard = Limits(maxBytes: 256 * 1024 * 1024, maxDuration: .seconds(180))

        /// Enough for the delay and a replay of twice the delay before the frame shown, with
        /// headroom for peaks. At 120 s delay that is 375 s: about 375 MB at 8 Mbit/s (one camera),
        /// about 190 MB each at 4 Mbit/s (four cameras).
        public static func replay(delay: Duration, bitRate: Int = 8_000_000) -> Limits {
            let duration = max(delay * 3 + .seconds(15), .seconds(60))
            let bytes = max(64 * 1024 * 1024, Int(duration.seconds * Double(bitRate) / 8 * 1.25))
            return Limits(maxBytes: bytes, maxDuration: duration)
        }

        /// Smaller limits after a memory warning that still hold `minimumDuration` at the stream's
        /// current bit rate (with some headroom), so the longest delay keeps working.
        public func reducedForMemoryWarning(statistics: Statistics, minimumDuration: Duration) -> Limits {
            let assumedBytesPerSecond = 1_000_000.0 // 8 Mbit/s, the target bit rate
            let measured = statistics.span > .seconds(5) ? Double(statistics.byteCount) / statistics.span.seconds : 0
            let bytesPerSecond = max(measured, assumedBytesPerSecond)
            let needed = Int(bytesPerSecond * minimumDuration.seconds * 1.25)
            let bytes = min(maxBytes, max(maxBytes / 2, needed))
            let duration = min(maxDuration, max(maxDuration / 2, minimumDuration))
            return Limits(maxBytes: bytes, maxDuration: duration)
        }
    }

    public enum AppendResult: Equatable, Sendable {
        case stored(index: Int)
        /// The frame cannot be decoded: frames before it are missing and it is no keyframe.
        case droppedAwaitingKeyframe
    }

    public struct Statistics: Hashable, Sendable {
        public var frameCount = 0
        public var byteCount = 0
        public var span: Duration = .zero
        public var storedFrames = 0
        public var droppedFrames = 0
        public var evictedFrames = 0

        public init() {}
    }

    public private(set) var limits: Limits

    private var storage: [EncodedFrame] = []
    private var head = 0
    private var baseIndex = 0
    private var bytes = 0
    private var lastSequence: UInt64?
    private var lastFormatID: UInt32?
    private var needsKeyframe = true
    private var timing = PlayoutTiming()
    private var counters = Statistics()

    public init(limits: Limits = .standard) {
        self.limits = limits
    }

    // MARK: Contents

    /// Absolute index of the oldest stored frame.
    public var firstIndex: Int { baseIndex }
    /// One past the absolute index of the newest stored frame.
    public var endIndex: Int { baseIndex + count }
    public var count: Int { storage.count - head }
    public var isEmpty: Bool { count == 0 }
    public var byteCount: Int { bytes }

    public var first: EncodedFrame? { isEmpty ? nil : storage[head] }
    public var last: EncodedFrame? { isEmpty ? nil : storage[storage.count - 1] }

    /// Time between the playout times of the oldest and the newest frame.
    public var span: Duration {
        guard let first, let last else { return .zero }
        return last.playoutTime - first.playoutTime
    }

    public func contains(_ index: Int) -> Bool {
        index >= firstIndex && index < endIndex
    }

    public subscript(index: Int) -> EncodedFrame {
        precondition(contains(index), "Frame \(index) is not in the buffer (\(firstIndex)..<\(endIndex))")
        return storage[head + index - baseIndex]
    }

    /// Slots held in the backing array, including evicted ones not yet compacted.
    var allocatedSlots: Int { storage.count }

    public var statistics: Statistics {
        var stats = counters
        stats.frameCount = count
        stats.byteCount = bytes
        stats.span = span
        return stats
    }

    // MARK: Writing

    /// Adds a frame that just arrived.
    @discardableResult
    public mutating func append(_ sample: EncodedSample, arrival: Timestamp) -> AppendResult {
        if let last = lastSequence, sample.sequence <= last {
            // The camera started a new session without telling us.
            markDiscontinuity()
        }
        let continuous = lastSequence.map { sample.sequence == $0 + 1 } ?? false
        let sameFormat = lastFormatID == sample.format.id

        if !sample.isKeyframe && (needsKeyframe || !continuous || !sameFormat) {
            needsKeyframe = true
            counters.droppedFrames += 1
            return .droppedAwaitingKeyframe
        }

        let playout = timing.playoutTime(presentationTime: sample.presentationTime, arrival: arrival)
        storage.append(EncodedFrame(sample: sample, arrival: arrival, playoutTime: playout))
        bytes += sample.data.count
        lastSequence = sample.sequence
        lastFormatID = sample.format.id
        needsKeyframe = false
        counters.storedFrames += 1
        let index = endIndex - 1
        evict()
        return .stored(index: index)
    }

    /// The stream was interrupted, e.g. the camera reconnected. The next frame must be a keyframe.
    public mutating func markDiscontinuity() {
        needsKeyframe = true
        lastSequence = nil
        lastFormatID = nil
        timing.reset()
    }

    public mutating func setLimits(_ newLimits: Limits) {
        limits = newLimits
        evict()
    }

    public mutating func removeAll() {
        baseIndex = endIndex
        storage.removeAll()
        head = 0
        bytes = 0
        markDiscontinuity()
    }

    private mutating func evict() {
        while count > 1 && (bytes > limits.maxBytes || span > limits.maxDuration) {
            // Drop the oldest group of pictures. Keep the newest one even if it alone is too big.
            guard let nextKeyframe = nextKeyframePosition(after: head) else { break }
            for position in head..<nextKeyframe {
                bytes -= storage[position].byteCount
            }
            counters.evictedFrames += nextKeyframe - head
            baseIndex += nextKeyframe - head
            head = nextKeyframe
        }
        compactIfNeeded()
    }

    private func nextKeyframePosition(after position: Int) -> Int? {
        var candidate = position + 1
        while candidate < storage.count {
            if storage[candidate].isKeyframe { return candidate }
            candidate += 1
        }
        return nil
    }

    private mutating func compactIfNeeded() {
        if head >= 1024 && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }

    // MARK: Lookup

    /// The newest frame whose playout time is at or before `time`, or nil if all frames are later.
    public func index(playingAtOrBefore time: Timestamp) -> Int? {
        var low = head
        var high = storage.count
        // First position with playoutTime > time.
        while low < high {
            let mid = (low + high) / 2
            if storage[mid].playoutTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > head else { return nil }
        return baseIndex + (low - 1 - head)
    }

    /// The nearest keyframe at or before `index`. Always exists for a stored index.
    public func keyframeIndex(atOrBefore index: Int) -> Int {
        precondition(contains(index))
        var position = head + index - baseIndex
        while position > head && !storage[position].isKeyframe {
            position -= 1
        }
        return baseIndex + (position - head)
    }
}
