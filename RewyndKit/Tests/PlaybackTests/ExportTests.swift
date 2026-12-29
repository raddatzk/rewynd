import AVFoundation
@testable import Buffer
import CoreMedia
import Foundation
import Media
import Synchronization
import Testing
@testable import Capture
@testable import Playback

@Suite("Export", .serialized)
struct ExportTests {
    /// A replay of `seconds` of real HEVC frames, turned by `rotation`.
    func replayStore(seconds: Int, rotation: UInt16 = 0) throws -> StreamStore {
        let source = SyntheticVideoSource()
        let encoded = Mutex<[EncodedSample]>([])
        let encoder = HEVCEncoder { sample in encoded.withLock { $0.append(sample) } }
        for index in 0..<(30 * seconds) {
            let frame = try #require(source.makeFrame(index: index, presentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
            encoder.encode(frame)
        }
        encoder.flush()
        encoder.invalidate()
        let store = StreamStore(mode: .live)
        for var sample in encoded.withLock({ $0 }) {
            sample.rotation = rotation
            store.append(sample, arrival: Timestamp(nanoseconds: sample.presentationTime))
        }
        #expect(store.startLoop(window: .seconds(seconds)))
        return store
    }

    func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("rewynd-export-\(UUID().uuidString).mov")
    }

    @Test func writesTheSelectionWithoutReencoding() async throws {
        let store = try replayStore(seconds: 4)
        // A part that starts between keyframes: 1.5 s to 3 s.
        store.setLoopRange(start: .milliseconds(1_500), end: .seconds(3))
        let selection = try #require(store.replaySelection)
        #expect(selection.samples.first?.isKeyframe == true)
        #expect(selection.lastShown - selection.firstShown > 1_400_000_000)

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await ClipExporter.write(selection, to: url)
        #expect(!result.endedEarly)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        // The video starts at the start handle, not at the keyframe before it.
        #expect(abs(duration - 1.5) < 0.05)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let descriptions = try await track.load(.formatDescriptions)
        #expect(descriptions.first.map(CMFormatDescriptionGetMediaSubType) == kCMVideoCodecType_HEVC)

        // Passthrough: the file holds the camera's own bytes.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var sizes: [Int] = []
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) > 0 { sizes.append(CMSampleBufferGetTotalSampleSize(buffer)) }
        }
        let written = selection.samples.filter { $0.presentationTime <= selection.lastShown }.map(\.data.count)
        #expect(sizes == written)
    }

    @Test func uprightCameraIsTurnedInTheFile() async throws {
        let store = try replayStore(seconds: 2, rotation: 90)
        let selection = try #require(store.replaySelection)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await ClipExporter.write(selection, to: url)

        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        // 1920×1080 frames shown 1080 wide and 1920 high, inside the picture.
        #expect(abs(shown.width - 1080) < 1 && abs(shown.height - 1920) < 1)
        #expect(abs(shown.minX) < 1 && abs(shown.minY) < 1)
    }

    @Test func formatChangeEndsTheVideo() async throws {
        let store = try replayStore(seconds: 3)
        let selection = try #require(store.replaySelection)
        // Pretend the camera restarted with a new format halfway.
        var changed = selection.samples
        let half = changed.count / 2
        for index in half..<changed.count { changed[index].format.id += 1 }
        let altered = ReplaySelection(samples: changed, firstShown: selection.firstShown, lastShown: selection.lastShown,
                                      startPlayoutTime: selection.startPlayoutTime)
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await ClipExporter.write(altered, to: url)
        #expect(result.endedEarly)
        #expect(result.duration < .milliseconds(1_600))
    }

    @Test func noReplayNoSelection() {
        #expect(StreamStore(mode: .live).replaySelection == nil)
    }
}
