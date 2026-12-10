/// The PPTP control stream and Enhanced GRE packet formats in RFC 2637.
package enum PPTPWire {
    package enum Invalid: Error, Equatable { case controlHeader, controlLength, additionalData }

    package struct Control: Equatable {
        package static let headerLength = 12
        package static let maximumLength = 168
        package let type: UInt16
        package let body: [UInt8]

        package var bytes: [UInt8] {
            var frame: [UInt8] = []
            frame.put(UInt16(Self.headerLength + body.count))
            frame.put(UInt16(1))
            frame.put(UInt32(0x1a2b3c4d))
            frame.put(type)
            frame.put(UInt16(0))
            frame.append(contentsOf: body)
            return frame
        }

        package static func start() -> Control {
            var body: [UInt8] = []
            body.put(UInt16(0x0100)) // PPTP 1.0
            body.put(UInt16(0))
            body.put(UInt32(3)) // asynchronous and synchronous framing
            body.put(UInt32(3)) // analog and digital bearer
            body.put(UInt16(1)) // calls
            body.put(UInt16(1)) // firmware revision
            body.append(contentsOf: [UInt8]("Lumen".utf8))
            body.append(contentsOf: repeatElement(0, count: 128 - 5))
            return Control(type: 1, body: body)
        }

        package static func outgoingCall(id: UInt16, receiveWindow: UInt16) -> Control {
            var body: [UInt8] = []
            body.put(id)
            body.put(id) // call serial number
            body.put(UInt32(300))
            body.put(UInt32(100_000_000))
            body.put(UInt32(3))
            body.put(UInt32(3))
            body.put(receiveWindow)
            body.append(contentsOf: repeatElement(0, count: 134))
            return Control(type: 7, body: body)
        }

        package static func setLinkInfo(peer: UInt16) -> Control {
            var body: [UInt8] = []
            body.put(peer)
            body.put(UInt16(0))
            body.put(UInt32.max)
            body.put(UInt32.max)
            return Control(type: 15, body: body)
        }

        package static func echo(id: UInt32) -> Control {
            var body: [UInt8] = []
            body.put(id)
            return Control(type: 5, body: body)
        }
    }

    package struct ControlStream {
        package init() {}

        private var pending: [UInt8] = []

        package mutating func read(_ bytes: [UInt8]) throws -> [Control] {
            // Callers read TCP into a bounded buffer. Bound the accumulator too.
            guard bytes.count <= 65_536 else { throw Invalid.additionalData }
            pending.append(contentsOf: bytes)
            var offset = 0
            var messages: [Control] = []
            while pending.count - offset >= Control.headerLength {
                let length = Int(pending.uint16(at: offset))
                guard (Control.headerLength...Control.maximumLength).contains(length) else { throw Invalid.controlLength }
                guard pending.uint16(at: offset + 2) == 1,
                      pending.uint32(at: offset + 4) == 0x1a2b3c4d,
                      pending.uint16(at: offset + 10) == 0 else { throw Invalid.controlHeader }
                guard length <= pending.count - offset else { break }
                let type = pending.uint16(at: offset + 8)
                let body = Array(pending[(offset + Control.headerLength)..<(offset + length)])
                messages.append(Control(type: type, body: body))
                offset += length
            }
            pending.removeFirst(offset)
            return messages
        }
    }

    package struct GRE: Equatable {
        package let callID: UInt16
        package let sequence: UInt32?
        package let acknowledgement: UInt32?
        package let payload: [UInt8]

        package init?(callID: UInt16, sequence: UInt32?, acknowledgement: UInt32?, payload: [UInt8]) {
            guard payload.count <= Int(UInt16.max),
                  payload.isEmpty == (sequence == nil),
                  sequence != nil || acknowledgement != nil else { return nil }
            self.callID = callID
            self.sequence = sequence
            self.acknowledgement = acknowledgement
            self.payload = payload
        }

        package init?(_ packet: [UInt8]) {
            guard packet.count >= 8, packet[0] & 0xef == 0x20, packet[1] & 0x7f == 1,
                  packet.uint16(at: 2) == 0x880b else { return nil }
            let hasSequence = packet[0] & 0x10 != 0
            let hasAck = packet[1] & 0x80 != 0
            let header = 8 + (hasSequence ? 4 : 0) + (hasAck ? 4 : 0)
            guard packet.count >= header, Int(packet.uint16(at: 4)) == packet.count - header else { return nil }
            self.init(callID: packet.uint16(at: 6), sequence: hasSequence ? packet.uint32(at: 8) : nil,
                      acknowledgement: hasAck ? packet.uint32(at: hasSequence ? 12 : 8) : nil,
                      payload: Array(packet.dropFirst(header)))
        }

        package var bytes: [UInt8] {
            var packet: [UInt8] = [sequence == nil ? 0x20 : 0x30, acknowledgement == nil ? 0x01 : 0x81]
            packet.put(UInt16(0x880b))
            packet.put(UInt16(payload.count))
            packet.put(callID)
            if let sequence { packet.put(sequence) }
            if let acknowledgement { packet.put(acknowledgement) }
            packet.append(contentsOf: payload)
            return packet
        }

        // Sequence numbers wrap at two to the power of 32.
        package static func isAfter(_ candidate: UInt32, _ previous: UInt32) -> Bool {
            Int32(bitPattern: candidate &- previous) > 0
        }
    }
}

extension Array where Element == UInt8 {
    package func uint16(at index: Int) -> UInt16 {
        UInt16(self[index]) << 8 | UInt16(self[index + 1])
    }

    package func uint32(at index: Int) -> UInt32 {
        UInt32(uint16(at: index)) << 16 | UInt32(uint16(at: index + 2))
    }

    package mutating func put(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    package mutating func put(_ value: UInt32) {
        put(UInt16(value >> 16))
        put(UInt16(truncatingIfNeeded: value))
    }
}
