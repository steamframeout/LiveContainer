//
//  SignInRetry.swift
//  iRAM-Plus
//

import Foundation
import SideSign

enum SignInRetry {
    /// Apple's codes for "this device description or Anisette data is not acceptable".
    static let deviceCodes: Set<Int> = [-80045, -80046, -29004, -22410, -27952, -45061]

    /// Apple refused this particular device identity. It never accepts one it has refused,
    /// and since 25 December 2026 it refuses most new ones, so the answer is to make another.
    static func isIdentityRefused(_ error: Error) -> Bool {
        guard case .underlyingError(let code, _)? = error as? ServerError else { return false }
        return code == -29004 || code == -22410
    }

    /// Plain-language versions of Apple's two misleading answers.
    static func explained(_ error: Error) -> Error {
        guard case .underlyingError(let code, _)? = error as? ServerError else { return error }
        switch code {
        case -20970:
            return "Apple didn't recognise this Apple Account address. Check the email for a typo. Your password hasn't been checked yet. (-20970)"
        case -29004, -22410:
            return "Apple refused every device setup iRAM+ tried. Your account and password aren't the problem. Try again later. (\(code))"
        default:
            return error
        }
    }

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
