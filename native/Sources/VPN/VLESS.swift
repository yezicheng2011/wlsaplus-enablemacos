import Foundation

// Original implementation from the public protocol description:
// https://xtls.github.io/development/protocols/vless.html
// Request:  version 0 | UUID (16) | addons length | addons | command | port | address
// Response: version 0 | addons length | addons, then payload. VLESS itself does not encrypt;
// it relies on the security layer beneath it (TLS, or Reality). UDP packets travel inside the
// stream as length (2, big-endian) | payload in both directions.
// When flow is `xtls-rprx-vision`, addons carry the protobuf Flow field, TCP payloads use
// Vision padding blocks (command 0x00 continue, 0x01 end, 0x02 direct), and UDP uses
// XUDP (command 0x03 Mux) framing so Xray-core Vision servers accept DNS and UDP traffic.

enum VLESSCommand: UInt8 {
    case tcp = 0x01
    case udp = 0x02
    case mux = 0x03
}

final class VLESSSession {
    static let maxDatagram = 65_535
    private let request: Data
    private let uuidBytes: Data
    private let udp: Bool
    private let useVision: Bool
    private let destPort: UInt16
    private let destAddrKind: UInt8
    private let destAddrBytes: Data
    private var headerSent = false
    private var responseHeaderDone = false
    private var xudpOpened = false
    private var incoming = ByteQueue()
    private var udpBuffer = ByteQueue()

    // Vision write state
    private var visionWriteUUIDSent = false
    private var visionWriteEnded = false

    // Vision read state
    private enum VisionReadState {
        case awaitingUUID
        case awaitingHeader
        case readingContent(command: UInt8, remaining: Int, padding: Int)
        case skippingPadding(command: UInt8, remaining: Int)
        case raw
    }
    private var visionReadState: VisionReadState
    private var directReadRequested = false

    init(uuid: String, destinationHost: String, destinationPort: UInt16, udp: Bool, flow: String? = nil) throws {
        guard let parsed = UUID(uuidString: uuid) else { throw ProxyError.configuration("Invalid VLESS UUID") }
        var identity = parsed.uuid
        let id = withUnsafeBytes(of: &identity) { Data($0) }
        self.uuidBytes = id
        let target = try ProxyAddress.bytes(destinationHost)
        // VLESS numbers address types 1 = IPv4, 2 = domain, 3 = IPv6 (SOCKS uses 1, 3, 4).
        let kind: UInt8 = target.kind == 3 ? 2 : (target.kind == 4 ? 3 : 1)
        self.destPort = destinationPort
        self.destAddrKind = kind
        self.destAddrBytes = target.address

        let normalizedFlow = (flow ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let vision = normalizedFlow == "xtls-rprx-vision"
        self.useVision = vision
        self.visionReadState = vision ? .awaitingUUID : .raw
        self.udp = udp

        let addons: Data
        if vision {
            // Protobuf Addons { string Flow = 1; } -> tag 0x0a, length, UTF-8 bytes
            let flowBytes = Data("xtls-rprx-vision".utf8)
            addons = Data([0x0a, UInt8(flowBytes.count)]) + flowBytes
        } else {
            addons = Data()
        }

        if udp && vision {
            // Xray-core Vision requires XUDP (Mux command 0x03) for UDP; destination goes inside XUDP frames.
            request = Data([0]) + id + Data([UInt8(addons.count)]) + addons + Data([VLESSCommand.mux.rawValue])
        } else {
            let command: VLESSCommand = udp ? .udp : .tcp
            request = Data([0]) + id + Data([UInt8(addons.count)]) + addons + Data([command.rawValue])
                + WireBytes.be16(destinationPort) + Data([kind]) + target.address
        }
    }

    func requestHeader() throws -> Data {
        guard !headerSent else { throw ProxyError.malformed("VLESS header already sent") }
        headerSent = true
        return request
    }

    func encodeDatagram(_ plain: Data) throws -> Data {
        guard udp, headerSent else { throw ProxyError.malformed("VLESS UDP association is not open") }
        guard plain.count <= Self.maxDatagram else { throw ProxyError.bufferLimit }
        return WireBytes.be16(UInt16(plain.count)) + plain
    }

    private func encodeXUDPFrame(_ plain: Data) throws -> Data {
        guard udp, headerSent else { throw ProxyError.malformed("VLESS UDP association is not open") }
        guard plain.count <= Self.maxDatagram else { throw ProxyError.bufferLimit }
        var meta = Data()
        if !xudpOpened {
            xudpOpened = true
            // sessionID(0), status=New(1), opt=Data(1), net=UDP(2), port(2 BE), addrType, addr, globalID(8)
            meta.append(contentsOf: [0x00, 0x00, 0x01, 0x01, 0x02])
            meta.append(WireBytes.be16(destPort))
            meta.append(destAddrKind)
            meta.append(destAddrBytes)
            meta.append(Data(count: 8))
        } else {
            // sessionID(0), status=Keep(2), opt=Data(1)
            meta.append(contentsOf: [0x00, 0x00, 0x02, 0x01])
        }
        return WireBytes.be16(UInt16(meta.count)) + meta + WireBytes.be16(UInt16(plain.count)) + plain
    }

    private func encodeVision(_ plain: Data) throws -> [Data] {
        guard !visionWriteEnded else { return [plain] }
        // Split into Vision blocks of at most 8192 bytes, ending padding on the final block (0x01).
        var chunks = [Data]()
        var offset = 0
        let maxBlock = 8_192
        repeat {
            let end = min(offset + maxBlock, plain.count)
            let slice = plain.isEmpty ? Data() : Data(plain[plain.index(plain.startIndex, offsetBy: offset)..<plain.index(plain.startIndex, offsetBy: end)])
            let isLast = end >= plain.count
            let cmd: UInt8 = isLast ? 0x01 : 0x00
            let padLen = Int.random(in: 16...128)
            let pad = try ProtocolCrypto.random(padLen)
            var block = Data()
            if !visionWriteUUIDSent {
                block.append(uuidBytes)
                visionWriteUUIDSent = true
            }
            block.append(cmd)
            block.append(WireBytes.be16(UInt16(slice.count)))
            block.append(WireBytes.be16(UInt16(padLen)))
            block.append(slice)
            block.append(pad)
            chunks.append(block)
            offset = end
            if isLast { visionWriteEnded = true }
        } while offset < plain.count
        return chunks
    }

    /// Strips the response header, then returns stream bytes (TCP) or whole datagrams (UDP).
    func decodeResponse(_ received: Data) throws -> [Data] {
        guard incoming.count + received.count <= 1024 * 1024 else { throw ProxyError.bufferLimit }
        incoming.append(received)
        if !responseHeaderDone {
            guard incoming.count >= 2 else { return [] }
            let head = [UInt8](incoming.prefix(2))
            guard head[0] == 0 else { throw ProxyError.malformed("Unsupported VLESS response version") }
            guard incoming.count >= 2 + Int(head[1]) else { return [] }
            _ = incoming.take(2 + Int(head[1]))
            responseHeaderDone = true
        }
        if !udp {
            if !useVision {
                return incoming.isEmpty ? [] : [incoming.take(incoming.count)]
            }
            return try decodeVisionStream()
        }
        if useVision {
            for chunk in try decodeVisionStream() {
                udpBuffer.append(chunk)
            }
            return try decodeXUDPFrames()
        }
        if !incoming.isEmpty {
            udpBuffer.append(incoming.take(incoming.count))
        }
        var packets = [Data]()
        while udpBuffer.count >= 2 {
            let length = WireBytes.uint16(udpBuffer.prefix(2))
            guard udpBuffer.count >= 2 + length else { break }
            _ = udpBuffer.take(2)
            packets.append(udpBuffer.take(length))
        }
        return packets
    }

    private func decodeXUDPFrames() throws -> [Data] {
        var packets = [Data]()
        while udpBuffer.count >= 2 {
            let metaLen = Int(WireBytes.uint16(udpBuffer.prefix(2)))
            guard metaLen >= 4 else { throw ProxyError.malformed("XUDP metadata too short") }
            guard udpBuffer.count >= 2 + metaLen else { break }
            let header = [UInt8](udpBuffer.prefix(2 + metaLen))
            let opt = header[5] // offset 2 (metaLen) + 2 (sessionID) + 1 (status) = 5
            let hasData = (opt & 0x01) != 0
            if hasData {
                guard udpBuffer.count >= 2 + metaLen + 2 else { break }
                let lenBytes = [UInt8](udpBuffer.prefix(2 + metaLen + 2).suffix(2))
                let dataLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
                guard udpBuffer.count >= 2 + metaLen + 2 + dataLen else { break }
                _ = udpBuffer.take(2 + metaLen + 2)
                packets.append(udpBuffer.take(dataLen))
            } else {
                _ = udpBuffer.take(2 + metaLen)
            }
        }
        return packets
    }

    private func decodeVisionStream() throws -> [Data] {
        var outputs = [Data]()
        while !incoming.isEmpty {
            switch visionReadState {
            case .raw:
                outputs.append(incoming.take(incoming.count))
                return outputs

            case .awaitingUUID:
                guard incoming.count >= 16 else { return outputs }
                let prefix = incoming.prefix(16)
                if prefix == uuidBytes {
                    _ = incoming.take(16)
                    visionReadState = .awaitingHeader
                } else {
                    // Server did not send Vision padding (raw stream fallback).
                    visionReadState = .raw
                }

            case .awaitingHeader:
                guard incoming.count >= 5 else { return outputs }
                let hdr = [UInt8](incoming.take(5))
                let cmd = hdr[0]
                let contentLen = (Int(hdr[1]) << 8) | Int(hdr[2])
                let padLen = (Int(hdr[3]) << 8) | Int(hdr[4])
                guard cmd <= 0x02 else { throw ProxyError.malformed("Invalid Vision padding command \(cmd)") }
                if contentLen > 0 {
                    visionReadState = .readingContent(command: cmd, remaining: contentLen, padding: padLen)
                } else if padLen > 0 {
                    visionReadState = .skippingPadding(command: cmd, remaining: padLen)
                } else {
                    finishVisionBlock(command: cmd)
                }

            case .readingContent(let cmd, let remaining, let padLen):
                let takeCount = min(incoming.count, remaining)
                outputs.append(incoming.take(takeCount))
                let left = remaining - takeCount
                if left > 0 {
                    visionReadState = .readingContent(command: cmd, remaining: left, padding: padLen)
                } else if padLen > 0 {
                    visionReadState = .skippingPadding(command: cmd, remaining: padLen)
                } else {
                    finishVisionBlock(command: cmd)
                }

            case .skippingPadding(let cmd, let remaining):
                let skipCount = min(incoming.count, remaining)
                _ = incoming.take(skipCount)
                let left = remaining - skipCount
                if left > 0 {
                    visionReadState = .skippingPadding(command: cmd, remaining: left)
                } else {
                    finishVisionBlock(command: cmd)
                }
            }
        }
        return outputs
    }

    private func finishVisionBlock(command: UInt8) {
        switch command {
        case 0x00:
            visionReadState = .awaitingHeader
        case 0x01:
            visionReadState = .raw
        case 0x02:
            visionReadState = .raw
            directReadRequested = true
        default:
            visionReadState = .raw
        }
    }

    func finishReceiving() throws {
        guard responseHeaderDone || incoming.isEmpty else {
            throw ProxyError.malformed("The VLESS stream ended within its response header")
        }
        if udp {
            guard udpBuffer.isEmpty && incoming.isEmpty else { throw ProxyError.malformed("The VLESS stream ended within a UDP packet") }
        }
    }
}

extension VLESSSession: ProxySession {
    var usesDatagramSocket: Bool { false }
    func openingBytes() throws -> Data? { try requestHeader() }
    func encode(_ payload: Data) throws -> [Data] {
        if udp {
            if useVision {
                let frame = try encodeXUDPFrame(payload)
                return try encodeVision(frame)
            }
            return [try encodeDatagram(payload)]
        }
        if useVision { return try encodeVision(payload) }
        return [payload]
    }
    func decode(_ received: Data) throws -> [Data] { try decodeResponse(received) }
    func closingBytes() throws -> Data? { nil }
    func transportEnded() throws { try finishReceiving() }
    var remoteEnded: Bool { false }
    func consumeDirectReadRequest() -> Bool {
        guard directReadRequested else { return false }
        directReadRequested = false
        return true
    }
}
