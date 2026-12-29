@preconcurrency import AVFoundation
import Buffer
import CoreMedia
import Foundation
import Media

/// Writes the selected part of a replay into a QuickTime movie, without re-encoding: the HEVC
/// frames go into the file as the camera sent them.
public enum ClipExporter {
    public struct Result: Sendable {
        public let url: URL
        /// Length of the video.
        public let duration: Duration
        /// The camera changed its format (rotated, restarted) inside the selection; the video
        /// ends there.
        public let endedEarly: Bool
    }

    public enum ExportError: Error, Sendable {
        case nothingToWrite
        case writerFailed(String)
    }

    /// Fallback length of the last frame.
    static let frameDuration = CMTime(value: 1, timescale: 30)

    /// Writes `selection` to `url` (a `.mov`; an existing file is replaced).
    public static func write(_ selection: ReplaySelection, to url: URL) async throws -> Result {
        guard let firstSample = selection.samples.first else { throw ExportError.nothingToWrite }
        // One format per video: stop where the camera changed it.
        let format = firstSample.format
        let samples = Array(selection.samples.prefix { $0.format == format })
        let endedEarly = samples.count < selection.samples.count
        guard let lastSample = samples.last, lastSample.presentationTime >= selection.firstShown,
              let description = SampleBufferFactory.makeFormatDescription(format) else {
            throw ExportError.nothingToWrite
        }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: description)
        input.expectsMediaDataInRealTime = false
        input.transform = transform(rotation: firstSample.rotation, width: CGFloat(format.width), height: CGFloat(format.height))
        guard writer.canAdd(input) else { throw ExportError.writerFailed("Cannot add the video track") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "Cannot start writing")
        }

        // Times relative to the first frame written; the session starts at the start handle, so
        // the frames before it (back to the keyframe) are only there to decode from.
        let base = firstSample.presentationTime
        func time(_ presentationTime: Int64) -> CMTime {
            CMTime(value: presentationTime - base, timescale: 1_000_000_000)
        }
        let lastShown = min(selection.lastShown, lastSample.presentationTime)
        writer.startSession(atSourceTime: time(selection.firstShown))

        let factory = SampleBufferFactory()
        var lastDuration = frameDuration
        for (index, sample) in samples.enumerated() where sample.presentationTime <= lastShown {
            if index + 1 < samples.count {
                let gap = samples[index + 1].presentationTime - sample.presentationTime
                if gap > 0 { lastDuration = CMTime(value: gap, timescale: 1_000_000_000) }
            }
            guard let buffer = factory.makeFileSampleBuffer(for: sample, presentationTime: time(sample.presentationTime),
                                                            duration: lastDuration) else { continue }
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.append(buffer) else {
                writer.cancelWriting()
                throw ExportError.writerFailed(writer.error?.localizedDescription ?? "Cannot write a frame")
            }
        }
        input.markAsFinished()
        let end = CMTimeAdd(time(lastShown), lastDuration)
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "Writing failed")
        }
        let seconds = CMTimeSubtract(end, time(selection.firstShown))
        return Result(url: url, duration: .nanoseconds(Int64(CMTimeGetSeconds(seconds) * 1e9)), endedEarly: endedEarly)
    }

    /// The rotation the monitor applies, as a track transform, so players show it upright.
    static func transform(rotation: UInt16, width: CGFloat, height: CGFloat) -> CGAffineTransform {
        switch rotation {
        case 90: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        case 180: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 270: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        default: .identity
        }
    }
}
