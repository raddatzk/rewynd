import CoreMedia
import Foundation
import Media
import Synchronization
import Testing
@testable import Capture
@testable import Playback

@Suite("Thumbnails")
struct ThumbnailTests {
    func encodedSamples(seconds: Int) throws -> [EncodedSample] {
        let source = SyntheticVideoSource()
        let encoded = Mutex<[EncodedSample]>([])
        let encoder = HEVCEncoder { sample in encoded.withLock { $0.append(sample) } }
        for index in 0..<(30 * seconds) {
            let frame = try #require(source.makeFrame(index: index, presentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
            encoder.encode(frame)
        }
        encoder.flush()
        encoder.invalidate()
        return encoded.withLock { $0 }
    }

    @Test func keyframesBecomeSmallPictures() throws {
        let samples = try encodedSamples(seconds: 3)
        let keyframes = samples.filter(\.isKeyframe)
        #expect(keyframes.count >= 2)
        let pictures = ThumbnailRenderer.render(keyframes, maxPixelSize: 160)
        #expect(pictures.count == keyframes.count)
        for picture in pictures {
            let image = try #require(picture)
            #expect(max(image.width, image.height) <= 160)
            #expect(max(image.width, image.height) >= 150)
        }
        // Non-keyframes are skipped.
        let other = try #require(samples.first { !$0.isKeyframe })
        #expect(ThumbnailRenderer.render([other]) == [nil])
    }

    @Test func rotationTurnsThePicture() throws {
        var keyframe = try #require(try encodedSamples(seconds: 1).first(where: \.isKeyframe))
        let upright = try #require(ThumbnailRenderer.render([keyframe], maxPixelSize: 160).first ?? nil)
        keyframe.rotation = 90
        let turned = try #require(ThumbnailRenderer.render([keyframe], maxPixelSize: 160).first ?? nil)
        #expect(turned.width == upright.height)
        #expect(turned.height == upright.width)
    }
}
