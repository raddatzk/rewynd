import Foundation
import Media
import Testing
@testable import Transport

@Suite("Wire protocol")
struct WireProtocolTests {
    static let format = StreamFormat(codec: StreamFormat.hevc, id: 7, width: 1920, height: 1080, nalLengthSize: 4,
                                     parameterSets: [Data([0x40, 0x01]), Data([0x42, 0x01, 0x01]), Data([0x44])])

    static let messages: [WireMessage] = [
        .hello(Hello(role: .camera, deviceID: "8F3A-camera", deviceName: "Kevins iPhone ✓", wantsPairing: true)),
        .hello(Hello(role: .monitor, deviceID: "", deviceName: "")),
        .hello(Hello(role: .camera, deviceID: "c", deviceName: "n", identifyOnly: true)),
        .paired(cameraID: "9C1E-assigned", key: Data((0..<32).map { UInt8($0) })),
        .bitRate(4_000_000),
        .monitorFull,
        .dismissed(forgotten: false),
        .dismissed(forgotten: true),
        .format(format),
        .frame(WireFrame(sequence: 123_456_789_012, presentationTime: -5, isKeyframe: true, rotation: 270,
                         formatID: 7, data: Data((0..<5000).map { UInt8($0 % 251) }))),
        .frame(WireFrame(sequence: 1, presentationTime: 33_333_333, isKeyframe: false, rotation: 0, formatID: 7, data: Data())),
        .status(.interrupted),
        .status(.running),
        .heartbeat,
        .requestKeyframe,
    ]

    @Test(arguments: messages)
    func roundTrips(_ message: WireMessage) throws {
        var decoder = WireDecoder()
        #expect(try decoder.feed(message.encoded()) == [message])
    }

    @Test func reassemblesMessagesFromArbitraryChunks() throws {
        let stream = Self.messages.reduce(into: Data()) { $0.append($1.encoded()) }
        for chunkSize in [1, 2, 3, 7, 64, 1000, stream.count] {
            var decoder = WireDecoder()
            var received: [WireMessage] = []
            var offset = 0
            while offset < stream.count {
                let end = min(offset + chunkSize, stream.count)
                received += try decoder.feed(stream.subdata(in: offset..<end))
                offset = end
            }
            #expect(received == Self.messages, "chunk size \(chunkSize)")
        }
    }

    @Test func rejectsUnknownTypes() {
        var decoder = WireDecoder()
        #expect(throws: WireError.unknownMessageType(99)) {
            try decoder.feed(Data([99, 0, 0, 0, 0]))
        }
    }

    @Test func rejectsHugeLengths() {
        var decoder = WireDecoder()
        #expect(throws: WireError.payloadTooLarge(0x7F00_0000)) {
            try decoder.feed(Data([3, 0x7F, 0, 0, 0]))
        }
    }

    @Test func rejectsTruncatedPayloads() {
        var decoder = WireDecoder()
        #expect(throws: WireError.self) {
            try decoder.feed(Data([2, 0, 0, 0, 2, 0, 0]))
        }
    }
}

@Suite("Stream codec")
struct StreamCodecTests {
    func sample(_ sequence: UInt64, key: Bool, format: StreamFormat = WireProtocolTests.format) -> EncodedSample {
        EncodedSample(sequence: sequence, presentationTime: Int64(sequence) * 33_333_333, isKeyframe: key,
                      rotation: 90, format: format, data: Data([UInt8(sequence)]))
    }

    @Test func announcesEachFormatBeforeItsFirstFrame() {
        var outgoing = OutgoingStream()
        #expect(outgoing.messages(for: sample(0, key: false)).isEmpty)
        let first = outgoing.messages(for: sample(1, key: true))
        #expect(first.count == 2)
        #expect(first.first == .format(WireProtocolTests.format))
        #expect(outgoing.messages(for: sample(2, key: false)).count == 1)

        var changed = WireProtocolTests.format
        changed.id = 8
        #expect(outgoing.messages(for: sample(3, key: false, format: changed)).isEmpty)
        #expect(outgoing.messages(for: sample(4, key: true, format: changed)).first == .format(changed))

        outgoing.reset()
        #expect(outgoing.messages(for: sample(5, key: true, format: changed)).count == 2)
    }

    @Test func resolvesFramesAgainstAnnouncedFormats() {
        var incoming = IncomingStream()
        let frame = WireFrame(sample(1, key: true))
        #expect(incoming.sample(for: frame) == nil)
        incoming.register(WireProtocolTests.format)
        let resolved = incoming.sample(for: frame)
        #expect(resolved?.format == WireProtocolTests.format)
        #expect(resolved?.rotation == 90)
        #expect(resolved?.sequence == 1)
    }
}

@Suite("Send pacer")
struct SendPacerTests {
    @Test func sendsWhileTheQueueIsShort() {
        var pacer = SendPacer(highWater: 1000, lowWater: 200)
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 0) == .send)
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 1000) == .send)
    }

    @Test func dropsUntilDrainedAndAtAKeyframe() {
        var pacer = SendPacer(highWater: 1000, lowWater: 200)
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 1001) == .drop)
        #expect(pacer.isDropping)
        // Still draining: even a keyframe is dropped.
        #expect(pacer.decide(isKeyframe: true, pendingBytes: 500) == .drop)
        // Drained: ask for a keyframe once.
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 100) == .dropAndRequestKeyframe)
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 100) == .drop)
        #expect(pacer.decide(isKeyframe: true, pendingBytes: 100) == .send)
        #expect(!pacer.isDropping)
        #expect(pacer.decide(isKeyframe: false, pendingBytes: 100) == .send)
    }
}

@Suite("Pairing code")
struct PairingCodeTests {
    @Test func roundTripsThroughText() throws {
        let code = PairingCode(monitorID: "3C1B9E2A-5D3F-4E7A-9F11-2B8C7D6E5F40", monitorName: "Kevins iPad: Halle 2",
                               key: PairingKeys.random())
        let parsed = try #require(PairingCode(text: code.text))
        #expect(parsed == code)
        #expect(PairingCode(text: "  " + code.text + "\n") == code)
    }

    @Test func rejectsForeignOrBrokenCodes() {
        #expect(PairingCode(text: "https://example.com") == nil)
        #expect(PairingCode(text: "rewynd:1:abc") == nil)
        #expect(PairingCode(text: "rewynd:1:abc:AAAA:name") == nil) // key too short
        #expect(PairingCode(text: "rewynd:2:abc:\(Data(count: 32).base64URLEncoded()):x") == nil)
    }

    @Test func keysAreRandom() {
        #expect(PairingKeys.random() != PairingKeys.random())
        #expect(PairingKeys.random().count == 32)
    }
}
