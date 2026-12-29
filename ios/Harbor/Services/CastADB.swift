import Foundation
import Network
import Security

/// The parts of Android Debug Bridge needed to run shell commands on an Android TV over the local network.
struct CastADBPacket: Equatable, Sendable {
    static let connect: UInt32 = 0x4e58_4e43 // CNXN
    static let auth: UInt32 = 0x4854_5541 // AUTH
    static let open: UInt32 = 0x4e45_504f // OPEN
    static let okay: UInt32 = 0x5941_4b4f // OKAY
    static let write: UInt32 = 0x4554_5257 // WRTE
    static let close: UInt32 = 0x4553_4c43 // CLSE
    static let headerLength = 24
    static let maximumPayload = 1_048_576

    let command: UInt32
    let arg0: UInt32
    let arg1: UInt32
    var payload = Data()

    var encoded: Data {
        let checksum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        var data = Data()
        for word in [command, arg0, arg1, UInt32(payload.count), checksum, command ^ 0xffff_ffff] {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(payload)
        return data
    }

    /// The packet named by a 24-byte header, still without its payload, and the payload's length.
    static func header(_ data: Data) throws -> (packet: CastADBPacket, length: Int) {
        let bytes = [UInt8](data)
        guard bytes.count == headerLength else { throw CastProtocolError.transport }
        let words = stride(from: 0, to: headerLength, by: 4).map { offset in
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
        }
        guard words[5] == words[0] ^ 0xffff_ffff, words[3] <= UInt32(maximumPayload) else { throw CastProtocolError.transport }
        return (CastADBPacket(command: words[0], arg0: words[1], arg1: words[2]), Int(words[3]))
    }
}

/// Harbor's ADB identity on this device. The TV asks the person once whether to trust it.
struct CastADBKey: @unchecked Sendable {
    let privateKey: SecKey

    private static let tag = Data("site.harbor.iphone.cast.adb".utf8)

    /// The saved key, or a new one. When the keychain cannot keep it, the key lasts for this run and the TV asks again.
    static func loadOrCreate() throws -> CastADBKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() {
            return CastADBKey(privateKey: item as! SecKey)
        }
        if let kept = try? create(permanent: true) { return kept }
        return try create(permanent: false)
    }

    static func create(permanent: Bool) throws -> CastADBKey {
        var privateAttributes: [String: Any] = [kSecAttrIsPermanent as String: permanent]
        if permanent {
            privateAttributes[kSecAttrApplicationTag as String] = tag
            privateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecPrivateKeyAttrs as String: privateAttributes
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw CastProtocolError.adbNotAuthorized }
        return CastADBKey(privateKey: key)
    }

    /// ADB signs the device's 20-byte token as if it were already a SHA-1 digest.
    func signature(for token: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureDigestPKCS1v15SHA1, token as CFData, &error) else {
            throw CastProtocolError.adbNotAuthorized
        }
        return signature as Data
    }

    /// The public key as `adbkey.pub` writes it, which is what the TV stores when the person accepts it.
    func publicKeyLine() throws -> Data {
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let der = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let parts = CastADBKey.rsaComponents(der: der) else { throw CastProtocolError.adbNotAuthorized }
        let encoded = CastADBKey.androidPublicKey(modulus: parts.modulus, exponent: parts.exponent).base64EncodedString()
        return Data((encoded + " harbor@iphone\0").utf8)
    }

    /// Modulus and exponent of a PKCS#1 `RSAPublicKey`: a sequence of two integers.
    static func rsaComponents(der: Data) -> (modulus: [UInt8], exponent: UInt32)? {
        var bytes = [UInt8](der)[...]
        func element(_ tag: UInt8) -> ArraySlice<UInt8>? {
            guard bytes.popFirst() == tag, let first = bytes.popFirst() else { return nil }
            var length = Int(first)
            if first & 0x80 != 0 {
                let count = Int(first & 0x7f)
                guard (1...2).contains(count), bytes.count >= count else { return nil }
                length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                bytes = bytes.dropFirst(count)
            }
            guard bytes.count >= length else { return nil }
            let body = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return body
        }
        guard let sequence = element(0x30) else { return nil }
        bytes = sequence
        guard let rawModulus = element(0x02), let rawExponent = element(0x02) else { return nil }
        // DER adds a leading zero to keep a large integer positive.
        let modulus = Array(rawModulus.drop(while: { $0 == 0 }))
        guard modulus.count == 256, rawExponent.count <= 4 else { return nil }
        return (modulus, rawExponent.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
    }

    /// Android's `RSAPublicKey` struct: word count, -1/n[0] mod 2^32, n, R^2 mod n (R = 2^2048) and e, all little-endian.
    static func androidPublicKey(modulus: [UInt8], exponent: UInt32) -> Data {
        let count = modulus.count / 4
        let n: [UInt32] = (0..<count).map { index in
            let offset = modulus.count - 4 * (index + 1)
            return modulus[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        var inverse: UInt32 = 1
        for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
        var rr = [UInt32](repeating: 0, count: count)
        rr[0] = 1
        for _ in 0..<(count * 64) { double(&rr, modulo: n) }
        var data = Data()
        var words: [UInt32] = [UInt32(count), 0 &- inverse]
        words += n
        words += rr
        words.append(exponent)
        for word in words {
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func double(_ value: inout [UInt32], modulo modulus: [UInt32]) {
        var carry: UInt32 = 0
        for index in value.indices {
            let next = value[index] >> 31
            value[index] = value[index] << 1 | carry
            carry = next
        }
        if carry == 0, let top = value.indices.reversed().first(where: { value[$0] != modulus[$0] }), value[top] < modulus[top] {
            return
        }
        var borrow: UInt32 = 0
        for index in value.indices {
            let (difference, first) = value[index].subtractingReportingOverflow(modulus[index])
            let (result, second) = difference.subtractingReportingOverflow(borrow)
            value[index] = result
            borrow = first || second ? 1 : 0
        }
    }
}

/// The byte stream an ADB connection runs on. The app uses `CastADBTCPStream`; tests script one.
protocol CastADBStream: Sendable {
    func send(_ data: Data) async throws
    /// Exactly `count` bytes, or a throw if the device closes or stays silent for `timeout` seconds.
    func receive(count: Int, timeout: TimeInterval) async throws -> Data
    func close()
}

/// One ADB connection. Commands run one at a time, each on a stream of its own.
actor CastADBClient {
    private let stream: CastADBStream
    private let key: CastADBKey
    private var nextID: UInt32 = 1
    private var tail: Task<Void, Never>?

    init(stream: CastADBStream, key: CastADBKey) {
        self.stream = stream
        self.key = key
    }

    nonisolated func close() {
        stream.close()
    }

    /// Signs the device's token. A TV that does not know the key yet shows its prompt, and waits `approvalTimeout` seconds.
    func connect(approvalTimeout: TimeInterval = 60) async throws {
        try await send(CastADBPacket(command: CastADBPacket.connect, arg0: 0x0100_0000, arg1: 4096, payload: Data("host::harbor\0".utf8)))
        var signed = false
        var offered = false
        var timeout: TimeInterval = 10
        while true {
            let packet: CastADBPacket
            do {
                packet = try await receive(timeout: timeout)
            } catch {
                throw offered ? CastProtocolError.adbNotAuthorized : CastProtocolError.transport
            }
            if packet.command == CastADBPacket.connect { return }
            guard packet.command == CastADBPacket.auth, packet.arg0 == 1 else { throw CastProtocolError.transport }
            if !signed {
                signed = true
                try await send(CastADBPacket(command: CastADBPacket.auth, arg0: 2, arg1: 0, payload: try key.signature(for: packet.payload)))
            } else if !offered {
                offered = true
                timeout = approvalTimeout
                try await send(CastADBPacket(command: CastADBPacket.auth, arg0: 3, arg1: 0, payload: try key.publicKeyLine()))
            } else {
                throw CastProtocolError.adbNotAuthorized
            }
        }
    }

    /// Runs one shell command and returns what it printed.
    @discardableResult
    func shell(_ command: String, timeout: TimeInterval = 10) async throws -> String {
        let previous = tail
        let result = Task<String, Error> {
            await previous?.value
            return try await self.run(command, timeout: timeout)
        }
        tail = Task { _ = try? await result.value }
        return try await result.value
    }

    private func run(_ command: String, timeout: TimeInterval) async throws -> String {
        let local = nextID
        nextID += 1
        try await send(CastADBPacket(command: CastADBPacket.open, arg0: local, arg1: 0, payload: Data("shell:\(command)\0".utf8)))
        var output = Data()
        while true {
            let packet = try await receive(timeout: timeout)
            // A late packet of an earlier stream carries its number, not this one.
            guard packet.arg1 == local else { continue }
            switch packet.command {
            case CastADBPacket.write:
                output.append(packet.payload)
                guard output.count <= 4 * CastADBPacket.maximumPayload else { throw CastProtocolError.transport }
                try await send(CastADBPacket(command: CastADBPacket.okay, arg0: local, arg1: packet.arg0))
            case CastADBPacket.close:
                if packet.arg0 != 0 {
                    try await send(CastADBPacket(command: CastADBPacket.close, arg0: local, arg1: packet.arg0))
                }
                return String(decoding: output, as: UTF8.self)
            default:
                break
            }
        }
    }

    private func send(_ packet: CastADBPacket) async throws {
        try await stream.send(packet.encoded)
    }

    private func receive(timeout: TimeInterval) async throws -> CastADBPacket {
        let header = try CastADBPacket.header(try await stream.receive(count: CastADBPacket.headerLength, timeout: timeout))
        var packet = header.packet
        if header.length > 0 {
            packet.payload = try await stream.receive(count: header.length, timeout: timeout)
        }
        return packet
    }
}

/// The real `CastADBStream`: plain TCP to the TV's debugging port through `NWConnection`.
final class CastADBTCPStream: CastADBStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "site.harbor.cast.adb")
    /// Touched only on `queue`.
    private var ready: CheckedContinuation<Void, Error>?

    static func open(host: String, port: UInt16, timeout: TimeInterval = 5) async throws -> CastADBTCPStream {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw CastProtocolError.invalidURL }
        let stream = CastADBTCPStream(connection: NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp))
        try await stream.start(timeout: timeout)
        return stream
    }

    private init(connection: NWConnection) {
        self.connection = connection
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error == nil {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: CastProtocolError.transport)
                }
            })
        }
    }

    func receive(count: Int, timeout: TimeInterval) async throws -> Data {
        // Cancelling the connection is what ends a receive that the device never answers.
        let watchdog = Task { [connection] in
            try await Task.sleep(for: .seconds(timeout))
            connection.cancel()
        }
        defer { watchdog.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: CastProtocolError.transport)
                }
            }
        }
    }

    func close() {
        connection.cancel()
    }

    private func start(timeout: TimeInterval) async throws {
        let watchdog = Task { [connection] in
            try await Task.sleep(for: .seconds(timeout))
            connection.cancel()
        }
        defer { watchdog.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.ready = continuation
                self.connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.ready?.resume()
                        self.ready = nil
                    case .failed, .cancelled:
                        self.ready?.resume(throwing: CastProtocolError.transport)
                        self.ready = nil
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }
}
