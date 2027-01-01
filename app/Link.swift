import Foundation
import Network
import Security

/// A connection carrying frames: 1 byte type, 4 byte length, payload.
class PhoneLink {
    fileprivate func write(_ frame: Data, isAudio: Bool) { fatalError("abstract") }
    /// Blocks until `count` bytes arrive, or returns nil when the connection ends.
    fileprivate func read(_ count: Int, limit: TimeInterval? = nil) -> Data? { fatalError("abstract") }
    func disconnect() { fatalError("abstract") }

    func send(_ type: Character, _ payload: Data) {
        var frame = Data([type.asciiValue!])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        write(frame, isAudio: type == "A")
    }

    private func frame(limit: TimeInterval? = nil) -> (Character, Data)? {
        guard let header = read(5, limit: limit) else { return nil }
        let length = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
        guard length <= 65536, let payload = length == 0 ? Data() : read(length, limit: limit) else { return nil }
        return (Character(UnicodeScalar(header[header.startIndex])), payload)
    }

    /// The version of the helper that answers, or nil if none does.
    func greeting() -> String? {
        guard let (type, payload) = frame(limit: 3), type == "S" else { return nil }
        let text = String(decoding: payload, as: UTF8.self)
        return text.hasPrefix("HELLO ") ? String(text.dropFirst(6)) : nil
    }

    func receive(_ handle: (Character, Data) -> Void) {
        while let (type, payload) = frame() { handle(type, payload) }
    }
}

/// Reaches the phone through adb, which listens on this Mac.
final class DebuggingLink: PhoneLink {
    private let socket: Int32
    private let queue = DispatchQueue(label: "phone-send")

    init(port: UInt16) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        socket = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            close(descriptor)
            throw CallError(message: "Cannot reach the phone")
        }
        var on: Int32 = 1
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        close(socket)
    }

    override fileprivate func write(_ frame: Data, isAudio: Bool) {
        // Keeps this object, and so the open socket, until everything queued is sent.
        queue.async { [self] in
            frame.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.write(socket, bytes.baseAddress! + sent, bytes.count - sent)
                    if count <= 0 { return }
                    sent += count
                }
            }
        }
    }

    override fileprivate func read(_ count: Int, limit: TimeInterval?) -> Data? {
        var timeout = timeval(tv_sec: Int(limit ?? 0), tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data(count: count)
        var received = 0
        while received < count {
            let n = data.withUnsafeMutableBytes { recv(socket, $0.baseAddress! + received, count - received, 0) }
            if n <= 0 { return nil }
            received += n
        }
        return data
    }

    override func disconnect() {
        shutdown(socket, SHUT_RDWR)
    }
}

/// Reaches the phone directly over Wi-Fi with TLS 1.3, accepting only the paired phone's certificate.
final class PrivateLink: PhoneLink {
    private let connection: NWConnection
    private let lock = NSLock()
    private var unsent = 0

    /// `endpoint` can be a Bonjour service, whose current address macOS then looks up.
    init(endpoint: NWEndpoint, pairing: Pairing) throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try pairing.identity())
        let expected = pairing.phoneCertificate
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            done(chain?.first.map { SecCertificateCopyData($0) as Data } == expected)
        }, .global())
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVoice
        // The phone only listens on IPv4.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        connection = NWConnection(to: endpoint, using: parameters)
        super.init()

        let settled = DispatchSemaphore(value: 0)
        var ready = false
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready = true
                settled.signal()
            case .waiting, .failed, .cancelled: settled.signal()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "private-link"))
        let answered = settled.wait(timeout: .now() + 4) == .success
        if !answered || !ready {
            connection.cancel()
            throw CallError(message: "Private link not reachable")
        }
        connection.stateUpdateHandler = nil
    }

    convenience init(address: String, pairing: Pairing) throws {
        try self.init(endpoint: .hostPort(host: .init(address), port: .init(rawValue: pairing.port)!), pairing: pairing)
    }

    /// The phone's address on this connection, such as 192.168.1.6.
    var address: String? {
        guard case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint, case .ipv4(let ip) = host else { return nil }
        return ip.rawValue.map(String.init).joined(separator: ".")
    }

    override fileprivate func write(_ frame: Data, isAudio: Bool) {
        let accepted = lock.withLock {
            // Drop sound rather than let it queue up and arrive late.
            if isAudio, unsent > 16000 { return false }
            unsent += frame.count
            return true
        }
        guard accepted else { return }
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.unsent -= frame.count }
        })
    }

    override fileprivate func read(_ count: Int, limit: TimeInterval?) -> Data? {
        let done = DispatchSemaphore(value: 0)
        var result: Data?
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            result = data
            done.signal()
        }
        if let limit, done.wait(timeout: .now() + limit) == .timedOut {
            disconnect()
            done.wait()
            return nil
        } else if limit == nil {
            done.wait()
        }
        return result?.count == count ? result : nil
    }

    override func disconnect() {
        connection.cancel()
    }
}
