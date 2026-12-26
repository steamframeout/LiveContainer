//
//  Shared.swift
//  iRAM-Plus
//
//  SideSign / AnisetteKit integration.
//

import SwiftUI
import SideSign
import AnisetteKit

class AlertHelper<T>: ObservableObject {
    @Published var show = false
    private var result: T?
    private var continuation: CheckedContinuation<Void, Never>?

    func open() async -> T? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            Task { @MainActor [weak self] in self?.show = true }
        }
        return result
    }

    func close(result: T?) {
        if let continuation {
            self.result = result
            continuation.resume()
            self.continuation = nil
        }
        DispatchQueue.main.async { self.show = false }
    }
}

typealias YesNoHelper = AlertHelper<Bool>

class InputHelper: AlertHelper<String> {
    @Published var initVal = ""
    func open(initVal: String) async -> String? {
        self.initVal = initVal
        return await super.open()
    }
    override func open() async -> String? {
        initVal = ""
        return await super.open()
    }
}

extension String: @retroactive Error {}
extension String: @retroactive LocalizedError {
    public var errorDescription: String? { self }
    var loc: String { self }
    func localizeWithFormat(_ arguments: CVarArg...) -> String {
        String.localizedStringWithFormat(self.loc, arguments)
    }
}

class SharedModel: ObservableObject {
    @Published var isLogin = false
    @AppStorage("AnisetteServer") var anisetteServerURL = AnisetteServerOrder.defaultServer
    /// Empty means "choose automatically", which matches the description to the server.
    @AppStorage("AnisetteClientInfo") var anisetteClientInfo = ""
    @AppStorage("AnisetteUA") var anisetteUA = ""
    var session: Session?
    var account: Account?
    var team: Team?
}

/// Everything needed to reuse a provisioned device: the server that made it and how it was described to Apple.
struct AnisetteProvisioning: Codable {
    var server: String
    var selectedServer: String
    var clientInfo: String
    var userAgent: String
    var routingInfo: String?

    private static let key = "AnisetteProvisioning"

    static var saved: AnisetteProvisioning? {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}

class DataManager {
    static let shared = DataManager()
    let model = SharedModel()

    static func fetchAnisetteData(
        excluding failedServers: Set<String> = [],
        logger: @escaping AnisetteLogger = { _ in }
    ) async throws -> AnisetteData {
        let selected = AnisetteServerOrder.clean(DataManager.shared.model.anisetteServerURL)
        let saved = AnisetteProvisioning.saved
        let servers = AnisetteServerOrder.candidates(
            selected: selected,
            lastWorking: saved?.server,
            selectedWhenItWorked: saved?.selectedServer,
            excluding: failedServers
        )
        var failures: [String] = []
        for server in servers {
            try Task.checkCancellation()
            await logger("Anisette URL: \(server)\n")
            do {
                let data = try await fetch(from: server, selected: selected, logger: logger)
                await logger("Successfully fetched Anisette data\n")
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                failures.append("\(URL(string: server)?.host ?? server): \(error.localizedDescription)")
                await logger("  Failed: \(error.localizedDescription)\n")
            }
        }
        throw AnisetteFetchError.allServersFailed(failures)
    }

    /// Forgets the current device identity, so the next fetch makes a new one.
    static func discardIdentity() {
        Keychain.shared.identifier = nil
        Keychain.shared.adiPb = nil
        AnisetteProvisioning.saved = nil
    }

    /// Anisette codes expire within about a minute, so refresh them before each group of requests.
    static func freshSession() async throws -> Session {
        guard var session = DataManager.shared.model.session else { throw "Please Login First" }
        session.anisetteData = try await fetchAnisetteData()
        DataManager.shared.model.session = session
        return session
    }

    /// Apple's setup endpoint answers 503 now and then whichever server is used, so wait briefly and ask again.
    private static func provision(
        _ client: AnisetteClient,
        identifier: UUID,
        headers: AnisetteRequestHeaders,
        provider: ResilientAnisetteProvider,
        logger: @escaping AnisetteLogger
    ) async throws -> (headers: [String: String], newBlob: Data?) {
        var attempt = 1
        while true {
            do {
                return try await client.getAnisetteData(
                    identifier: identifier,
                    storage: .memory(existingBlob: nil),
                    headers: headers
                )
            } catch AnisetteKit.AnisetteError.httpError(let status, _) where status == 503 && attempt < 3 {
                provider.closeAll()
                await logger("  Apple is busy (HTTP 503). Trying again...\n")
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
                attempt += 1
            }
        }
    }

    private static func fetch(from server: String, selected: String, logger: @escaping AnisetteLogger) async throws -> AnisetteData {
        guard let url = URL(string: server), url.host != nil,
              ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            throw DirectWebSocketError.invalidURL
        }

        let model = DataManager.shared.model
        let keychain = Keychain.shared
        let description = await ResilientAnisetteProvider.serverDescription(server)
        let identity = AnisetteIdentity.resolve(
            customClientInfo: model.anisetteClientInfo,
            customUserAgent: model.anisetteUA,
            serverClientInfo: description?.clientInfo,
            serverUserAgent: description?.userAgent
        )
        await logger("  Device description: \(identity.clientInfo)\n")

        let savedIdentifier = keychain.anisetteDeviceIdentifier
        let identifier = savedIdentifier ?? UUID()
        let saved = AnisetteProvisioning.saved
        // Imported SideStore data has no record of its server, so it is worth one try anywhere.
        let isReusable = saved == nil || (saved?.server == server && saved?.clientInfo == identity.clientInfo)
        let savedBlob = savedIdentifier != nil && isReusable
            ? keychain.adiPb.flatMap { Data(base64Encoded: $0) }
            : nil

        let provider = ResilientAnisetteProvider(server: server, log: logger)
        defer { provider.closeAll() }
        let client = try AnisetteClient(
            provisioningDir: FileManager.default.temporaryDirectory.appendingPathComponent("anisette", isDirectory: true),
            clientInfo: identity.clientInfo,
            userAgent: identity.userAgent,
            provider: provider
        )
        var headers = AnisetteRequestHeaders().with {
            $0.clientInfo = identity.clientInfo
            $0.userAgent = identity.userAgent
        }

        var result: (headers: [String: String], newBlob: Data?)?
        if let savedBlob {
            do {
                var reuseHeaders = headers
                reuseHeaders.routingInfo = saved?.routingInfo
                result = try await client.getAnisetteData(
                    identifier: identifier,
                    storage: .memory(existingBlob: savedBlob),
                    headers: reuseHeaders
                )
            } catch let error as AnisetteFetchError {
                await logger("  \(error.localizedDescription) Setting the device up again...\n")
            }
        }
        let response: (headers: [String: String], newBlob: Data?)
        if let result {
            response = result
        } else {
            headers.routingInfo = nil
            response = try await provision(client, identifier: identifier, headers: headers, provider: provider, logger: logger)
        }

        let data = try AnisetteDataManager.validateAndCreateAnisetteData(from: response.headers)
        try Task.checkCancellation()
        if let blob = response.newBlob {
            keychain.identifier = withUnsafeBytes(of: identifier.uuid) { Data($0).base64EncodedString() }
            keychain.adiPb = blob.base64EncodedString()
        }
        AnisetteProvisioning.saved = AnisetteProvisioning(
            server: server,
            selectedServer: selected,
            clientInfo: identity.clientInfo,
            userAgent: identity.userAgent,
            routingInfo: data.routingInfo
        )
        return data
    }
}

extension Error {
    var detailedDescription: String {
        let localizedError = self as? LocalizedError
        var lines: [String] = []
        if let description = localizedError?.errorDescription, !description.isEmpty {
            lines.append(description)
        } else {
            lines.append((self as NSError).localizedDescription)
        }
        if let failureReason = localizedError?.failureReason { lines.append("Reason: \(failureReason)") }
        if let recoverySuggestion = localizedError?.recoverySuggestion { lines.append("Suggestion: \(recoverySuggestion)") }
        let nsError = self as NSError
        if nsError.domain != NSCocoaErrorDomain || nsError.code != 0 {
            lines.append("Domain: \(nsError.domain)")
            lines.append("Code: \(nsError.code)")
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            lines.append("Underlying: \(underlying.detailedDescription)")
        }
        return lines.joined(separator: "\n")
    }
}
