//
//  ResilientAnisetteProvider.swift
//  iRAM-Plus
//
//  Talks to one v3 Anisette server. Provisioning tries URLSession's WebSocket
//  first and a direct HTTP/1.1 WebSocket second.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import AnisetteKit

typealias AnisetteLogger = @Sendable (String) async -> Void

enum AnisetteFetchError: LocalizedError {
    case savedDeviceRejected(String)
    case unexpectedReply(String)
    case allServersFailed([String])

    var errorDescription: String? {
        switch self {
        case .savedDeviceRejected(let reason): return "The server no longer accepts the saved device data (\(reason))."
        case .unexpectedReply(let reason): return "The Anisette server sent an unexpected reply: \(reason)"
        case .allServersFailed(let failures):
            return "Every Anisette server failed. Check your connection, or turn off any VPN or ad blocker and try again.\n\n"
                + failures.joined(separator: "\n")
        }
    }
}

func withDeadline<T: Sendable>(
    _ seconds: Double,
    step: String,
    onTimeout: @escaping @Sendable () -> Void = {},
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            onTimeout()
            throw DirectWebSocketError.timedOut(step)
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}

protocol ProvisioningChannel: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> Data
    func close()
}

struct DirectChannel: ProvisioningChannel {
    let socket: DirectWebSocket
    func send(_ text: String) async throws { try await socket.send(text: text) }
    func receive() async throws -> Data { try await socket.receiveMessage() }
    func close() { socket.close() }
}

#if canImport(Darwin)
final class SystemChannel: ProvisioningChannel, @unchecked Sendable {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        task = session.webSocketTask(with: url)
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        @unknown default: throw AnisetteFetchError.unexpectedReply("unknown message type")
        }
    }
    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
#endif

/// Remembers which connection method worked, so repeated setups don't wait for the other one to fail again.
final class ChannelMemory: @unchecked Sendable {
    static let shared = ChannelMemory()
    private let lock = NSLock()
    private var lastWorking: String?

    func worked(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        lastWorking = name
    }

    func ordered(_ factories: [(name: String, make: ResilientAnisetteProvider.ChannelFactory)]) -> [(name: String, make: ResilientAnisetteProvider.ChannelFactory)] {
        lock.lock()
        defer { lock.unlock() }
        return factories.filter { $0.name == lastWorking } + factories.filter { $0.name != lastWorking }
    }
}

final class ResilientAnisetteProvider: AnisetteDataProvider, @unchecked Sendable {
    typealias ChannelFactory = @Sendable (URL) async throws -> any ProvisioningChannel

    static let stepTimeout = 20.0

    let requiresLocalLibraries = false
    private let server: String
    private let log: AnisetteLogger
    private let factories: [(name: String, make: ChannelFactory)]
    private let lock = NSLock()
    private var channels: [UInt32: any ProvisioningChannel] = [:]
    private var nextSession: UInt32 = 0

    init(server: String, log: @escaping AnisetteLogger, factories: [(name: String, make: ChannelFactory)]? = nil) {
        self.server = AnisetteServerOrder.clean(server)
        self.log = log
        self.factories = factories ?? Self.defaultFactories
    }

    static var defaultFactories: [(name: String, make: ChannelFactory)] {
        #if canImport(Darwin)
        return [
            ("system WebSocket", { SystemChannel(url: $0) }),
            ("direct WebSocket", { url in
                guard let host = url.host, let port = UInt16(exactly: url.port ?? (url.scheme == "ws" ? 80 : 443)) else {
                    throw DirectWebSocketError.invalidURL
                }
                let stream = try NetworkByteStream(host: host, port: port, secure: url.scheme != "ws")
                return try await withDeadline(stepTimeout, step: "connecting", onTimeout: { stream.close() }) {
                    do {
                        try await stream.start()
                        let socket = DirectWebSocket(stream: stream)
                        try await socket.open(
                            host: url.port.map { "\(host):\($0)" } ?? host,
                            path: url.path,
                            userAgent: "iRAM-Plus"
                        )
                        return DirectChannel(socket: socket)
                    } catch {
                        stream.close()
                        throw error
                    }
                }
            })
        ]
        #else
        return []
        #endif
    }

    // MARK: Provisioning

    func startProvision(libDir: String, provisioningDir: String, identifier: [UInt8], spim: [UInt8]) async throws -> (cpim: Data, session: UInt32) {
        guard var components = URLComponents(string: server + "/v3/provisioning_session") else { throw DirectWebSocketError.invalidURL }
        components.scheme = components.scheme?.lowercased() == "http" ? "ws" : "wss"
        guard let url = components.url, url.host != nil else { throw DirectWebSocketError.invalidURL }

        let identifierHex = identifier.map { String(format: "%02x", $0) }.joined()
        var lastError: Error = DirectWebSocketError.connectionClosed
        for factory in ChannelMemory.shared.ordered(factories) {
            try Task.checkCancellation()
            var opened: (any ProvisioningChannel)?
            do {
                let channel = try await factory.make(url)
                opened = channel
                let cpim = try await begin(channel, identifier: identifierHex, spim: Data(spim).base64EncodedString())
                ChannelMemory.shared.worked(factory.name)
                return (cpim, store(channel))
            } catch {
                opened?.close()
                lastError = error
                await log("  \(factory.name) failed: \(error.localizedDescription)\n")
            }
        }
        throw lastError
    }

    func endProvision(libDir: String, provisioningDir: String, identifier: [UInt8], session: UInt32, ptm: [UInt8], tk: [UInt8]) async throws -> Data {
        guard let channel = take(session) else { throw DirectWebSocketError.connectionClosed }
        defer { channel.close() }
        try await send(["ptm": Data(ptm).base64EncodedString(), "tk": Data(tk).base64EncodedString()], on: channel)
        let reply = try await nextReply(on: channel)
        guard reply.result == "ProvisioningSuccess",
              let encoded = reply.body["adi_pb"] as? String,
              let blob = Data(base64Encoded: encoded), !blob.isEmpty else {
            throw AnisetteFetchError.unexpectedReply(reply.summary)
        }
        return blob
    }

    private func begin(_ channel: any ProvisioningChannel, identifier: String, spim: String) async throws -> Data {
        while true {
            let reply = try await nextReply(on: channel)
            switch reply.result {
            case "GiveIdentifier": try await send(["identifier": identifier], on: channel)
            case "GiveStartProvisioningData": try await send(["spim": spim], on: channel)
            case "GiveEndProvisioningData":
                guard let encoded = reply.body["cpim"] as? String, let cpim = Data(base64Encoded: encoded) else {
                    throw AnisetteFetchError.unexpectedReply("missing cpim")
                }
                return cpim
            default: throw AnisetteFetchError.unexpectedReply(reply.summary)
            }
        }
    }

    private struct Reply {
        let result: String
        let body: [String: Any]
        var summary: String { (body["message"] as? String).map { "\(result): \($0)" } ?? result }
    }

    private func nextReply(on channel: any ProvisioningChannel) async throws -> Reply {
        let data = try await withDeadline(Self.stepTimeout, step: "waiting for the Anisette server", onTimeout: { channel.close() }) {
            try await channel.receive()
        }
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = body["result"] as? String else {
            throw AnisetteFetchError.unexpectedReply("not a provisioning message")
        }
        return Reply(result: result, body: body)
    }

    private func send(_ message: [String: String], on channel: any ProvisioningChannel) async throws {
        try await channel.send(String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    }

    private func store(_ channel: any ProvisioningChannel) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        nextSession += 1
        channels[nextSession] = channel
        return nextSession
    }

    private func take(_ session: UInt32) -> (any ProvisioningChannel)? {
        lock.lock()
        defer { lock.unlock() }
        return channels.removeValue(forKey: session)
    }

    /// Closes a session left open when Apple refuses the middle step.
    func closeAll() {
        lock.lock()
        let open = Array(channels.values)
        channels.removeAll()
        lock.unlock()
        open.forEach { $0.close() }
    }

    // MARK: Headers

    func getAnisetteHeaders(libDir: String, provisioningDir: String, identifier: [UInt8], adiPb: [UInt8]) async throws -> AnisetteDataResponse {
        guard let url = URL(string: server + "/v3/get_headers") else { throw DirectWebSocketError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.stepTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": identifier.map { String(format: "%02x", $0) }.joined(),
            "adi_pb": Data(adiPb).base64EncodedString()
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let result = body?["result"] as? String, result == "GetHeadersError" {
            throw AnisetteFetchError.savedDeviceRejected((body?["message"] as? String) ?? result)
        }
        guard status == 200, let body else { throw AnisetteFetchError.unexpectedReply("HTTP \(status)") }
        return try AnisetteDataResponse(from: body.compactMapValues { $0 as? String })
    }

    static func serverDescription(_ server: String) async -> (clientInfo: String, userAgent: String)? {
        guard let url = URL(string: AnisetteServerOrder.clean(server) + "/v3/client_info") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let clientInfo = body["client_info"] as? String else { return nil }
        return (clientInfo, body["user_agent"] as? String ?? "")
    }
}
