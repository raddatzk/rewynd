import Media

/// Camera side: turns encoder output into messages, sending each format once before its first frame.
public struct OutgoingStream: Sendable {
    private var announcedFormat: StreamFormat?

    public init() {}

    /// Call when a new connection starts: the format must be announced again.
    public mutating func reset() {
        announcedFormat = nil
    }

    public mutating func messages(for sample: EncodedSample) -> [WireMessage] {
        var messages: [WireMessage] = []
        if announcedFormat != sample.format {
            guard sample.isKeyframe else { return [] }
            messages.append(.format(sample.format))
            announcedFormat = sample.format
        }
        messages.append(.frame(WireFrame(sample)))
        return messages
    }
}

/// Monitor side: resolves frames against the announced formats.
public struct IncomingStream: Sendable {
    private var formats: [UInt32: StreamFormat] = [:]

    public init() {}

    public mutating func reset() {
        formats = [:]
    }

    public mutating func register(_ format: StreamFormat) {
        formats[format.id] = format
        // Only the newest few formats can still be referenced.
        if formats.count > 8, let oldest = formats.keys.min() {
            formats[oldest] = nil
        }
    }

    /// Nil if the frame refers to a format that was never announced.
    public func sample(for frame: WireFrame) -> EncodedSample? {
        guard let format = formats[frame.formatID] else { return nil }
        return EncodedSample(sequence: frame.sequence, presentationTime: frame.presentationTime,
                             isKeyframe: frame.isKeyframe, rotation: frame.rotation, format: format, data: frame.data)
    }
}

/// Camera side: decides whether to send a frame, given how much is still waiting to go out.
///
/// On a slow network the queue must not grow without limit. Above the high-water mark the
/// pacer drops frames until the queue has drained and the next keyframe comes along, so the
/// monitor only ever sees decodable runs of frames.
public struct SendPacer: Sendable {
    public enum Decision: Equatable, Sendable {
        case send
        case drop
        /// Drop, and ask the encoder for a keyframe so sending can resume soon.
        case dropAndRequestKeyframe
    }

    /// About one second of video at 8 Mbit/s.
    public var highWater: Int
    public var lowWater: Int
    public private(set) var isDropping = false
    private var keyframeRequested = false

    public init(highWater: Int = 1_000_000, lowWater: Int = 250_000) {
        self.highWater = highWater
        self.lowWater = lowWater
    }

    public mutating func decide(isKeyframe: Bool, pendingBytes: Int) -> Decision {
        if isDropping {
            guard pendingBytes <= lowWater else { return .drop }
            if isKeyframe {
                isDropping = false
                keyframeRequested = false
                return .send
            }
            if keyframeRequested { return .drop }
            keyframeRequested = true
            return .dropAndRequestKeyframe
        }
        if pendingBytes > highWater {
            isDropping = true
            keyframeRequested = false
            return .drop
        }
        return .send
    }
}
