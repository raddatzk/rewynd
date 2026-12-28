import CoreMedia
import Foundation
import Media
import Synchronization
import Testing
import VideoToolbox
@testable import Buffer
@testable import Capture
@testable import Playback
@testable import Transport

/// The whole pipeline without network or screen: synthetic source -> encoder -> wire format ->
/// ring buffer -> cursor -> sample buffers -> a real decoder.
@Suite("Pipeline")
struct PipelineTests {
    @Test func everyFrameTheCursorHandsOutDecodes() throws {
        // Encode 3 seconds.
        let source = SyntheticVideoSource()
        let encoded = Mutex<[EncodedSample]>([])
        let encoder = HEVCEncoder { sample in encoded.withLock { $0.append(sample) } }
        for index in 0..<90 {
            let frame = try #require(source.makeFrame(index: index, presentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
            encoder.encode(frame)
        }
        encoder.flush()
        encoder.invalidate()

        // Through the wire protocol, as the monitor would receive it.
        var outgoing = OutgoingStream()
        var incoming = IncomingStream()
        var decoder = WireDecoder()
        var buffer = RingBuffer()
        for sample in encoded.withLock({ $0 }) {
            let bytes = outgoing.messages(for: sample).reduce(into: Data()) { $0.append($1.encoded()) }
            for message in try decoder.feed(bytes) {
                switch message {
                case .format(let format): incoming.register(format)
                case .frame(let frame):
                    let received = try #require(incoming.sample(for: frame))
                    buffer.append(received, arrival: Timestamp(nanoseconds: received.presentationTime))
                default: break
                }
            }
        }
        #expect(buffer.count == 90)

        // Seek into the middle of a group of pictures, as a delayed start does.
        var cursor = PlaybackCursor(mode: .delayed(.seconds(1)))
        let step = cursor.advance(in: buffer, now: Timestamp(nanoseconds: 2_500_000_000))
        #expect(step.flush)
        #expect(step.frames.first?.frame.isKeyframe == true)
        #expect(step.frames.count > 1)

        let factory = SampleBufferFactory()
        let decoded = try decode(step.frames.map { scheduled in
            try #require(factory.makeSampleBuffer(for: scheduled.frame.sample, display: scheduled.display,
                                                  frameDuration: CMTime(value: 1, timescale: 30)))
        })
        #expect(decoded == step.frames.count)
    }

    /// Decodes with VideoToolbox and returns how many frames produced an image.
    func decode(_ samples: [CMSampleBuffer]) throws -> Int {
        let description = try #require(CMSampleBufferGetFormatDescription(samples[0]))
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                                  imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        try #require(status == noErr)
        let decompression = try #require(session)
        defer { VTDecompressionSessionInvalidate(decompression) }

        let images = Atomic<Int>(0)
        for sample in samples {
            VTDecompressionSessionDecodeFrame(decompression, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, image != nil {
                    images.add(1, ordering: .relaxed)
                }
            }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(decompression)
        return images.load(ordering: .relaxed)
    }
}
