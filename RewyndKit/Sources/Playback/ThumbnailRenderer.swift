import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Media
import Synchronization
import VideoToolbox

/// Decodes keyframes into small upright pictures, for the replay's filmstrip.
///
/// Keyframes decode on their own, so each picture costs one decode. Runs on the caller's thread.
public enum ThumbnailRenderer {
    /// One picture per sample, nil where it could not be decoded. Non-keyframes give nil.
    /// - Parameter maxPixelSize: Length of the longer side.
    public static func render(_ samples: [EncodedSample], maxPixelSize: Int = 240) -> [CGImage?] {
        let factory = SampleBufferFactory()
        var session: (format: StreamFormat, session: VTDecompressionSession)?
        defer { session.map { VTDecompressionSessionInvalidate($0.session) } }

        return samples.map { sample -> CGImage? in
            guard sample.isKeyframe,
                  let buffer = factory.makeSampleBuffer(for: sample, display: true,
                                                        frameDuration: CMTime(value: 1, timescale: 30)),
                  let description = CMSampleBufferGetFormatDescription(buffer) else { return nil }
            if session?.format != sample.format {
                session.map { VTDecompressionSessionInvalidate($0.session) }
                session = makeSession(description: description, format: sample.format, maxPixelSize: maxPixelSize)
                    .map { (sample.format, $0) }
            }
            guard let decoder = session?.session else { return nil }

            let output = Mutex<CGImage?>(nil)
            VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                guard status == noErr, let image else { return }
                var picture: CGImage?
                VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &picture)
                output.withLock { $0 = picture }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(decoder)
            return output.withLock { $0 }.flatMap { rotated($0, clockwiseDegrees: sample.rotation) }
        }
    }

    private static func makeSession(description: CMFormatDescription, format: StreamFormat,
                                    maxPixelSize: Int) -> VTDecompressionSession? {
        // Let the decoder scale down: far less memory than full frames.
        let longer = Double(max(format.width, format.height, 1))
        let scale = min(Double(maxPixelSize) / longer, 1)
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int((Double(format.width) * scale).rounded()),
            kCVPixelBufferHeightKey: Int((Double(format.height) * scale).rounded()),
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        return status == noErr ? session : nil
    }

    /// Turns the picture as the monitor shows the stream: `clockwiseDegrees` in steps of 90.
    static func rotated(_ image: CGImage, clockwiseDegrees: UInt16) -> CGImage? {
        let turns = Int(clockwiseDegrees / 90) % 4
        guard turns != 0 else { return image }
        let width = image.width
        let height = image.height
        let (outWidth, outHeight) = turns % 2 == 1 ? (height, width) : (width, height)
        guard let context = CGContext(data: nil, width: outWidth, height: outHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        // Core Graphics has y pointing up, so a clockwise turn is a negative angle.
        context.translateBy(x: CGFloat(outWidth) / 2, y: CGFloat(outHeight) / 2)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        context.draw(image, in: CGRect(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2,
                                       width: CGFloat(width), height: CGFloat(height)))
        return context.makeImage()
    }
}
