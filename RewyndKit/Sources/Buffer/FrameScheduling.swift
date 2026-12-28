import Media

/// A run of frames addressed by index where every frame can be decoded from the keyframe before it.
protocol FrameSequence {
    var firstIndex: Int { get }
    func contains(_ index: Int) -> Bool
    subscript(index: Int) -> EncodedFrame { get }
    func keyframeIndex(atOrBefore index: Int) -> Int
}

extension RingBuffer: FrameSequence {}

enum FrameScheduling {
    /// The frames to hand to the renderer to get from `current` (last frame handed out) to `target`.
    ///
    /// Continues forward when the target is a little ahead; otherwise flushes and decodes from the
    /// keyframe before the target, showing only the target.
    static func schedule(from current: Int?, to target: Int, in frames: some FrameSequence,
                         maximumCatchUp: Int) -> (flush: Bool, frames: [ScheduledFrame]) {
        if let current, frames.contains(current) || current == frames.firstIndex - 1,
           current <= target, target - current <= maximumCatchUp {
            guard current < target else { return (false, []) }
            let scheduled = ((current + 1)...target).map {
                ScheduledFrame(index: $0, frame: frames[$0], display: true)
            }
            return (false, scheduled)
        }
        let keyframe = frames.keyframeIndex(atOrBefore: target)
        let scheduled = (keyframe...target).map {
            ScheduledFrame(index: $0, frame: frames[$0], display: $0 == target)
        }
        return (true, scheduled)
    }
}
