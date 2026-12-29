import Media

/// The selected part of a replay, as the camera sent it: ready to be written into a video.
public struct ReplaySelection: Sendable {
    /// From a keyframe on, so the first shown frame can be decoded.
    public let samples: [EncodedSample]
    /// Camera presentation time of the first frame to show (at the start handle).
    public let firstShown: Int64
    /// Camera presentation time of the last frame to show (at the end handle).
    public let lastShown: Int64
    /// Monitor time of the first shown frame, to tell when the attempt happened.
    public let startPlayoutTime: Timestamp

    public var byteCount: Int { samples.reduce(0) { $0 + $1.data.count } }

    init(samples: [EncodedSample], firstShown: Int64, lastShown: Int64, startPlayoutTime: Timestamp) {
        self.samples = samples
        self.firstShown = firstShown
        self.lastShown = lastShown
        self.startPlayoutTime = startPlayoutTime
    }

    init?(clip: LoopClip, start: Duration, end: Duration) {
        let frames = clip.frames
        guard !frames.isEmpty else { return nil }
        guard let first = frames.indices.first(where: { clip.position(of: $0) >= start }),
              let last = frames.indices.last(where: { clip.position(of: $0) <= end }),
              first <= last else { return nil }
        let keyframe = frames[...first].lastIndex(where: \.isKeyframe) ?? frames.startIndex
        samples = frames[keyframe...last].map(\.sample)
        firstShown = frames[first].sample.presentationTime
        lastShown = frames[last].sample.presentationTime
        startPlayoutTime = frames[first].playoutTime
    }
}
