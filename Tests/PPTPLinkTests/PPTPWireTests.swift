import XCTest
@testable import PPTPLink

final class PPTPWireTests: XCTestCase {
    func testControlStreamHandlesFragmentationAndMultipleMessages() throws {
        let start = PPTPWire.Control.start()
        let call = PPTPWire.Control.outgoingCall(id: 32_001, receiveWindow: 64)
        let echo = PPTPWire.Control.echo(id: 0x12345678)
        XCTAssertEqual(start.bytes.count, 156)
        XCTAssertEqual(call.bytes.count, 168)
        XCTAssertEqual(call.body.uint16(at: 0), 32_001)
        XCTAssertEqual(call.body.uint16(at: 20), 64)
        XCTAssertEqual(echo.bytes.count, 16)
        var stream = PPTPWire.ControlStream()
        let bytes = start.bytes + call.bytes + echo.bytes
        var decoded: [PPTPWire.Control] = []
        for byte in bytes.prefix(13) { decoded += try stream.read([byte]) }
        XCTAssertTrue(decoded.isEmpty)
        decoded += try stream.read(Array(bytes.dropFirst(13)))
        XCTAssertEqual(decoded, [start, call, echo])
    }

    func testControlStreamRejectsInvalidHeadersAndLengths() throws {
        let good = PPTPWire.Control.echo(id: 1).bytes
        for corruptIndex in [1, 3, 6, 11] {
            var bytes = good
            bytes[corruptIndex] = 0xff
            var stream = PPTPWire.ControlStream()
            XCTAssertThrowsError(try stream.read(bytes))
        }
    }

    func testGREWireLayoutAndAckOnlyPackets() throws {
        let gre = try XCTUnwrap(PPTPWire.GRE(callID: 0x1234, sequence: 1, acknowledgement: 2, payload: [0xc0, 0x21, 0x01]))
        XCTAssertEqual(gre.bytes, [0x30, 0x81, 0x88, 0x0b, 0, 3, 0x12, 0x34, 0, 0, 0, 1, 0, 0, 0, 2, 0xc0, 0x21, 1])
        XCTAssertEqual(PPTPWire.GRE(gre.bytes), gre)
        XCTAssertNil(PPTPWire.GRE(Array(gre.bytes.dropLast())))
        XCTAssertNil(PPTPWire.GRE(gre.bytes + [0]))
        let ack = try XCTUnwrap(PPTPWire.GRE(callID: 7, sequence: nil, acknowledgement: UInt32.max, payload: []))
        XCTAssertEqual(ack.bytes, [0x20, 0x81, 0x88, 0x0b, 0, 0, 0, 7, 0xff, 0xff, 0xff, 0xff])
        XCTAssertEqual(PPTPWire.GRE(ack.bytes), ack)
        XCTAssertTrue(PPTPWire.GRE.isAfter(0, UInt32.max))
        XCTAssertFalse(PPTPWire.GRE.isAfter(UInt32.max, 0))
    }
}
