import CoreMedia
import Foundation
import Media

/// Turns `EncodedSample`s back into `CMSampleBuffer`s for the renderer.
///
/// Not thread-safe; used from the player's queue only.
final class SampleBufferFactory {
    private var cachedFormat: (format: StreamFormat, description: CMVideoFormatDescription)?

    func makeSampleBuffer(for sample: EncodedSample, display: Bool, frameDuration: CMTime) -> CMSampleBuffer? {
        guard let description = formatDescription(for: sample.format) else { return nil }
        guard let blockBuffer = Self.blockBuffer(with: sample.data) else { return nil }

        var timing = CMSampleTimingInfo(
            duration: frameDuration,
            presentationTimeStamp: CMTime(value: sample.presentationTime, timescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var size = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            Self.set(dictionary, display ? kCMSampleAttachmentKey_DisplayImmediately : kCMSampleAttachmentKey_DoNotDisplay, true)
            Self.set(dictionary, kCMSampleAttachmentKey_NotSync, !sample.isKeyframe)
        }
        return sampleBuffer
    }

    /// For writing into a file: explicit timing, no display instructions.
    func makeFileSampleBuffer(for sample: EncodedSample, presentationTime: CMTime, duration: CMTime) -> CMSampleBuffer? {
        guard let description = formatDescription(for: sample.format),
              let blockBuffer = Self.blockBuffer(with: sample.data) else { return nil }
        // No frame reordering in this stream, so decode order is presentation order.
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: presentationTime)
        var size = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: description,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }
        if !sample.isKeyframe,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            Self.set(dictionary, kCMSampleAttachmentKey_NotSync, true)
        }
        return sampleBuffer
    }

    private func formatDescription(for format: StreamFormat) -> CMVideoFormatDescription? {
        if let cachedFormat, cachedFormat.format == format {
            return cachedFormat.description
        }
        guard let description = Self.makeFormatDescription(format) else { return nil }
        cachedFormat = (format, description)
        return description
    }

    static func makeFormatDescription(_ format: StreamFormat) -> CMVideoFormatDescription? {
        guard format.codec == StreamFormat.hevc, !format.parameterSets.isEmpty else { return nil }
        // Copy the parameter sets into memory that stays put during the call.
        let buffers = format.parameterSets.map { data -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(data.count, 1))
            _ = buffer.initialize(from: data)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0.baseAddress!) }
        let sizes = format.parameterSets.map(\.count)

        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: format.nalLengthSize,
            extensions: nil,
            formatDescriptionOut: &description
        )
        return status == noErr ? description : nil
    }

    private static func blockBuffer(with data: Data) -> CMBlockBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let status = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: blockBuffer,
                                          offsetIntoDestination: 0, dataLength: data.count)
        }
        return status == kCMBlockBufferNoErr ? blockBuffer : nil
    }

    private static func set(_ dictionary: CFMutableDictionary, _ key: CFString, _ value: Bool) {
        CFDictionarySetValue(dictionary,
                             Unmanaged.passUnretained(key).toOpaque(),
                             Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
    }
}
