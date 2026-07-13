import Foundation

public enum WebSocketError: Error, Equatable, Sendable {
    case invalidHandshake
    case unsupportedVersion
    case frameTooLarge
    case invalidFrame
    case clientFrameNotMasked
    case fragmentedControlFrame
    case unsupportedFragmentation
    case invalidText
}

public enum WebSocketOpcode: UInt8, Equatable, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

public struct WebSocketFrame: Equatable, Sendable {
    public let isFinal: Bool
    public let opcode: WebSocketOpcode
    public let payload: Data

    public init(isFinal: Bool = true, opcode: WebSocketOpcode, payload: Data) {
        self.isFinal = isFinal
        self.opcode = opcode
        self.payload = payload
    }
}

public enum WebSocketFrameParseResult: Equatable, Sendable {
    case incomplete
    case complete(WebSocketFrame, consumedBytes: Int)
}

public enum WebSocketHandshake {
    private static let magicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public static func response(for request: HTTPRequest) throws -> HTTPResponse {
        guard request.method == "GET",
              request[header: "upgrade"]?.caseInsensitiveCompare("websocket") == .orderedSame,
              headerContainsToken(request[header: "connection"], token: "upgrade"),
              request[header: "sec-websocket-version"] == "13",
              let key = request[header: "sec-websocket-key"],
              isValidClientKey(key)
        else {
            if request[header: "sec-websocket-version"] != nil,
               request[header: "sec-websocket-version"] != "13" {
                throw WebSocketError.unsupportedVersion
            }
            throw WebSocketError.invalidHandshake
        }

        return HTTPResponse(
            status: 101,
            reason: "Switching Protocols",
            headers: [
                "Upgrade": "websocket",
                "Connection": "Upgrade",
                "Sec-WebSocket-Accept": acceptValue(for: key)
            ]
        )
    }

    public static func acceptValue(for clientKey: String) -> String {
        let input = Data((clientKey + magicGUID).utf8)
        return Data(SHA1.hash(input)).base64EncodedString()
    }

    private static func isValidClientKey(_ key: String) -> Bool {
        guard let decoded = Data(base64Encoded: key), decoded.count == 16 else { return false }
        return !key.contains(where: { $0.isWhitespace })
    }

    private static func headerContainsToken(_ header: String?, token: String) -> Bool {
        header?.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .contains { $0.caseInsensitiveCompare(token) == .orderedSame } == true
    }
}

public enum WebSocketFrameCodec {
    /// Parses a client-to-server frame and therefore requires the RFC 6455 masking bit.
    public static func decodeClientFrame(
        from data: Data,
        maximumPayloadBytes: Int = 4 * 1_024 * 1_024
    ) throws -> WebSocketFrameParseResult {
        guard maximumPayloadBytes >= 0 else { throw WebSocketError.frameTooLarge }
        guard data.count >= 2 else { return .incomplete }
        let bytes = [UInt8](data)
        let first = bytes[0]
        let second = bytes[1]
        guard first & 0x70 == 0,
              let opcode = WebSocketOpcode(rawValue: first & 0x0F)
        else {
            throw WebSocketError.invalidFrame
        }
        let isFinal = first & 0x80 != 0
        let isMasked = second & 0x80 != 0
        guard isMasked else { throw WebSocketError.clientFrameNotMasked }

        let isControl = opcode.rawValue >= 0x8
        if isControl && !isFinal { throw WebSocketError.fragmentedControlFrame }
        if !isFinal || opcode == .continuation { throw WebSocketError.unsupportedFragmentation }

        var offset = 2
        var payloadLength = UInt64(second & 0x7F)
        switch payloadLength {
        case 126:
            guard data.count >= offset + 2 else { return .incomplete }
            payloadLength = UInt64(bytes[offset]) << 8 | UInt64(bytes[offset + 1])
            guard payloadLength >= 126 else { throw WebSocketError.invalidFrame }
            offset += 2
        case 127:
            guard data.count >= offset + 8 else { return .incomplete }
            guard bytes[offset] & 0x80 == 0 else { throw WebSocketError.invalidFrame }
            payloadLength = 0
            for byte in bytes[offset..<(offset + 8)] {
                payloadLength = payloadLength << 8 | UInt64(byte)
            }
            guard payloadLength > UInt64(UInt16.max) else { throw WebSocketError.invalidFrame }
            offset += 8
        default:
            break
        }

        if isControl && payloadLength > 125 { throw WebSocketError.invalidFrame }
        guard payloadLength <= UInt64(maximumPayloadBytes),
              payloadLength <= UInt64(Int.max)
        else {
            throw WebSocketError.frameTooLarge
        }
        guard data.count >= offset + 4 else { return .incomplete }
        let mask = Array(bytes[offset..<(offset + 4)])
        offset += 4
        let length = Int(payloadLength)
        guard length <= data.count - offset else { return .incomplete }
        var payload = Data(capacity: length)
        for index in 0..<length {
            payload.append(bytes[offset + index] ^ mask[index % 4])
        }
        return .complete(
            WebSocketFrame(isFinal: isFinal, opcode: opcode, payload: payload),
            consumedBytes: offset + length
        )
    }

    /// Serializes an unmasked server-to-client frame.
    public static func encodeServerFrame(_ frame: WebSocketFrame) -> Data {
        var result = Data()
        result.append((frame.isFinal ? 0x80 : 0) | frame.opcode.rawValue)
        let count = frame.payload.count
        switch count {
        case 0...125:
            result.append(UInt8(count))
        case 126...Int(UInt16.max):
            result.append(126)
            result.append(UInt8((count >> 8) & 0xFF))
            result.append(UInt8(count & 0xFF))
        default:
            result.append(127)
            let length = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                result.append(UInt8((length >> UInt64(shift)) & 0xFF))
            }
        }
        result.append(frame.payload)
        return result
    }

    public static func closePayload(code: UInt16, reason: String = "") -> Data {
        var result = Data([UInt8(code >> 8), UInt8(code & 0xFF)])
        result.append(Data(reason.utf8.prefix(123)))
        return result
    }
}

/// Small, dependency-free SHA-1 implementation used only for the RFC 6455 handshake. SHA-1 is
/// required by that protocol as a non-cryptographic challenge response; it is never used for
/// credentials or signatures.
private enum SHA1 {
    static func hash(_ data: Data) -> [UInt8] {
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }

        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        for blockStart in stride(from: 0, to: message.count, by: 64) {
            var words = [UInt32](repeating: 0, count: 80)
            for index in 0..<16 {
                let offset = blockStart + index * 4
                words[index] = UInt32(message[offset]) << 24
                    | UInt32(message[offset + 1]) << 16
                    | UInt32(message[offset + 2]) << 8
                    | UInt32(message[offset + 3])
            }
            for index in 16..<80 {
                words[index] = rotateLeft(
                    words[index - 3] ^ words[index - 8] ^ words[index - 14] ^ words[index - 16],
                    by: 1
                )
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4
            for index in 0..<80 {
                let function: UInt32
                let constant: UInt32
                switch index {
                case 0..<20:
                    function = (b & c) | ((~b) & d)
                    constant = 0x5A827999
                case 20..<40:
                    function = b ^ c ^ d
                    constant = 0x6ED9EBA1
                case 40..<60:
                    function = (b & c) | (b & d) | (c & d)
                    constant = 0x8F1BBCDC
                default:
                    function = b ^ c ^ d
                    constant = 0xCA62C1D6
                }
                let temporary = rotateLeft(a, by: 5) &+ function &+ e &+ constant &+ words[index]
                e = d
                d = c
                c = rotateLeft(b, by: 30)
                b = a
                a = temporary
            }

            h0 &+= a
            h1 &+= b
            h2 &+= c
            h3 &+= d
            h4 &+= e
        }

        var digest: [UInt8] = []
        digest.reserveCapacity(20)
        for word in [h0, h1, h2, h3, h4] {
            digest.append(UInt8((word >> 24) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8(word & 0xFF))
        }
        return digest
    }

    private static func rotateLeft(_ value: UInt32, by count: UInt32) -> UInt32 {
        value << count | value >> (32 - count)
    }
}
