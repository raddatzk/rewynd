import Foundation

/// Everything a decoder needs to set up for a stream: codec parameter sets and size.
///
/// A new format starts at a keyframe. Its `id` changes whenever the parameter sets change.
public struct StreamFormat: Hashable, Sendable {
    /// FourCC of the codec, e.g. `hvc1`.
    public var codec: UInt32
    public var id: UInt32
    public var width: Int32
    public var height: Int32
    /// Size in bytes of the length prefix in front of every NAL unit in a sample.
    public var nalLengthSize: Int32
    /// For HEVC: VPS, SPS and PPS, in that order.
    public var parameterSets: [Data]

    public init(codec: UInt32, id: UInt32, width: Int32, height: Int32, nalLengthSize: Int32, parameterSets: [Data]) {
        self.codec = codec
        self.id = id
        self.width = width
        self.height = height
        self.nalLengthSize = nalLengthSize
        self.parameterSets = parameterSets
    }

    /// FourCC `hvc1`.
    public static let hevc: UInt32 = 0x6876_6331
}

/// One compressed video frame as it leaves the encoder.
public struct EncodedSample: Sendable {
    /// Counts up by one per frame within one camera session. A gap means frames were dropped.
    public var sequence: UInt64
    /// Presentation time on the camera's clock. Only differences matter.
    public var presentationTime: Int64
    public var isKeyframe: Bool
    /// Clockwise rotation in degrees (0, 90, 180, 270) needed to show the frame upright.
    public var rotation: UInt16
    public var format: StreamFormat
    /// Length-prefixed NAL units.
    public var data: Data

    public init(sequence: UInt64, presentationTime: Int64, isKeyframe: Bool, rotation: UInt16, format: StreamFormat, data: Data) {
        self.sequence = sequence
        self.presentationTime = presentationTime
        self.isKeyframe = isKeyframe
        self.rotation = rotation
        self.format = format
        self.data = data
    }
}

/// A sample as stored on the monitor, with its local timing.
public struct EncodedFrame: Sendable {
    public var sample: EncodedSample
    /// When the frame arrived at the monitor.
    public var arrival: Timestamp
    /// When the frame is due on the monitor's clock, before any delay.
    ///
    /// Derived from arrival and the camera's presentation times, so that frames that came in
    /// a burst are still played at their original pace.
    public var playoutTime: Timestamp

    public init(sample: EncodedSample, arrival: Timestamp, playoutTime: Timestamp) {
        self.sample = sample
        self.arrival = arrival
        self.playoutTime = playoutTime
    }

    public var isKeyframe: Bool { sample.isKeyframe }
    public var byteCount: Int { sample.data.count }
}
