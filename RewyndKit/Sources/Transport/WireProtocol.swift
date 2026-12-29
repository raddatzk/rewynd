import Foundation
import Media

/// Messages between camera and monitor.
///
/// On the wire every message is `[type: UInt8][length: UInt32 big endian][payload]`.
/// The protocol runs over TCP, so ordering and integrity are given.
public enum WireMessage: Hashable, Sendable {
    /// First message in both directions.
    case hello(Hello)
    /// Codec setup. Sent by the camera before the first frame that uses it.
    case format(StreamFormat)
    case frame(WireFrame)
    /// Camera state, e.g. capture interrupted.
    case status(CameraStatus)
    /// Sent once a second in both directions so a dead peer is noticed.
    case heartbeat
    /// Monitor asks the camera for a keyframe, e.g. after it had to drop frames.
    case requestKeyframe
    /// Monitor's answer to a pairing request: the ID it gave this camera and the key it uses from now on.
    case paired(cameraID: String, key: Data)
    /// Monitor tells the camera how many bits per second it may send, depending on how many
    /// cameras share the connection.
    case bitRate(UInt32)
    /// Monitor already shows as many cameras as it can; the connection closes after this.
    case monitorFull
    /// Monitor took this camera off; it must not reconnect on its own. `forgotten`: the monitor
    /// also deleted its key, so only a new QR code brings it back.
    case dismissed(forgotten: Bool)

    public static let protocolVersion: UInt16 = 3
    /// Upper bound for one message, so a corrupt length cannot allocate gigabytes.
    public static let maximumPayload = 16 * 1024 * 1024
}

public struct Hello: Hashable, Sendable {
    public enum Role: UInt8, Sendable { case camera = 0, monitor = 1 }

    public var version: UInt16
    public var role: Role
    /// Stable per installation.
    public var deviceID: String
    public var deviceName: String
    /// Camera asks the monitor for a key of its own (after scanning the QR code).
    public var wantsPairing: Bool
    /// Camera only asks the monitor to light up, so the user can check it picked the right one.
    /// The monitor's current camera is not affected.
    public var identifyOnly: Bool

    public init(version: UInt16 = WireMessage.protocolVersion, role: Role, deviceID: String, deviceName: String,
                wantsPairing: Bool = false, identifyOnly: Bool = false) {
        self.version = version
        self.role = role
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.wantsPairing = wantsPairing
        self.identifyOnly = identifyOnly
    }
}

public enum CameraStatus: UInt8, Hashable, Sendable {
    case running = 0
    /// Capture stopped, e.g. the app went to the background or another app took the camera.
    case interrupted = 1
}

/// A frame as sent over the network: like `EncodedSample`, but referring to its format by id.
public struct WireFrame: Hashable, Sendable {
    public var sequence: UInt64
    public var presentationTime: Int64
    public var isKeyframe: Bool
    public var rotation: UInt16
    public var formatID: UInt32
    public var data: Data

    public init(sequence: UInt64, presentationTime: Int64, isKeyframe: Bool, rotation: UInt16, formatID: UInt32, data: Data) {
        self.sequence = sequence
        self.presentationTime = presentationTime
        self.isKeyframe = isKeyframe
        self.rotation = rotation
        self.formatID = formatID
        self.data = data
    }

    public init(_ sample: EncodedSample) {
        self.init(sequence: sample.sequence, presentationTime: sample.presentationTime, isKeyframe: sample.isKeyframe,
                  rotation: sample.rotation, formatID: sample.format.id, data: sample.data)
    }
}

public enum WireError: Error, Equatable, Sendable {
    case unknownMessageType(UInt8)
    case payloadTooLarge(Int)
    case malformed(String)
}

// MARK: - Encoding

private enum MessageType: UInt8 {
    case hello = 1, format = 2, frame = 3, status = 4, heartbeat = 5, requestKeyframe = 6, paired = 7
    case bitRate = 8, monitorFull = 9, dismissed = 10
}

extension WireMessage {
    /// Header size: type and length.
    static let headerSize = 5

    public func encoded() -> Data {
        var payload = ByteWriter()
        let type: MessageType
        switch self {
        case .hello(let hello):
            type = .hello
            payload.write(hello.version)
            payload.write(hello.role.rawValue)
            payload.write(UInt8((hello.wantsPairing ? 1 : 0) | (hello.identifyOnly ? 2 : 0)))
            let id = Data(hello.deviceID.utf8.prefix(255))
            payload.write(UInt8(id.count))
            payload.write(id)
            payload.write(Data(hello.deviceName.utf8))
        case .format(let format):
            type = .format
            payload.write(format.codec)
            payload.write(format.id)
            payload.write(UInt32(bitPattern: format.width))
            payload.write(UInt32(bitPattern: format.height))
            payload.write(UInt8(format.nalLengthSize))
            payload.write(UInt8(format.parameterSets.count))
            for set in format.parameterSets {
                payload.write(UInt32(set.count))
                payload.write(set)
            }
        case .frame(let frame):
            type = .frame
            payload.write(frame.sequence)
            payload.write(UInt64(bitPattern: frame.presentationTime))
            payload.write(UInt8(frame.isKeyframe ? 1 : 0))
            payload.write(frame.rotation)
            payload.write(frame.formatID)
            payload.write(frame.data)
        case .status(let status):
            type = .status
            payload.write(status.rawValue)
        case .heartbeat:
            type = .heartbeat
        case .requestKeyframe:
            type = .requestKeyframe
        case .paired(let cameraID, let key):
            type = .paired
            let id = Data(cameraID.utf8.prefix(255))
            payload.write(UInt8(id.count))
            payload.write(id)
            payload.write(key)
        case .bitRate(let bitsPerSecond):
            type = .bitRate
            payload.write(bitsPerSecond)
        case .monitorFull:
            type = .monitorFull
        case .dismissed(let forgotten):
            type = .dismissed
            payload.write(UInt8(forgotten ? 1 : 0))
        }
        var message = ByteWriter(capacity: Self.headerSize + payload.data.count)
        message.write(type.rawValue)
        message.write(UInt32(payload.data.count))
        message.write(payload.data)
        return message.data
    }

    static func decode(type rawType: UInt8, payload: Data) throws -> WireMessage {
        guard let type = MessageType(rawValue: rawType) else { throw WireError.unknownMessageType(rawType) }
        var reader = ByteReader(payload)
        switch type {
        case .hello:
            let version: UInt16 = try reader.read()
            let rawRole: UInt8 = try reader.read()
            guard let role = Hello.Role(rawValue: rawRole) else { throw WireError.malformed("role \(rawRole)") }
            let flags: UInt8 = try reader.read()
            let idLength: UInt8 = try reader.read()
            let id = String(decoding: try reader.read(count: Int(idLength)), as: UTF8.self)
            let name = String(decoding: reader.remaining(), as: UTF8.self)
            return .hello(Hello(version: version, role: role, deviceID: id, deviceName: name,
                                wantsPairing: flags & 1 == 1, identifyOnly: flags & 2 == 2))
        case .format:
            let codec: UInt32 = try reader.read()
            let id: UInt32 = try reader.read()
            let width = Int32(bitPattern: try reader.read())
            let height = Int32(bitPattern: try reader.read())
            let nalLength: UInt8 = try reader.read()
            let count: UInt8 = try reader.read()
            var sets: [Data] = []
            for _ in 0..<count {
                let length: UInt32 = try reader.read()
                sets.append(try reader.read(count: Int(length)))
            }
            return .format(StreamFormat(codec: codec, id: id, width: width, height: height,
                                        nalLengthSize: Int32(nalLength), parameterSets: sets))
        case .frame:
            let sequence: UInt64 = try reader.read()
            let pts = Int64(bitPattern: try reader.read())
            let flags: UInt8 = try reader.read()
            let rotation: UInt16 = try reader.read()
            let formatID: UInt32 = try reader.read()
            return .frame(WireFrame(sequence: sequence, presentationTime: pts, isKeyframe: flags & 1 == 1,
                                    rotation: rotation, formatID: formatID, data: reader.remaining()))
        case .status:
            let raw: UInt8 = try reader.read()
            guard let status = CameraStatus(rawValue: raw) else { throw WireError.malformed("status \(raw)") }
            return .status(status)
        case .heartbeat:
            return .heartbeat
        case .requestKeyframe:
            return .requestKeyframe
        case .paired:
            let idLength: UInt8 = try reader.read()
            let id = String(decoding: try reader.read(count: Int(idLength)), as: UTF8.self)
            return .paired(cameraID: id, key: reader.remaining())
        case .bitRate:
            return .bitRate(try reader.read())
        case .monitorFull:
            return .monitorFull
        case .dismissed:
            let flags: UInt8 = try reader.read()
            return .dismissed(forgotten: flags & 1 == 1)
        }
    }
}

/// Reassembles messages from a TCP byte stream that arrives in arbitrary chunks.
public struct WireDecoder: Sendable {
    private var pending = Data()

    public init() {}

    /// Adds received bytes and returns all messages that are now complete.
    public mutating func feed(_ chunk: Data) throws -> [WireMessage] {
        pending.append(chunk)
        var messages: [WireMessage] = []
        var offset = pending.startIndex
        while pending.endIndex - offset >= WireMessage.headerSize {
            let type = pending[offset]
            let length = Int(pending[offset + 1]) << 24 | Int(pending[offset + 2]) << 16
                | Int(pending[offset + 3]) << 8 | Int(pending[offset + 4])
            guard length <= WireMessage.maximumPayload else { throw WireError.payloadTooLarge(length) }
            let payloadStart = offset + WireMessage.headerSize
            guard pending.endIndex - payloadStart >= length else { break }
            // Copy the payload out so it does not keep the whole receive buffer alive.
            let payload = Data(pending[payloadStart..<payloadStart + length])
            messages.append(try WireMessage.decode(type: type, payload: payload))
            offset = payloadStart + length
        }
        if offset == pending.endIndex {
            pending = Data()
        } else if offset > pending.startIndex {
            pending = Data(pending[offset...])
        }
        return messages
    }
}

// MARK: - Byte helpers

struct ByteWriter {
    var data: Data

    init(capacity: Int = 64) {
        data = Data(capacity: capacity)
    }

    mutating func write<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func write(_ bytes: Data) {
        data.append(bytes)
    }
}

struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    mutating func read<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard data.endIndex - offset >= size else { throw WireError.malformed("truncated") }
        var value: T = 0
        for byte in data[offset..<offset + size] {
            value = value << 8 | T(byte)
        }
        offset += size
        return value
    }

    mutating func read(count: Int) throws -> Data {
        guard count >= 0, data.endIndex - offset >= count else { throw WireError.malformed("truncated") }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }

    mutating func remaining() -> Data {
        defer { offset = data.endIndex }
        return data.subdata(in: offset..<data.endIndex)
    }
}
