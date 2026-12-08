#if canImport(Network)
import Foundation
import CryptoKit
import Dispatch

/// Minimal TLS 1.3 (RFC 8446) client transport with Xray REALITY authentication.
/// Wraps a raw TCP `ByteTransport`, performs the REALITY ClientHello + TLS 1.3 handshake,
/// verifies the server's ephemeral Ed25519 certificate via HMAC-SHA512(authKey, pubKey)
/// and CertificateVerify signature, and encrypts/decrypts TLS 1.3 application records.
/// Also supports `enableDirectRead()` for VLESS `xtls-rprx-vision` server-to-client splice.
final class RealityByteTransport: ByteTransport {
    var onReady: (() -> Void)?
    var onData: ((Data) -> Void)?
    var onError: ((Error) -> Void)?
    var onClose: (() -> Void)?

    private let base: ByteTransport
    private let serverName: String
    private let serverPublicKey: Curve25519.KeyAgreement.PublicKey
    private let shortId: Data
    private let queue: DispatchQueue
    private let handshakeSeconds: TimeInterval

    private var ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey?
    private var authKey: SymmetricKey?
    private var transcript = Data()
    private var cipherSuite: TLS13CipherSuite = .aes128GCM
    private var handshakeSecret = Data()
    private var clientHandshakeTraffic: TLS13TrafficKey?
    private var serverHandshakeTraffic: TLS13TrafficKey?
    private var clientAppTraffic: TLS13TrafficKey?
    private var serverAppTraffic: TLS13TrafficKey?
    private var serverEd25519PublicKey: Curve25519.Signing.PublicKey?
    private var certVerified = false
    private var certVerifyVerified = false

    private enum State { case idle, awaitingServerHello, awaitingServerFinished, ready, closed }
    private var state: State = .idle
    private var recordBuffer = Data()
    private var handshakeBuffer = Data()
    private var directRead = false
    private var handshakeTimeout: DispatchWorkItem?

    init(base: ByteTransport, serverName: String, publicKey: Data, shortId: Data,
         queue: DispatchQueue, handshakeSeconds: TimeInterval = 12) throws {
        self.base = base
        self.serverName = serverName
        self.serverPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        self.shortId = shortId
        self.queue = queue
        self.handshakeSeconds = max(3, min(handshakeSeconds, 30))

        base.onReady = { [weak self] in self?.tcpReady() }
        base.onData = { [weak self] in self?.receive($0) }
        base.onError = { [weak self] in self?.fail($0) }
        base.onClose = { [weak self] in self?.tcpClosed() }
    }

    func start() {
        guard state == .idle else { return }
        base.start()
    }

    func send(_ data: Data) {
        guard state != .closed else { return }
        guard state == .ready, var traffic = clientAppTraffic else {
            fail(ProxyError.closed); return
        }
        do {
            var offset = 0
            while offset < data.count {
                let end = min(offset + 16_384, data.count)
                let chunk = Data(data[data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: end)])
                let record = try traffic.sealRecord(plaintext: chunk, contentType: 0x17)
                base.send(record)
                offset = end
            }
            clientAppTraffic = traffic
        } catch {
            fail(error)
        }
    }

    func finishWriting() {
        guard state == .ready else { return }
        if var traffic = clientAppTraffic,
           let closeNotify = try? traffic.sealRecord(plaintext: Data([0x01, 0x00]), contentType: 0x15) {
            clientAppTraffic = traffic
            base.send(closeNotify)
        }
        base.finishWriting()
    }

    func setReadEnabled(_ enabled: Bool) {
        base.setReadEnabled(enabled)
    }

    func enableDirectRead() {
        directRead = true
    }

    func close() {
        guard state != .closed else { return }
        state = .closed
        cancelHandshakeTimeout()
        base.close()
    }

    // MARK: - Handshake

    private func tcpReady() {
        guard state == .idle else { return }
        do {
            let eph = Curve25519.KeyAgreement.PrivateKey()
            ephemeralPrivateKey = eph
            let clientRandom = try ProtocolCrypto.random(32)
            let sharedSecret = try eph.sharedSecretFromKeyAgreement(with: serverPublicKey)
            let derivedAuthKey = sharedSecret.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: Data(clientRandom.prefix(20)),
                sharedInfo: Data("REALITY".utf8),
                outputByteCount: 32
            )
            authKey = derivedAuthKey

            let (handshakeBytes, sessionIdOffset) = buildClientHelloHandshake(
                random: clientRandom,
                ephemeralPublicKey: eph.publicKey.rawRepresentation
            )

            // REALITY SessionId plaintext (16 bytes):
            // [0..2] client version (1.8.24), [3] 0, [4..7] unix timestamp BE, [8..15] shortId
            var plain = Data(count: 16)
            plain[0] = 1; plain[1] = 8; plain[2] = 24; plain[3] = 0
            let now = UInt32(max(0, Int64(Date().timeIntervalSince1970)))
            plain[4] = UInt8((now >> 24) & 0xff)
            plain[5] = UInt8((now >> 16) & 0xff)
            plain[6] = UInt8((now >> 8) & 0xff)
            plain[7] = UInt8(now & 0xff)
            for i in 0..<min(shortId.count, 8) {
                plain[8 + i] = shortId[shortId.startIndex + i]
            }

            let nonce = try AES.GCM.Nonce(data: Data(clientRandom.suffix(12)))
            let sealed = try AES.GCM.seal(plain, using: derivedAuthKey, nonce: nonce, authenticating: handshakeBytes)
            let encryptedSessionId = sealed.ciphertext + sealed.tag
            guard encryptedSessionId.count == 32 else { throw ProxyError.malformed("REALITY session id length") }

            var wireHandshake = handshakeBytes
            wireHandshake.replaceSubrange(sessionIdOffset..<(sessionIdOffset + 32), with: encryptedSessionId)
            transcript = wireHandshake

            var record = Data([0x16, 0x03, 0x01])
            record.append(WireBytes.be16(UInt16(wireHandshake.count)))
            record.append(wireHandshake)

            state = .awaitingServerHello
            armHandshakeTimeout()
            base.send(record)
        } catch {
            fail(error)
        }
    }

    private func buildClientHelloHandshake(random: Data, ephemeralPublicKey: Data) -> (Data, Int) {
        var body = Data()
        body.append(contentsOf: [0x03, 0x03]) // legacy_version TLS 1.2
        body.append(random)                   // 32-byte random
        body.append(0x20)                     // session_id length = 32
        let sessionIdOffset = 4 + body.count  // +4 for handshake header
        body.append(Data(count: 32))          // 32 zero bytes for AAD calculation

        // Cipher suites: TLS 1.3 suites
        let suites: [UInt16] = [0x1301, 0x1302, 0x1303]
        body.append(WireBytes.be16(UInt16(suites.count * 2)))
        for s in suites { body.append(WireBytes.be16(s)) }

        // legacy_compression_methods: [0x00]
        body.append(contentsOf: [0x01, 0x00])

        // Extensions
        var exts = Data()

        // 0x0000 server_name (SNI)
        let sniBytes = Data(serverName.utf8)
        var sniEntry = Data([0x00]) // host_name
        sniEntry.append(WireBytes.be16(UInt16(sniBytes.count)))
        sniEntry.append(sniBytes)
        var sniList = WireBytes.be16(UInt16(sniEntry.count))
        sniList.append(sniEntry)
        exts.append(Self.tlsExtension(type: 0x0000, data: sniList))

        // 0x000a supported_groups: x25519 (0x001d)
        exts.append(Self.tlsExtension(type: 0x000a, data: Data([0x00, 0x02, 0x00, 0x1d])))

        // 0x000d signature_algorithms: ed25519, ecdsa_secp256r1_sha256, rsa_pss_rsae_sha256, rsa_pkcs1_sha256
        let sigAlgs: [UInt16] = [0x0807, 0x0403, 0x0804, 0x0401]
        var sigData = WireBytes.be16(UInt16(sigAlgs.count * 2))
        for a in sigAlgs { sigData.append(WireBytes.be16(a)) }
        exts.append(Self.tlsExtension(type: 0x000d, data: sigData))

        // 0x0010 ALPN: h2, http/1.1
        let alpnEntries = Data([0x02]) + Data("h2".utf8) + Data([0x08]) + Data("http/1.1".utf8)
        var alpnData = WireBytes.be16(UInt16(alpnEntries.count))
        alpnData.append(alpnEntries)
        exts.append(Self.tlsExtension(type: 0x0010, data: alpnData))

        // 0x002b supported_versions: TLS 1.3 (0x0304)
        exts.append(Self.tlsExtension(type: 0x002b, data: Data([0x02, 0x03, 0x04])))

        // 0x002d psk_key_exchange_modes: psk_dhe_ke (0x01)
        exts.append(Self.tlsExtension(type: 0x002d, data: Data([0x01, 0x01])))

        // 0x0033 key_share: x25519
        var ksEntry = Data([0x00, 0x1d])
        ksEntry.append(WireBytes.be16(UInt16(ephemeralPublicKey.count)))
        ksEntry.append(ephemeralPublicKey)
        var ksData = WireBytes.be16(UInt16(ksEntry.count))
        ksData.append(ksEntry)
        exts.append(Self.tlsExtension(type: 0x0033, data: ksData))

        body.append(WireBytes.be16(UInt16(exts.count)))
        body.append(exts)

        var handshake = Data([0x01]) // ClientHello
        handshake.append(UInt8((body.count >> 16) & 0xff))
        handshake.append(UInt8((body.count >> 8) & 0xff))
        handshake.append(UInt8(body.count & 0xff))
        handshake.append(body)
        return (handshake, sessionIdOffset)
    }

    private static func tlsExtension(type: UInt16, data: Data) -> Data {
        var out = WireBytes.be16(type)
        out.append(WireBytes.be16(UInt16(data.count)))
        out.append(data)
        return out
    }

    private func armHandshakeTimeout() {
        cancelHandshakeTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.state != .ready, self.state != .closed else { return }
            self.fail(ProxyError.dial("REALITY TLS 1.3 handshake timed out"))
        }
        handshakeTimeout = item
        queue.asyncAfter(deadline: .now() + handshakeSeconds, execute: item)
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
    }

    // MARK: - Receive & Record Processing

    private func receive(_ received: Data) {
        guard state != .closed else { return }
        if directRead {
            onData?(received)
            return
        }
        recordBuffer.append(received)
        guard recordBuffer.count <= 2 * 1024 * 1024 else {
            fail(ProxyError.bufferLimit); return
        }
        do {
            while recordBuffer.count >= 5 {
                let contentType = recordBuffer[recordBuffer.startIndex]
                let length = Int(recordBuffer[recordBuffer.startIndex + 3]) << 8 | Int(recordBuffer[recordBuffer.startIndex + 4])
                guard length <= 16_384 + 256 + 16 else {
                    throw ProxyError.malformed("TLS record exceeds maximum length")
                }
                guard recordBuffer.count >= 5 + length else { break }
                let header = Data(recordBuffer.prefix(5))
                let payload = Data(recordBuffer.dropFirst(5).prefix(length))
                recordBuffer.removeFirst(5 + length)

                try processRecord(contentType: contentType, header: header, payload: payload)
                if state == .closed { return }
                if directRead {
                    let rest = recordBuffer
                    recordBuffer.removeAll(keepingCapacity: false)
                    if !rest.isEmpty { onData?(rest) }
                    return
                }
            }
        } catch {
            fail(error)
        }
    }

    private func processRecord(contentType: UInt8, header: Data, payload: Data) throws {
        // Ignore middlebox compatibility ChangeCipherSpec (0x14)
        if contentType == 0x14 { return }
        if contentType == 0x15 {
            if payload.count >= 2 && payload[1] == 0 {
                tcpClosed(); return
            }
            throw ProxyError.dial("REALITY server sent TLS alert (\(payload.map { String(format: "%02x", $0) }.joined()))")
        }

        switch state {
        case .awaitingServerHello:
            guard contentType == 0x16 else { throw ProxyError.malformed("Expected TLS ServerHello record") }
            try handleServerHello(payload)

        case .awaitingServerFinished:
            guard contentType == 0x17 else { throw ProxyError.malformed("Expected encrypted TLS 1.3 handshake record") }
            guard var traffic = serverHandshakeTraffic else { throw ProxyError.malformed("Missing server handshake key") }
            let (inner, innerType) = try traffic.openRecord(header: header, ciphertextWithTag: payload)
            serverHandshakeTraffic = traffic
            if innerType == 0x15 {
                throw ProxyError.dial("REALITY server sent encrypted TLS alert")
            }
            guard innerType == 0x16 else { return }
            handshakeBuffer.append(inner)
            try processEncryptedHandshakeMessages()

        case .ready:
            guard contentType == 0x17 else { throw ProxyError.malformed("Unexpected TLS record type in application state") }
            guard var traffic = serverAppTraffic else { throw ProxyError.malformed("Missing server application key") }
            let (inner, innerType) = try traffic.openRecord(header: header, ciphertextWithTag: payload)
            serverAppTraffic = traffic
            switch innerType {
            case 0x17: // ApplicationData
                if !inner.isEmpty { onData?(inner) }
            case 0x16: // Post-handshake messages (e.g. NewSessionTicket)
                break
            case 0x15: // Alert
                if inner.count >= 2 && inner[1] == 0 { tcpClosed(); return }
                throw ProxyError.dial("TLS alert received after handshake")
            default:
                break
            }

        case .idle, .closed:
            break
        }
    }

    private func handleServerHello(_ recordPayload: Data) throws {
        guard recordPayload.count >= 4, recordPayload[0] == 0x02 else {
            throw ProxyError.malformed("Expected ServerHello handshake message")
        }
        let hsLen = (Int(recordPayload[1]) << 16) | (Int(recordPayload[2]) << 8) | Int(recordPayload[3])
        guard recordPayload.count >= 4 + hsLen else {
            throw ProxyError.malformed("Truncated ServerHello")
        }
        let shBytes = Data(recordPayload.prefix(4 + hsLen))
        // Parse ServerHello body
        var pos = 4
        guard pos + 2 + 32 + 1 <= shBytes.count else { throw ProxyError.malformed("Short ServerHello") }
        pos += 2 // legacy_version
        let serverRandom = Data(shBytes[pos..<(pos + 32)])
        // Reject HelloRetryRequest magic random
        let hrrMagic = Data([0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91,
                             0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C])
        if serverRandom == hrrMagic { throw ProxyError.unsupported("HelloRetryRequest is not supported") }
        pos += 32
        let sidLen = Int(shBytes[pos]); pos += 1
        guard pos + sidLen + 3 <= shBytes.count else { throw ProxyError.malformed("Short ServerHello session_id") }
        pos += sidLen
        let suiteRaw = (UInt16(shBytes[pos]) << 8) | UInt16(shBytes[pos + 1]); pos += 2
        pos += 1 // compression method
        guard let suite = TLS13CipherSuite(rawValue: suiteRaw) else {
            throw ProxyError.unsupported("Unsupported TLS 1.3 cipher suite 0x\(String(suiteRaw, radix: 16))")
        }
        cipherSuite = suite

        guard pos + 2 <= shBytes.count else { throw ProxyError.malformed("Missing ServerHello extensions") }
        let extTotal = (Int(shBytes[pos]) << 8) | Int(shBytes[pos + 1]); pos += 2
        guard pos + extTotal <= shBytes.count else { throw ProxyError.malformed("Truncated ServerHello extensions") }
        let extEnd = pos + extTotal

        var tls13Confirmed = false
        var serverKeyShareBytes: Data?
        while pos + 4 <= extEnd {
            let extType = (UInt16(shBytes[pos]) << 8) | UInt16(shBytes[pos + 1])
            let extLen = (Int(shBytes[pos + 2]) << 8) | Int(shBytes[pos + 3])
            pos += 4
            guard pos + extLen <= extEnd else { throw ProxyError.malformed("Truncated ServerHello extension") }
            let extBody = Data(shBytes[pos..<(pos + extLen)])
            pos += extLen
            if extType == 0x002b, extBody == Data([0x03, 0x04]) {
                tls13Confirmed = true
            } else if extType == 0x0033, extBody.count >= 4 {
                let group = (UInt16(extBody[0]) << 8) | UInt16(extBody[1])
                let klen = (Int(extBody[2]) << 8) | Int(extBody[3])
                if group == 0x001d, klen == 32, extBody.count >= 4 + 32 {
                    serverKeyShareBytes = Data(extBody[4..<(4 + 32)])
                }
            }
        }
        guard tls13Confirmed, let peerShare = serverKeyShareBytes, let eph = ephemeralPrivateKey else {
            throw ProxyError.malformed("ServerHello did not negotiate TLS 1.3 + X25519")
        }

        transcript.append(shBytes)

        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerShare)
        let shared = try eph.sharedSecretFromKeyAgreement(with: peerPub)
        let sharedData = shared.withUnsafeBytes { Data($0) }

        let hashLen = suite.hashLength
        let zeros = Data(count: hashLen)
        let earlySecret = suite.hkdfExtract(salt: zeros, ikm: zeros)
        let derived1 = suite.deriveSecret(secret: earlySecret, label: "derived", transcriptHash: suite.hash(Data()))
        handshakeSecret = suite.hkdfExtract(salt: derived1, ikm: sharedData)

        let chShHash = suite.hash(transcript)
        let cHsTraffic = suite.deriveSecret(secret: handshakeSecret, label: "c hs traffic", transcriptHash: chShHash)
        let sHsTraffic = suite.deriveSecret(secret: handshakeSecret, label: "s hs traffic", transcriptHash: chShHash)
        clientHandshakeTraffic = TLS13TrafficKey(suite: suite, trafficSecret: cHsTraffic)
        serverHandshakeTraffic = TLS13TrafficKey(suite: suite, trafficSecret: sHsTraffic)
        state = .awaitingServerFinished
    }

    private func processEncryptedHandshakeMessages() throws {
        while handshakeBuffer.count >= 4 {
            let msgType = handshakeBuffer[handshakeBuffer.startIndex]
            let msgLen = (Int(handshakeBuffer[handshakeBuffer.startIndex + 1]) << 16)
                       | (Int(handshakeBuffer[handshakeBuffer.startIndex + 2]) << 8)
                       | Int(handshakeBuffer[handshakeBuffer.startIndex + 3])
            guard handshakeBuffer.count >= 4 + msgLen else { break }
            let msgBytes = Data(handshakeBuffer.prefix(4 + msgLen))
            let body = Data(msgBytes.dropFirst(4))
            handshakeBuffer.removeFirst(4 + msgLen)

            switch msgType {
            case 0x08: // EncryptedExtensions
                transcript.append(msgBytes)

            case 0x0b: // Certificate
                try verifyRealityCertificate(body)
                certVerified = true
                transcript.append(msgBytes)

            case 0x0f: // CertificateVerify
                try verifyCertificateVerify(body)
                certVerifyVerified = true
                transcript.append(msgBytes)

            case 0x14: // Finished
                guard certVerified, certVerifyVerified else {
                    throw ProxyError.authentication
                }
                guard let sHs = serverHandshakeTraffic else { throw ProxyError.malformed("Missing server handshake key") }
                let finishedKey = cipherSuite.hkdfExpandLabel(secret: sHs.trafficSecret, label: "finished", context: Data(), length: cipherSuite.hashLength)
                let expectedVerify = cipherSuite.hmac(key: finishedKey, data: cipherSuite.hash(transcript))
                guard body == expectedVerify else { throw ProxyError.authentication }
                transcript.append(msgBytes)

                // Derive application traffic secrets
                let derived2 = cipherSuite.deriveSecret(secret: handshakeSecret, label: "derived", transcriptHash: cipherSuite.hash(Data()))
                let masterSecret = cipherSuite.hkdfExtract(salt: derived2, ikm: Data(count: cipherSuite.hashLength))
                let fullHash = cipherSuite.hash(transcript)
                let cAppSecret = cipherSuite.deriveSecret(secret: masterSecret, label: "c ap traffic", transcriptHash: fullHash)
                let sAppSecret = cipherSuite.deriveSecret(secret: masterSecret, label: "s ap traffic", transcriptHash: fullHash)
                clientAppTraffic = TLS13TrafficKey(suite: cipherSuite, trafficSecret: cAppSecret)
                serverAppTraffic = TLS13TrafficKey(suite: cipherSuite, trafficSecret: sAppSecret)

                // Send ChangeCipherSpec + Client Finished
                guard var cHs = clientHandshakeTraffic else { throw ProxyError.malformed("Missing client handshake key") }
                let cFinKey = cipherSuite.hkdfExpandLabel(secret: cHs.trafficSecret, label: "finished", context: Data(), length: cipherSuite.hashLength)
                let cVerify = cipherSuite.hmac(key: cFinKey, data: fullHash)
                var cFinMsg = Data([0x14, 0x00, 0x00, UInt8(cVerify.count)])
                cFinMsg.append(cVerify)
                let cFinRecord = try cHs.sealRecord(plaintext: cFinMsg, contentType: 0x16)
                clientHandshakeTraffic = cHs

                var flight = Data([0x14, 0x03, 0x03, 0x00, 0x01, 0x01])
                flight.append(cFinRecord)
                base.send(flight)

                cancelHandshakeTimeout()
                state = .ready
                onReady?()
                return

            default:
                transcript.append(msgBytes)
            }
        }
    }

    private func verifyRealityCertificate(_ body: Data) throws {
        guard let authKey else { throw ProxyError.authentication }
        // TLS 1.3 Certificate: context_len(1) + context + list_len(3) + [cert_len(3) + cert + ext_len(2) + ext]...
        var pos = 0
        guard pos < body.count else { throw ProxyError.malformed("Empty Certificate message") }
        let ctxLen = Int(body[pos]); pos += 1 + ctxLen
        guard pos + 3 <= body.count else { throw ProxyError.malformed("Truncated Certificate list") }
        let listLen = (Int(body[pos]) << 16) | (Int(body[pos + 1]) << 8) | Int(body[pos + 2]); pos += 3
        guard pos + listLen <= body.count, pos + 3 <= body.count else { throw ProxyError.malformed("Truncated Certificate entry") }
        let certLen = (Int(body[pos]) << 16) | (Int(body[pos + 1]) << 8) | Int(body[pos + 2]); pos += 3
        guard certLen > 0, pos + certLen <= body.count else { throw ProxyError.malformed("Invalid Certificate length") }
        let der = Data(body[pos..<(pos + certLen)])

        let (ed25519Pub, certSig) = try DERCertificate.extractEd25519AndSignature(der)
        let expectedMAC = Data(HMAC<SHA512>.authenticationCode(for: ed25519Pub, using: authKey))
        guard certSig == expectedMAC else {
            throw ProxyError.authentication
        }
        serverEd25519PublicKey = try Curve25519.Signing.PublicKey(rawRepresentation: ed25519Pub)
    }

    private func verifyCertificateVerify(_ body: Data) throws {
        guard let pubKey = serverEd25519PublicKey else { throw ProxyError.authentication }
        guard body.count >= 4 else { throw ProxyError.malformed("Short CertificateVerify") }
        let alg = (UInt16(body[0]) << 8) | UInt16(body[1])
        let sigLen = (Int(body[2]) << 8) | Int(body[3])
        guard alg == 0x0807, sigLen == 64, body.count == 4 + sigLen else {
            throw ProxyError.authentication
        }
        let signature = Data(body.dropFirst(4))
        var signedContent = Data(repeating: 0x20, count: 64)
        signedContent.append(Data("TLS 1.3, server CertificateVerify".utf8))
        signedContent.append(0x00)
        signedContent.append(cipherSuite.hash(transcript))
        guard pubKey.isValidSignature(signature, for: signedContent) else {
            throw ProxyError.authentication
        }
    }

    private func fail(_ error: Error) {
        guard state != .closed else { return }
        cancelHandshakeTimeout()
        onError?(error)
        close()
    }

    private func tcpClosed() {
        guard state != .closed else { return }
        if state != .ready {
            fail(ProxyError.dial("REALITY connection closed during TLS handshake"))
            return
        }
        close()
        onClose?()
    }
}

// MARK: - TLS 1.3 Crypto Helpers

enum TLS13CipherSuite: UInt16 {
    case aes128GCM = 0x1301
    case aes256GCM = 0x1302
    case chacha20Poly1305 = 0x1303

    var keyLength: Int { self == .aes128GCM ? 16 : 32 }
    var hashLength: Int { self == .aes256GCM ? 48 : 32 }

    func hash(_ data: Data) -> Data {
        switch self {
        case .aes256GCM: return Data(SHA384.hash(data: data))
        case .aes128GCM, .chacha20Poly1305: return Data(SHA256.hash(data: data))
        }
    }

    func hmac(key: Data, data: Data) -> Data {
        let sym = SymmetricKey(data: key)
        switch self {
        case .aes256GCM: return Data(HMAC<SHA384>.authenticationCode(for: data, using: sym))
        case .aes128GCM, .chacha20Poly1305: return Data(HMAC<SHA256>.authenticationCode(for: data, using: sym))
        }
    }

    func hkdfExtract(salt: Data, ikm: Data) -> Data {
        let sym = SymmetricKey(data: ikm)
        switch self {
        case .aes256GCM: return Data(HKDF<SHA384>.extract(inputKeyMaterial: sym, salt: salt))
        case .aes128GCM, .chacha20Poly1305: return Data(HKDF<SHA256>.extract(inputKeyMaterial: sym, salt: salt))
        }
    }

    func hkdfExpandLabel(secret: Data, label: String, context: Data, length: Int) -> Data {
        let fullLabel = Data(("tls13 " + label).utf8)
        var info = WireBytes.be16(UInt16(length))
        info.append(UInt8(fullLabel.count))
        info.append(fullLabel)
        info.append(UInt8(context.count))
        info.append(context)
        switch self {
        case .aes256GCM:
            let prk = HashedAuthenticationCode<SHA384>.self
            _ = prk
            return hkdfExpandSHA384(prk: secret, info: info, length: length)
        case .aes128GCM, .chacha20Poly1305:
            return hkdfExpandSHA256(prk: secret, info: info, length: length)
        }
    }

    func deriveSecret(secret: Data, label: String, transcriptHash: Data) -> Data {
        hkdfExpandLabel(secret: secret, label: label, context: transcriptHash, length: hashLength)
    }

    private func hkdfExpandSHA256(prk: Data, info: Data, length: Int) -> Data {
        var out = Data()
        var t = Data()
        var counter: UInt8 = 1
        let key = SymmetricKey(data: prk)
        while out.count < length {
            var input = t
            input.append(info)
            input.append(counter)
            t = Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
            out.append(t)
            counter &+= 1
        }
        return Data(out.prefix(length))
    }

    private func hkdfExpandSHA384(prk: Data, info: Data, length: Int) -> Data {
        var out = Data()
        var t = Data()
        var counter: UInt8 = 1
        let key = SymmetricKey(data: prk)
        while out.count < length {
            var input = t
            input.append(info)
            input.append(counter)
            t = Data(HMAC<SHA384>.authenticationCode(for: input, using: key))
            out.append(t)
            counter &+= 1
        }
        return Data(out.prefix(length))
    }
}

struct TLS13TrafficKey {
    let suite: TLS13CipherSuite
    let trafficSecret: Data
    let key: SymmetricKey
    let iv: Data
    var sequence: UInt64 = 0

    init(suite: TLS13CipherSuite, trafficSecret: Data) {
        self.suite = suite
        self.trafficSecret = trafficSecret
        self.key = SymmetricKey(data: suite.hkdfExpandLabel(secret: trafficSecret, label: "key", context: Data(), length: suite.keyLength))
        self.iv = suite.hkdfExpandLabel(secret: trafficSecret, label: "iv", context: Data(), length: 12)
    }

    private func nonce(for seq: UInt64) -> Data {
        var out = iv
        var be = seq.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            for i in 0..<8 {
                out[out.startIndex + 4 + i] ^= bytes[i]
            }
        }
        return out
    }

    mutating func sealRecord(plaintext: Data, contentType: UInt8) throws -> Data {
        guard sequence < UInt64.max else { throw ProxyError.nonceExhausted }
        var inner = plaintext
        inner.append(contentType)
        let recordLen = inner.count + 16
        var header = Data([0x17, 0x03, 0x03])
        header.append(WireBytes.be16(UInt16(recordLen)))
        let n = nonce(for: sequence)
        sequence += 1

        let ctAndTag: Data
        switch suite {
        case .aes128GCM, .aes256GCM:
            let sealed = try AES.GCM.seal(inner, using: key, nonce: AES.GCM.Nonce(data: n), authenticating: header)
            ctAndTag = sealed.ciphertext + sealed.tag
        case .chacha20Poly1305:
            let sealed = try ChaChaPoly.seal(inner, using: key, nonce: ChaChaPoly.Nonce(data: n), authenticating: header)
            ctAndTag = sealed.ciphertext + sealed.tag
        }
        return header + ctAndTag
    }

    mutating func openRecord(header: Data, ciphertextWithTag: Data) throws -> (Data, UInt8) {
        guard sequence < UInt64.max else { throw ProxyError.nonceExhausted }
        guard ciphertextWithTag.count >= 17 else { throw ProxyError.malformed("TLS 1.3 record too short") }
        let ct = Data(ciphertextWithTag.dropLast(16))
        let tag = Data(ciphertextWithTag.suffix(16))
        let n = nonce(for: sequence)
        sequence += 1

        let inner: Data
        switch suite {
        case .aes128GCM, .aes256GCM:
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: n), ciphertext: ct, tag: tag)
            inner = try AES.GCM.open(box, using: key, authenticating: header)
        case .chacha20Poly1305:
            let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: n), ciphertext: ct, tag: tag)
            inner = try ChaChaPoly.open(box, using: key, authenticating: header)
        }
        var end = inner.count
        while end > 0 && inner[inner.startIndex + end - 1] == 0 {
            end -= 1
        }
        guard end > 0 else { throw ProxyError.malformed("TLS 1.3 inner plaintext missing content type") }
        let contentType = inner[inner.startIndex + end - 1]
        let payload = Data(inner.prefix(end - 1))
        return (payload, contentType)
    }
}

// MARK: - Minimal ASN.1 DER X.509 Extractor for REALITY Ed25519 Cert

enum DERCertificate {
    private struct Element {
        let tag: UInt8
        let content: Data
        let nextIndex: Int
    }

    private static func readElement(_ data: Data, at offset: Int) throws -> Element {
        guard offset < data.count else { throw ProxyError.malformed("DER truncated") }
        let tag = data[data.startIndex + offset]
        var pos = offset + 1
        guard pos < data.count else { throw ProxyError.malformed("DER length truncated") }
        let firstLen = data[data.startIndex + pos]; pos += 1
        let length: Int
        if firstLen & 0x80 == 0 {
            length = Int(firstLen)
        } else {
            let count = Int(firstLen & 0x7f)
            guard count > 0, count <= 4, pos + count <= data.count else {
                throw ProxyError.malformed("DER invalid length")
            }
            var l = 0
            for _ in 0..<count {
                l = (l << 8) | Int(data[data.startIndex + pos])
                pos += 1
            }
            length = l
        }
        guard pos + length <= data.count else { throw ProxyError.malformed("DER content out of bounds") }
        let content = Data(data[(data.startIndex + pos)..<(data.startIndex + pos + length)])
        return Element(tag: tag, content: content, nextIndex: pos + length)
    }

    static func extractEd25519AndSignature(_ der: Data) throws -> (publicKey: Data, signature: Data) {
        let certSeq = try readElement(der, at: 0)
        guard certSeq.tag == 0x30 else { throw ProxyError.malformed("Certificate is not a SEQUENCE") }

        // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
        let tbs = try readElement(certSeq.content, at: 0)
        guard tbs.tag == 0x30 else { throw ProxyError.malformed("tbsCertificate is not a SEQUENCE") }
        let sigAlg = try readElement(certSeq.content, at: tbs.nextIndex)
        let sigBitStr = try readElement(certSeq.content, at: sigAlg.nextIndex)
        guard sigBitStr.tag == 0x03, sigBitStr.content.count == 65, sigBitStr.content[sigBitStr.content.startIndex] == 0x00 else {
            throw ProxyError.authentication
        }
        let signature = Data(sigBitStr.content.dropFirst(1))

        // Walk tbsCertificate fields to subjectPublicKeyInfo (index 6 with version, or 5 without)
        var pos = 0
        var elem = try readElement(tbs.content, at: pos)
        if elem.tag == 0xa0 { // optional [0] version
            pos = elem.nextIndex
            elem = try readElement(tbs.content, at: pos)
        }
        // Skip: serialNumber, signature, issuer, validity, subject (5 elements)
        for _ in 0..<5 {
            pos = elem.nextIndex
            elem = try readElement(tbs.content, at: pos)
        }
        // elem is now subjectPublicKeyInfo SEQUENCE { algorithm, subjectPublicKey }
        guard elem.tag == 0x30 else { throw ProxyError.malformed("subjectPublicKeyInfo is not a SEQUENCE") }
        let spkiAlg = try readElement(elem.content, at: 0)
        let spkiKey = try readElement(elem.content, at: spkiAlg.nextIndex)
        // Verify Ed25519 OID 1.3.101.112 (06 03 2b 65 70)
        let ed25519OID = Data([0x06, 0x03, 0x2b, 0x65, 0x70])
        guard spkiAlg.content.range(of: ed25519OID) != nil else {
            throw ProxyError.authentication
        }
        guard spkiKey.tag == 0x03, spkiKey.content.count == 33, spkiKey.content[spkiKey.content.startIndex] == 0x00 else {
            throw ProxyError.authentication
        }
        let pubKey = Data(spkiKey.content.dropFirst(1))
        return (pubKey, signature)
    }
}
#endif
