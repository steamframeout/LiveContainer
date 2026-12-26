//
//  SignInRetry.swift
//  iRAM-Plus
//

import Foundation
import SideSign

enum SignInRetry {
    /// Apple's codes for "this device description or Anisette data is not acceptable".
    static let deviceCodes: Set<Int> = [-80045, -80046, -29004, -27952, -45061]

    static func isDeviceProblem(_ error: Error) -> Bool {
        guard let error = error as? ServerError else { return false }
        switch error {
        case .underlyingError(let code, _): return deviceCodes.contains(code)
        case .invalidResponseFormat(let payload): return payload.contains("503")
        case .badServerResponse, .missingKey: return false
        }
    }

    static func summary(_ error: Error) -> String {
        guard let error = error as? ServerError else { return error.localizedDescription }
        switch error {
        case .underlyingError(let code, let message): return "\(message) (\(code))"
        case .invalidResponseFormat(let payload) where payload.contains("503"): return "HTTP 503"
        default: return error.localizedDescription
        }
    }
}
