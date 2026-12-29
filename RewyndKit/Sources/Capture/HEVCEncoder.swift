import CoreMedia
import CoreVideo
import Foundation
import Media
import Synchronization
import VideoToolbox

/// A raw frame from a video source, ready for the encoder.
public struct CapturedFrame: @unchecked Sendable {
    public var pixelBuffer: CVPixelBuffer
    public var presentationTime: CMTime
    /// Clockwise rotation in degrees needed to show the frame upright.
    public var rotation: UInt16

    public init(pixelBuffer: CVPixelBuffer, presentationTime: CMTime, rotation: UInt16) {
        self.pixelBuffer = pixelBuffer
        self.presentationTime = presentationTime
        self.rotation = rotation
    }
}

/// Hardware HEVC encoder for live streaming: no B-frames, a keyframe about every second.
public final class HEVCEncoder: Sendable {
    public struct Settings: Hashable, Sendable {
        public var framesPerSecond: Int
        public var averageBitRate: Int
        /// Peak rate over one second, as a multiple of the average.
        public var peakFactor: Double
        public var keyframeInterval: Duration

        public init(framesPerSecond: Int = 30, averageBitRate: Int = 8_000_000, peakFactor: Double = 1.5,
                    keyframeInterval: Duration = .seconds(1)) {
            self.framesPerSecond = framesPerSecond
            self.averageBitRate = averageBitRate
            self.peakFactor = peakFactor
            self.keyframeInterval = keyframeInterval
        }
    }

    public enum EncoderError: Error, Sendable {
        case cannotCreateSession(OSStatus)
    }

    private struct State {
        var session: VTCompressionSession?
        var width: Int32 = 0
        var height: Int32 = 0
        var forceKeyframe = true
        var sequence: UInt64 = 0
        var format: StreamFormat?
        var nextFormatID: UInt32 = 1
        var failures = 0
        /// Average bit rate in use; starts at the settings' value and may change while encoding.
        var bitRate = 0
        /// Frame rate in use; starts at the settings' value and may change while encoding.
        var framesPerSecond = 30
    }

    public let settings: Settings
    private let output: @Sendable (EncodedSample) -> Void
    private let state = Mutex(State())

    /// - Parameter output: Called with every encoded frame, in order, on a VideoToolbox thread.
    public init(settings: Settings = Settings(), output: @escaping @Sendable (EncodedSample) -> Void) {
        self.settings = settings
        self.output = output
        state.withLock {
            $0.bitRate = settings.averageBitRate
            $0.framesPerSecond = settings.framesPerSecond
        }
    }

    public var framesPerSecond: Int { state.withLock { $0.framesPerSecond } }

    /// Changes the frame rate the camera delivers. The next frame starts a new session with a
    /// keyframe, since the keyframe interval is counted in frames.
    public func setFramesPerSecond(_ framesPerSecond: Int) {
        let old = state.withLock { state -> VTCompressionSession? in
            guard state.framesPerSecond != framesPerSecond else { return nil }
            state.framesPerSecond = framesPerSecond
            defer { state.session = nil }
            return state.session
        }
        // Outside the lock, as in `invalidate()`.
        if let old {
            VTCompressionSessionInvalidate(old)
        }
    }

    /// Changes the average bit rate, also of a running session (the monitor shares its connection
    /// between cameras).
    public func setAverageBitRate(_ bitRate: Int) {
        let session = state.withLock { state -> VTCompressionSession? in
            guard state.bitRate != bitRate else { return nil }
            state.bitRate = bitRate
            return state.session
        }
        guard let session else { return }
        for (key, value) in rateProperties(bitRate: bitRate) {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
    }

    public var averageBitRate: Int { state.withLock { $0.bitRate } }

    private func rateProperties(bitRate: Int) -> [CFString: Any] {
        let peakBytesPerSecond = Int(Double(bitRate) / 8 * settings.peakFactor)
        return [
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_DataRateLimits: [peakBytesPerSecond, 1] as CFArray,
        ]
    }

    deinit {
        invalidate()
    }

    /// The next frame will be a keyframe.
    public func requestKeyframe() {
        state.withLock { $0.forceKeyframe = true }
    }

    public func encode(_ frame: CapturedFrame) {
        let width = Int32(CVPixelBufferGetWidth(frame.pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(frame.pixelBuffer))

        let prepared: (VTCompressionSession, Bool, Int)? = state.withLock { state in
            if state.session == nil || state.width != width || state.height != height {
                if let old = state.session {
                    VTCompressionSessionInvalidate(old)
                }
                state.session = try? makeSession(width: width, height: height, bitRate: state.bitRate,
                                                 framesPerSecond: state.framesPerSecond)
                state.width = width
                state.height = height
                state.forceKeyframe = true
            }
            guard let session = state.session else { return nil }
            defer { state.forceKeyframe = false }
            return (session, state.forceKeyframe, state.framesPerSecond)
        }
        guard let (session, forceKeyframe, framesPerSecond) = prepared else { return }

        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let rotation = frame.rotation
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: frame.pixelBuffer,
            presentationTimeStamp: frame.presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(framesPerSecond)),
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handle(sampleBuffer, rotation: rotation)
        }
        if status != noErr {
            // The session can break, e.g. after the app was in the background. Start over.
            state.withLock { state in
                state.failures += 1
                if let session = state.session {
                    VTCompressionSessionInvalidate(session)
                }
                state.session = nil
            }
        }
    }

    /// Waits until all submitted frames have been delivered.
    public func flush() {
        if let session = state.withLock({ $0.session }) {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
    }

    public func invalidate() {
        // Outside the lock: invalidating waits for frames still being encoded, and their
        // output callback takes the lock.
        let session = state.withLock { state -> VTCompressionSession? in
            defer { state.session = nil }
            return state.session
        }
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    // MARK: Internals

    private func makeSession(width: Int32, height: Int32, bitRate: Int, framesPerSecond fps: Int) throws -> VTCompressionSession {
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw EncoderError.cannotCreateSession(status) }

        var properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(Double(fps) * settings.keyframeInterval.seconds),
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: settings.keyframeInterval.seconds,
        ]
        properties.merge(rateProperties(bitRate: bitRate)) { $1 }
        for (key, value) in properties {
            // Not every encoder supports every key; the essential ones are supported by Apple's HEVC encoders.
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    private func handle(_ sampleBuffer: CMSampleBuffer, rotation: UInt16) {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let isKeyframe = Self.isKeyframe(sampleBuffer)
        let length = CMBlockBufferGetDataLength(dataBuffer)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let nanoseconds = pts.isValid ? Int64(CMTimeGetSeconds(pts) * 1e9) : 0

        let sample: EncodedSample? = state.withLock { state in
            if isKeyframe || state.format == nil {
                guard var format = Self.streamFormat(from: description) else { return nil }
                if let current = state.format, current.parameterSets == format.parameterSets,
                   current.width == format.width, current.height == format.height {
                    format = current
                } else {
                    format.id = state.nextFormatID
                    state.nextFormatID += 1
                }
                state.format = format
            }
            guard let format = state.format else { return nil }
            defer { state.sequence += 1 }
            return EncodedSample(sequence: state.sequence, presentationTime: nanoseconds, isKeyframe: isKeyframe,
                                 rotation: rotation, format: format, data: data)
        }
        if let sample {
            output(sample)
        }
    }

    static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    static func streamFormat(from description: CMFormatDescription) -> StreamFormat? {
        var count = 0
        var nalLength: Int32 = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            description, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength) == noErr else { return nil }

        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                description, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return nil }
            sets.append(Data(bytes: pointer, count: size))
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        return StreamFormat(codec: StreamFormat.hevc, id: 0, width: dimensions.width, height: dimensions.height,
                            nalLengthSize: nalLength, parameterSets: sets)
    }
}
