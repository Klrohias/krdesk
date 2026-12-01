import Foundation
import KRDeskCore
import XCTest

final class ProtocolTests: XCTestCase {
    func testControlFramingAndVector() throws {
        let first = try Wire.control(.settings, Wire.Settings.initial)
        XCTAssertEqual(hex(first), "050000001c7b2262697472617465223a383030303030302c22667073223a36307d")
        let second = try Wire.control(.ping, Wire.Clock(7))
        var parser = Wire.ControlReader()
        XCTAssertTrue(try parser.receive(first.prefix(3)).isEmpty)
        let received = try parser.receive(first.dropFirst(3) + second)
        XCTAssertEqual(received.map(\.type), [.settings, .ping])
        XCTAssertEqual(try received[0].decode(Wire.Settings.self), .initial)
        XCTAssertEqual(try received[1].decode(Wire.Clock.self).sequence, 7)
        XCTAssertFalse(parser.hasPartialRecord)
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
