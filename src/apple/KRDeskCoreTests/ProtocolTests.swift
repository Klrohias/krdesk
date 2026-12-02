import Foundation
import KRDeskCore
import XCTest

final class ProtocolTests: XCTestCase {
    func testControlFramingAndVector() throws {
        let first = try Wire.control(.settings, Wire.Settings.initial)
        let empty = try Wire.control(.keyframeRequest, Wire.Empty())
        let pointer = Wire.Pointer(sequence: 4, x: 32_768, y: 65_535)
        let scroll = try Wire.control(.input, Wire.Input(.scroll, pointer: pointer, dx: -3, dy: 8))
        let release = try Wire.control(.input, Wire.Input(.key, key: 4, down: false))
        XCTAssertEqual(hex(first), "05000000070880a4e803103c")
        XCTAssertEqual(hex(empty), "0800000000")
        XCTAssertEqual(hex(scroll), "0a000000121a100a0a08041080800218ffff0310051810")
        XCTAssertEqual(hex(release), "0a000000060a0408041000")
        let bytes = first + empty + scroll + release
        for split in 0...bytes.count {
            var parser = Wire.ControlReader()
            let received = try parser.receive(bytes.prefix(split)) + parser.receive(bytes.dropFirst(split))
            XCTAssertEqual(received.map(\.type), [.settings, .keyframeRequest, .input, .input])
            guard received.count == 4 else { continue }
            XCTAssertEqual(try received[0].decode(Wire.Settings.self), .initial)
            _ = try received[1].decode(Wire.Empty.self)
            XCTAssertEqual(try received[2].decode(Wire.Input.self).dx, -3)
            XCTAssertEqual(try received[3].decode(Wire.Input.self).down, false)
            XCTAssertFalse(parser.hasPartialRecord)
        }
    }

    func testHandshakeVectors() throws {
        let records = [
            try Wire.control(.hello, Wire.Hello(codecs: [.h264, .hevc], settings: .initial, features: ["xor8"])),
            try Wire.control(.welcome, Wire.Welcome(codec: .h264, desktop: .available, features: ["xor8"])),
            try Wire.control(.authenticate, Wire.Authentication(code: "00112233")),
            try Wire.control(.authResult, Wire.Reply(.accepted, settings: .initial)),
            try Wire.control(.authResult, Wire.Reply(.invalidCode)),
        ]
        XCTAssertEqual(records.map(hex), [
            "01000000130a02010212070880a4e803103c1a04786f7238",
            "020000000a080110011a04786f7238",
            "030000000a0a083030313132323333",
            "040000000b080112070880a4e803103c",
            "04000000020802",
        ])
        var parser = Wire.ControlReader()
        let messages = try parser.receive(records.reduce(into: Data()) { $0.append($1) })
        XCTAssertEqual(messages.map(\.type), [.hello, .welcome, .authenticate, .authResult, .authResult])
        guard messages.count == 5 else { return }
        XCTAssertEqual(try messages[0].decode(Wire.Hello.self).requestedSettings(), .initial)
        XCTAssertEqual(try messages[1].decode(Wire.Welcome.self).desktop, .available)
        XCTAssertEqual(try messages[2].decode(Wire.Authentication.self).code, "00112233")
        XCTAssertEqual(try messages[3].decode(Wire.Reply.self).appliedSettings(), .initial)
        let rejection = try messages[4].decode(Wire.Reply.self)
        XCTAssertEqual(rejection.result, .invalidCode)
        XCTAssertFalse(rejection.hasSettings)
    }

    func testCommittedTextControl() throws {
        var reader = Wire.ControlReader()
        let encoded = try Wire.control(.input, Wire.Input(.text, text: "中文🙂"))
        XCTAssertEqual(hex(encoded), "0a0000000c2a0ae4b8ade69687f09f9982")
        let record = try XCTUnwrap(reader.receive(encoded).first)
        XCTAssertEqual(try record.decode(Wire.Input.self).text, "中文🙂")
        XCTAssertThrowsError(try Wire.control(.input, Wire.Input(.text, text: String(repeating: "中", count: 301))))
    }

    func testRejectsMalformedControlPayloads() throws {
        var parser = Wire.ControlReader()
        let missingResult = try XCTUnwrap(parser.receive(Data([4, 0, 0, 0, 0])).first)
        XCTAssertThrowsError(try missingResult.decode(Wire.Reply.self))
        let missingKeyState = try XCTUnwrap(parser.receive(Data([10, 0, 0, 0, 2, 0x0a, 0])).first)
        XCTAssertThrowsError(try missingKeyState.decode(Wire.Input.self))
        let invalidClose = try XCTUnwrap(parser.receive(Data([14, 0, 0, 0, 1, 0xff])).first)
        XCTAssertThrowsError(try invalidClose.decode(Wire.Empty.self))
        XCTAssertThrowsError(try parser.receive(Data([255, 0, 0, 0, 0])))
    }

    func testRejectsOversizedControlAndInvalidFragment() throws {
        var parser = Wire.ControlReader()
        XCTAssertThrowsError(try parser.receive(Data([1, 0, 1, 0, 1])))
        let frame = makeFrame(sequence: 3, count: 900)
        var packet = try XCTUnwrap(Wire.Fragment.packetize(frame, limit: 500, fec: false).first)
        packet[25] = 255
        XCTAssertThrowsError(try Wire.Fragment(datagram: packet))
    }

    func testMediaVectors() throws {
        let pointer = Wire.Pointer(sequence: 4, x: 32_768, y: 65_535)
        XCTAssertEqual(hex(pointer.datagram), "04000000048000ffff")
        XCTAssertEqual(try Wire.Pointer(datagram: pointer.datagram).y, 65_535)
        let audio = Wire.AudioPacket(sequence: 1, pts: 10_000, payload: Data([0xfc, 0xff, 0xfe]))
        XCTAssertEqual(hex(audio.datagram), "03000000010000000000002710fcfffe")
        XCTAssertEqual(try Wire.AudioPacket(datagram: audio.datagram), audio)
        let keyframe = Wire.VideoFrame(ref: .init(generation: 1, sequence: 3), pts: 10_000, keyframe: true,
                                       payload: Data([0, 0, 0, 2, 0x65, 0x88]))
        XCTAssertEqual(hex(keyframe.recoveryRecord()), "010000000100000003000000000000271000000006000000026588")
        XCTAssertEqual(try Wire.VideoFrame(recoveryRecord: keyframe.recoveryRecord()), keyframe)
        let fragments = try Wire.Fragment.packetize(keyframe, limit: 282, fec: false)
        XCTAssertEqual(hex(try XCTUnwrap(fragments.first)),
                       "0101000000010000000300000000000027100000000601000000000000026588")
    }

    func testReassemblyRecoversOneLostDataShardPerGroup() throws {
        let frame = makeFrame(sequence: 9, count: 1200)
        let packets = try Wire.Fragment.packetize(frame, limit: 326, fec: true)
        var receiver = Wire.Reassembler()
        receiver.reset(generation: frame.ref.generation)
        let fragments = try packets.reversed().map(Wire.Fragment.init(datagram:))
        let complete = try fragments.filter { $0.parity || $0.index != 1 }
            .compactMap { try receiver.receive($0, now: 10_000) }
        XCTAssertEqual(complete, [frame])
        XCTAssertNil(try receiver.receive(fragments[0], now: 10_001))
    }

    func testReassemblyExpiryAndGeneration() throws {
        let frame = makeFrame(sequence: 9, count: 801)
        let packets = try Wire.Fragment.packetize(frame, limit: 326, fec: false)
        let fragments = try packets.map(Wire.Fragment.init(datagram:))
        var receiver = Wire.Reassembler(expiryMicroseconds: 10)
        receiver.reset(generation: frame.ref.generation)
        XCTAssertNil(try receiver.receive(fragments[0], now: 1))
        XCTAssertNil(try receiver.receive(fragments[1], now: 12))
        XCTAssertEqual(receiver.discarded, 1)
        receiver.reset(generation: frame.ref.generation + 1)
        XCTAssertTrue(try fragments.allSatisfy { try receiver.receive($0, now: 13) == nil })
    }

    func testSynthetic120FPS50MbpsWithLossAndReordering() throws {
        let bytesPerFrame = 50_000_000 / 8 / 120
        var receiver = Wire.Reassembler()
        receiver.reset(generation: 1)
        for index in 0..<120 {
            let frame = Wire.VideoFrame(ref: .init(generation: 1, sequence: UInt32(index)),
                                        pts: UInt64(index) * 1_000_000 / 120, keyframe: index == 0,
                                        payload: Data(repeating: UInt8(index), count: bytesPerFrame))
            let packets = try Wire.Fragment.packetize(frame, limit: 1150, fec: true)
            var completed: Wire.VideoFrame?
            for raw in packets.reversed() {
                let fragment = try Wire.Fragment(datagram: raw)
                if !fragment.parity, fragment.index % Wire.Fragment.groupSize == 3 { continue }
                if let decoded = try receiver.receive(fragment, now: frame.pts) { completed = decoded }
            }
            XCTAssertEqual(completed, frame)
        }
        XCTAssertEqual(receiver.discarded, 0)
    }

    func testEitherCodeAcceptsAndRotatesOnSuccess() {
        var gate = CodeGate(mode: .either)
        let initial = gate.temporaryCode
        let fixed = "fixed passphrase"
        let verify: (String) -> Bool = { $0 == fixed }
        XCTAssertEqual(gate.admit(fixed, source: "a", nowSeconds: 100, desktopAvailable: false, matchesFixed: verify), .unavailable)
        XCTAssertEqual(gate.temporaryCode, initial)
        XCTAssertEqual(gate.admit(fixed, source: "a", nowSeconds: 101, desktopAvailable: true, matchesFixed: verify), .accepted)
        let next = gate.temporaryCode
        XCTAssertNotEqual(initial, next)
        XCTAssertEqual(gate.admit(next, source: "a", nowSeconds: 102, desktopAvailable: true, matchesFixed: verify), .busy)
        XCTAssertEqual(gate.temporaryCode, next)
        gate.endSession()
        XCTAssertEqual(gate.admit(initial, source: "a", nowSeconds: 103, desktopAvailable: true, matchesFixed: verify), .invalidCode)
        XCTAssertEqual(gate.admit(next, source: "a", nowSeconds: 104, desktopAvailable: true, matchesFixed: verify), .accepted)
        XCTAssertNotEqual(gate.temporaryCode, next)
    }

    func testSingleModesAndLimits() {
        var gate = CodeGate(mode: .fixed)
        let code = gate.temporaryCode
        let verify: (String) -> Bool = { $0 == "fixed code" }
        for _ in 0..<5 {
            XCTAssertEqual(gate.admit(code, source: "a", nowSeconds: 0, desktopAvailable: true, matchesFixed: verify), .invalidCode)
        }
        XCTAssertEqual(gate.admit("fixed code", source: "a", nowSeconds: 59, desktopAvailable: true, matchesFixed: verify), .throttled)
        XCTAssertEqual(gate.admit("fixed code", source: "a", nowSeconds: 60, desktopAvailable: true, matchesFixed: verify), .accepted)
        XCTAssertEqual(gate.temporaryCode, code)
        gate.endSession()
        gate.mode = .temporary
        XCTAssertEqual(gate.admit("fixed code", source: "a", nowSeconds: 61, desktopAvailable: true, matchesFixed: verify), .invalidCode)
        XCTAssertEqual(gate.admit(code, source: "a", nowSeconds: 62, desktopAvailable: true, matchesFixed: verify), .accepted)
    }

    private func makeFrame(sequence: UInt32, count: Int) -> Wire.VideoFrame {
        Wire.VideoFrame(ref: .init(generation: 1, sequence: sequence), pts: 100_000, keyframe: false,
                        payload: Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 7) }))
    }

    private func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}
