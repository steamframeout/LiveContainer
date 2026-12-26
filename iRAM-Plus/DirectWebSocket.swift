//
//  DirectWebSocket.swift
//  iRAM-Plus
//
//  A small HTTP/1.1 WebSocket client used when URLSession's own WebSocket
//  fails to connect. Unlike URLSession, it reports what the server answered.
//

import Foundation
#if canImport(Network)
import Network
#endif

enum DirectWebSocketError: LocalizedError, Equatable {
    case invalidURL
    case handshakeRejected(status: Int)
    case invalidHandshake
    case connectionClosed
    case protocolViolation(String)
    case connectionFailed(String)
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "The Anisette server address is not valid."
        case .handshakeRejected(let status): return "The Anisette server refused the connection (HTTP \(status))."
        case .invalidHandshake: return "The Anisette server sent an unreadable reply while connecting."
        case .connectionClosed: return "The Anisette server closed the connection early."
        case .protocolViolation(let reason): return "The Anisette server broke the WebSocket protocol: \(reason)."
        case .connectionFailed(let reason): return "Could not connect to the Anisette server: \(reason)"
        case .timedOut(let step): return "Timed out while \(step)."
        }
    }
}

/// Ordered bytes in both directions. `receive` returns nil at end of stream.
protocol ByteStream: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data?
    func close()
}

enum WebSocketCodec {
    struct Frame: Equatable {
        var isFinal: Bool
        var opcode: UInt8
        var payload: Data
    }

    static let maximumPayload = 4 * 1024 * 1024
    static let maximumHandshake = 64 * 1024

    static func handshakeRequest(host: String, path: String, key: String, userAgent: String) -> Data {
        Data([
            "GET \(path) HTTP/1.1",
            "Host: \(host)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(key)",
            "Sec-WebSocket-Version: 13",
            "User-Agent: \(userAgent)",
            "", ""
        ].joined(separator: "\r\n").utf8)
    }

    /// Returns nil until the whole header block has arrived.
    static func parseHandshake(_ buffer: Data) throws -> (status: Int, remainder: Data)? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            guard buffer.count <= maximumHandshake else { throw DirectWebSocketError.invalidHandshake }
            return nil
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        let statusLine = head.components(separatedBy: "\r\n").first ?? ""
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else {
            throw DirectWebSocketError.invalidHandshake
        }
        return (status, Data(buffer[end.upperBound...]))
    }

    static func encode(opcode: UInt8, payload: Data, mask: [UInt8]) -> Data {
        precondition(mask.count == 4)
        var frame = Data([0x80 | opcode])
        switch payload.count {
        case ..<126:
            frame.append(0x80 | UInt8(payload.count))
        case ...0xFFFF:
            frame.append(0x80 | 126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        default:
            frame.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xFF))
            }
        }
        frame.append(contentsOf: mask)
        frame.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        return frame
    }

    /// Removes and returns the first complete frame, or nil if more bytes are needed.
    static func decode(_ buffer: inout Data) throws -> Frame? {
        let bytes = [UInt8](buffer.prefix(14))
        guard bytes.count >= 2 else { return nil }
        guard bytes[0] & 0x70 == 0 else { throw DirectWebSocketError.protocolViolation("unexpected extension bits") }
        let masked = bytes[1] & 0x80 != 0
        var length = UInt64(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return nil }
            length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return nil }
            length = bytes[2..<10].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            offset = 10
        }
        guard length <= UInt64(maximumPayload) else { throw DirectWebSocketError.protocolViolation("message too large") }
        var mask: [UInt8] = []
        if masked {
            guard bytes.count >= offset + 4 else { return nil }
            mask = Array(bytes[offset..<(offset + 4)])
            offset += 4
        }
        let total = offset + Int(length)
        guard buffer.count >= total else { return nil }
        let start = buffer.startIndex + offset
        var payload = Data(buffer[start..<(start + Int(length))])
        if masked { payload = Data(payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }) }
        buffer = Data(buffer.dropFirst(total))
        return Frame(isFinal: bytes[0] & 0x80 != 0, opcode: bytes[0] & 0x0F, payload: payload)
    }
}

/// Used by one provisioning run at a time, so calls never overlap.
final class DirectWebSocket: @unchecked Sendable {
    private let stream: any ByteStream
    private var buffer = Data()

    init(stream: any ByteStream) { self.stream = stream }

    func open(host: String, path: String, userAgent: String) async throws {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try await stream.send(WebSocketCodec.handshakeRequest(host: host, path: path, key: key, userAgent: userAgent))
        while true {
            if let (status, remainder) = try WebSocketCodec.parseHandshake(buffer) {
                guard status == 101 else { throw DirectWebSocketError.handshakeRejected(status: status) }
                buffer = remainder
                return
            }
            guard let chunk = try await stream.receive() else { throw DirectWebSocketError.connectionClosed }
            buffer.append(chunk)
        }
    }

    func send(text: String) async throws { try await send(opcode: 0x1, payload: Data(text.utf8)) }

    func receiveMessage() async throws -> Data {
        var message = Data()
        while true {
            while let frame = try WebSocketCodec.decode(&buffer) {
                switch frame.opcode {
                case 0x0, 0x1, 0x2:
                    message.append(frame.payload)
                    guard message.count <= WebSocketCodec.maximumPayload else {
                        throw DirectWebSocketError.protocolViolation("message too large")
                    }
                    if frame.isFinal { return message }
                case 0x8: throw DirectWebSocketError.connectionClosed
                case 0x9: try await send(opcode: 0xA, payload: frame.payload)
                case 0xA: break
                default: throw DirectWebSocketError.protocolViolation("unknown frame type \(frame.opcode)")
                }
            }
            guard let chunk = try await stream.receive() else { throw DirectWebSocketError.connectionClosed }
            buffer.append(chunk)
        }
    }

    func close() { stream.close() }

    private func send(opcode: UInt8, payload: Data) async throws {
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        try await stream.send(WebSocketCodec.encode(opcode: opcode, payload: payload, mask: mask))
    }
}

#if canImport(Network)
/// TCP or TLS through Network.framework, limited to HTTP/1.1 so the upgrade is always possible.
/// Certificate checks stay at the system defaults.
final class NetworkByteStream: ByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "iram-plus.anisette.socket")

    init(host: String, port: UInt16, secure: Bool) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw DirectWebSocketError.invalidURL }
        let parameters: NWParameters
        if secure {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            parameters = NWParameters(tls: tls)
        } else {
            parameters = .tcp
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    }

    func start() async throws {
        let once = ResumeOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() {
                        continuation.resume(throwing: DirectWebSocketError.connectionFailed(error.localizedDescription))
                    }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: DirectWebSocketError.connectionClosed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: isComplete ? nil : Data())
                }
            }
        }
    }

    func close() { connection.cancel() }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
#endif
