//
//  LoginViewModel.swift
//  iRAM-Plus
//
//  SideSign authentication with cancellable two-factor continuation.
//

import SwiftUI
import SideSign
import AnisetteKit

@MainActor
final class LoginViewModel: ObservableObject {
    @Published var appleAccount = ""
    @Published var password = ""
    @Published var needVerificationCode = false
    @Published var verificationCode = ""
    @Published var loginModalShow = false
    @Published var teamSelectionShow = false
    @Published var isLoginInProgress = false
    @Published private(set) var isVerificationCodeSubmitting = false
    @Published var logs = ""
    @Published var availableTeams: [Team] = []
    var progressCallback: ((Double, String) -> Void)?
    private var verificationCodeContinuation: CheckedContinuation<TwoFactorResponse, Never>?
    private var isAuthenticationCancellationRequested = false
    private var didSubmitVerificationCode = false

    func submitVerificationCode() {
        guard !isVerificationCodeSubmitting,
              let continuation = verificationCodeContinuation else { return }
        verificationCodeContinuation = nil
        isVerificationCodeSubmitting = true
        didSubmitVerificationCode = true
        continuation.resume(returning: .verificationCode(verificationCode))
    }

    func cancelAuthentication() {
        guard isLoginInProgress else { return }
        isAuthenticationCancellationRequested = true
        let continuation = verificationCodeContinuation
        verificationCodeContinuation = nil
        needVerificationCode = false
        verificationCode = ""
        isVerificationCodeSubmitting = false
        continuation?.resume(returning: .cancel)
    }

    func authenticate() async throws -> Bool {
        guard !isLoginInProgress else { return false }
        logs = ""
        isLoginInProgress = true
        isAuthenticationCancellationRequested = false
        DataManager.shared.model.isLogin = false
        progressCallback?(0, "Starting authentication...")

        defer {
            verificationCodeContinuation = nil
            appleAccount = ""
            password = ""
            needVerificationCode = false
            verificationCode = ""
            isLoginInProgress = false
            isVerificationCodeSubmitting = false
            isAuthenticationCancellationRequested = false
        }

        do {
            let authentication = try await signIn()
            guard !isAuthenticationCancellationRequested else { throw CancellationError() }

            progressCallback?(0.7, "Fetching developer teams...")
            logs += "Apple authentication succeeded.\nFetching developer teams...\n"
            let teams = try await DeveloperPortal.shared.fetchTeams(
                for: authentication.account,
                session: authentication.session
            )
            guard !isAuthenticationCancellationRequested else { throw CancellationError() }

            DataManager.shared.model.account = authentication.account
            DataManager.shared.model.session = authentication.session
            availableTeams = teams
            guard let firstTeam = teams.first else {
                throw "No developer teams were returned for this Apple Account."
            }

            DataManager.shared.model.team = firstTeam
            DataManager.shared.model.isLogin = true
            logs += "Fetched \(teams.count) developer team(s).\n"
            logs += "Selected team: \(firstTeam.name) (\(firstTeam.identifier)).\n"
            progressCallback?(1, "Successfully signed in")
            return true
        } catch {
            if isAuthenticationCancellationRequested { throw CancellationError() }
            logs += "Authentication failed: \(error.localizedDescription)\n"
            if let localized = error as? LocalizedError,
               let reason = localized.failureReason {
                logs += "Reason: \(reason)\n"
            }
            throw SignInRetry.explained(error)
        }
    }

    /// Apple took about one new identity in twelve on 25 December 2026. Each try takes a few seconds
    /// and stops before the password is sent.
    private static let identitiesPerServer = 20

    /// Tries again only when the password can't be the reason, so it never adds failed password attempts.
    private func signIn() async throws -> AuthSession {
        var refusedServers: Set<String> = []
        var hasRetriedAfterCode = false
        var identitiesTried = 1
        didSubmitVerificationCode = false

        while true {
            progressCallback?(
                0.1 + 0.2 * Double(identitiesTried - 1) / Double(Self.identitiesPerServer),
                identitiesTried == 1
                    ? "Fetching Anisette data..."
                    : "Apple refused this device setup. Trying another (\(identitiesTried) of up to \(Self.identitiesPerServer)). Keep iRAM+ open..."
            )
            logs += "Fetching Anisette data...\n"
            let anisetteData = try await DataManager.fetchAnisetteData(excluding: refusedServers) { [weak self] message in
                await self?.appendLog(message)
            }
            guard !isAuthenticationCancellationRequested else { throw CancellationError() }

            DeveloperPortal.shared.customHeaders.grandSlam.userAgent = anisetteData.userAgent
            DeveloperPortal.shared.customHeaders.grandSlam.clientName = "iRAM-Plus"
            DeveloperPortal.shared.customHeaders.grandSlam.clientBundleID = "novadev.iram-plus"
            DeveloperPortal.shared.customHeaders.appleAuth.userAgent = anisetteData.userAgent

            progressCallback?(0.35, "Authenticating with Apple...")
            logs += "Starting Apple authentication...\n"
            do {
                return try await DeveloperPortal.shared.authenticate(
                    appleID: appleAccount,
                    password: password,
                    anisetteData: anisetteData,
                    xcodeVersion: "26.0",
                    verificationHandler: { [weak self] request in
                        guard let self else { return .cancel }
                        return await self.respondToVerification(request)
                    }
                )
            } catch {
                guard !isAuthenticationCancellationRequested else { throw CancellationError() }
                guard SignInRetry.isDeviceProblem(error) else { throw error }
                logs += "Apple refused this device setup: \(SignInRetry.summary(error))\n"

                if didSubmitVerificationCode {
                    // The code was accepted for this device, but its one-time data had expired by then.
                    guard !hasRetriedAfterCode else { throw error }
                    hasRetriedAfterCode = true
                    needVerificationCode = false
                    isVerificationCodeSubmitting = false
                } else if SignInRetry.isIdentityRefused(error), identitiesTried < Self.identitiesPerServer {
                    identitiesTried += 1
                    DataManager.discardIdentity()
                } else {
                    let limit = SignInRetry.isIdentityRefused(error) ? 1 : 2
                    guard refusedServers.count < limit, let server = AnisetteProvisioning.saved?.server else { throw error }
                    refusedServers.insert(server)
                    identitiesTried = 1
                    DataManager.discardIdentity()
                }
            }
        }
    }

    private func appendLog(_ message: String) { logs += message }

    private func respondToVerification(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        guard !isAuthenticationCancellationRequested else { return .cancel }
        if case .selectDeliveryMethod(let preferredMode, let phoneNumbers) = request {
            switch preferredMode {
            case .trustedDevice: return .requestTrustedDevice
            case .sms: return .requestSMS(phoneID: phoneNumbers.first?.id ?? "1")
            case .voice: return .requestVoice(phoneID: phoneNumbers.first?.id ?? "1")
            }
        }
        if let error = request.error { logs += "\(error)\n" }
        return await withCheckedContinuation { continuation in
            verificationCodeContinuation = continuation
            verificationCode = ""
            needVerificationCode = true
            isVerificationCodeSubmitting = false
        }
    }

    func login() async throws { _ = try await authenticate() }

    func resetVerificationCodeState() {
        isVerificationCodeSubmitting = false
        verificationCode = ""
    }
}
