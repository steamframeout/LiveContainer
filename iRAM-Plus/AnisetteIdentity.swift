//
//  AnisetteIdentity.swift
//  iRAM-Plus
//
//  The device description sent to Apple, and the order servers are tried in.
//

import Foundation

struct AnisetteIdentity: Equatable, Sendable {
    var clientInfo: String
    var userAgent: String

    /// Apple's sign-in endpoint answers HTTP 503 when the system is written "macOS",
    /// and accepts the same description written "Mac OS X".
    static let current = AnisetteIdentity(
        clientInfo: "<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
        userAgent: "akd/1.0 CFNetwork/808.1.4"
    )

    /// Defaults saved by iRAM+ 1.3.2. They count as "not customised".
    static let retiredClientInfo = "<iMac18,3> <macOS;27.0;26A5378j> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let retiredUserAgent = "AuthKit/1 (Macintosh; OS X 27.0) (com.apple.akd/1.0)"

    static func normalized(_ clientInfo: String) -> String {
        clientInfo
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "<macOS;", with: "<Mac OS X;", options: .caseInsensitive)
    }

    /// Major system version in a description such as "<Mac15,7> <Mac OS X;27.0;26A5378j> <...>".
    static func majorVersion(in clientInfo: String) -> Int? {
        guard let start = clientInfo.range(of: "<Mac OS X;") else { return nil }
        return Int(clientInfo[start.upperBound...].prefix { $0.isNumber })
    }

    /// Prefers what the user typed, then the server's own Mac, then a current Mac
    /// when the server describes one too old for Apple's verification-code step.
    static func resolve(
        customClientInfo: String,
        customUserAgent: String,
        serverClientInfo: String?,
        serverUserAgent: String?
    ) -> AnisetteIdentity {
        var identity = current
        if let serverClientInfo {
            let candidate = normalized(serverClientInfo)
            if let major = majorVersion(in: candidate), major >= 11 {
                identity.clientInfo = candidate
                if let serverUserAgent, !serverUserAgent.isEmpty { identity.userAgent = serverUserAgent }
            }
        }
        let clientInfo = customClientInfo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clientInfo.isEmpty, clientInfo != retiredClientInfo { identity.clientInfo = normalized(clientInfo) }
        let userAgent = customUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !userAgent.isEmpty, userAgent != retiredUserAgent { identity.userAgent = userAgent }
        return identity
    }
}

enum AnisetteServerOrder {
    static let defaultServer = "https://mac-ani.jkcoxson.com"
    static let fallbacks = [
        defaultServer,
        "https://ani.sidestore.io",
        "https://ani.stikstore.app",
        "https://ani.iloader.app",
        "https://ani.sidestore.zip"
    ]

    static func clean(_ address: String) -> String {
        var result = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// The server that last worked goes first, as long as the user hasn't picked another since.
    static func candidates(selected: String, lastWorking: String?, selectedWhenItWorked: String?, excluding: Set<String>) -> [String] {
        let selected = clean(selected)
        var ordered: [String] = []
        if let lastWorking, selectedWhenItWorked == selected { ordered.append(lastWorking) }
        ordered.append(selected)
        ordered += fallbacks
        var seen = excluding
        return ordered.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
