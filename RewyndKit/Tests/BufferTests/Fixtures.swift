import Foundation
import Media
@testable import Buffer

/// Produces a synthetic stream: 30 fps, a keyframe every `gop` frames, fixed frame sizes.
struct StreamGenerator {
    var fps: Int64 = 30
    var gop: UInt64 = 30
    var keyframeBytes = 120_000
    var frameBytes = 30_000
    var format = StreamFormat(codec: StreamFormat.hevc, id: 1, width: 1920, height: 1080, nalLengthSize: 4, parameterSets: [Data([1]), Data([2]), Data([3])])

    private(set) var sequence: UInt64 = 0

    var frameDuration: Duration { .nanoseconds(1_000_000_000 / fps) }

    /// Presentation time of the next frame.
    var presentationTime: Int64 { Int64(sequence) * (1_000_000_000 / fps) }

    mutating func next(forceKeyframe: Bool = false) -> EncodedSample {
        let isKey = forceKeyframe || sequence % gop == 0
        let sample = EncodedSample(
            sequence: sequence,
            presentationTime: presentationTime,
            isKeyframe: isKey,
            rotation: 0,
            format: format,
            data: Data(count: isKey ? keyframeBytes : frameBytes)
        )
        sequence += 1
        return sample
    }

    /// Skips frames, as if the network had lost them.
    mutating func skip(_ count: UInt64) {
        sequence += count
    }
}

/// Feeds a generator into a buffer with arrival time = start + presentation time.
@discardableResult
func feed(_ buffer: inout RingBuffer, _ generator: inout StreamGenerator, frames: Int, start: Timestamp = .zero) -> Timestamp {
    var arrival = start
    for _ in 0..<frames {
        arrival = start + .nanoseconds(generator.presentationTime)
        buffer.append(generator.next(), arrival: arrival)
    }
    return arrival
}

extension Duration {
    static func frames(_ count: Int, fps: Int = 30) -> Duration {
        .nanoseconds(Int64(count) * 1_000_000_000 / Int64(fps))
    }
}

extension Timestamp {
    static func seconds(_ value: Int64) -> Timestamp {
        Timestamp(nanoseconds: value * 1_000_000_000)
    }
}
