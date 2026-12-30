import AppKit
import Combine
import Foundation
import LocalAuthentication
import OSLog

enum DiscardAuthOutcome: Equatable {
    case authenticated
    case cancelled
    case failed(String)
}

enum DiscardAuthSurface: Equatable {
    case popover
    case island
    case saveSheet
    case settings

    var supportsEmbeddedGlyph: Bool {
        self != .settings
    }

    var hasInlineFeedback: Bool {
        self != .settings
    }
}

enum DiscardAuthStage: Equatable {
    case awaitingTouch
    case systemPrompt
    case succeeded
    case failed(String)
}

struct DiscardAuthSession: Identifiable, Equatable {
    let id: UUID
    let surface: DiscardAuthSurface
    var context: LAContext?
    var stage: DiscardAuthStage
    let biometryType: LABiometryType

    static func == (lhs: DiscardAuthSession, rhs: DiscardAuthSession) -> Bool {
        lhs.id == rhs.id
            && lhs.surface == rhs.surface
            && lhs.stage == rhs.stage
            && lhs.context === rhs.context
            && lhs.biometryType == rhs.biometryType
    }
}

/// Coordinates macOS-native embedded Touch ID (`LAAuthenticationView`) with automatic
/// fallback to system `LAPolicy.deviceOwnerAuthentication` (Apple Watch / login password).
@MainActor
final class DiscardAuthService: ObservableObject {
    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "DiscardAuthService")

    @Published private(set) var session: DiscardAuthSession?

    var isAuthenticating: Bool {
        session != nil
    }

    private var activeContext: LAContext?
    private var embeddedHostReady = false
    private var hostWaitContinuation: CheckedContinuation<Bool, Never>?
    private var hostWaitTimeoutTask: Task<Void, Never>?
    private var passwordFallbackRequested = false
    private var userCancelled = false

    func session(for surface: DiscardAuthSurface) -> DiscardAuthSession? {
        session?.surface == surface ? session : nil
    }

    func authenticate(surface: DiscardAuthSurface, reason: String) async -> DiscardAuthOutcome {
        guard session == nil else { return .cancelled }

        userCancelled = false
        passwordFallbackRequested = false
        embeddedHostReady = false
        let sessionID = UUID()

        // Step 1: Prefer embedded Touch ID / Apple Watch directly in the triggering surface.
        if surface.supportsEmbeddedGlyph {
            let embeddedContext = LAContext()
            embeddedContext.localizedCancelTitle = "取消"
            var bioError: NSError?
            if embeddedContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: &bioError) {
                activeContext = embeddedContext
                session = DiscardAuthSession(
                    id: sessionID,
                    surface: surface,
                    context: embeddedContext,
                    stage: .awaitingTouch,
                    biometryType: embeddedContext.biometryType
                )

                let hostMounted = await waitForEmbeddedHost(timeout: 0.8)
                if userCancelled {
                    embeddedContext.invalidate()
                    return finish(.cancelled)
                }

                if hostMounted && !passwordFallbackRequested {
                    try? await Task.sleep(nanoseconds: UInt64(EchoMotion.authSettleDelay * 1_000_000_000))
                    if userCancelled {
                        embeddedContext.invalidate()
                        return finish(.cancelled)
                    }
                    if passwordFallbackRequested {
                        embeddedContext.invalidate()
                    } else {
                        let startedAt = CFAbsoluteTimeGetCurrent()
                        let evalResult = await evaluate(
                            context: embeddedContext,
                            policy: .deviceOwnerAuthenticationWithBiometricsOrCompanion,
                            reason: reason
                        )
                        let elapsed = CFAbsoluteTimeGetCurrent() - startedAt

                        switch evalResult {
                        case .success(true):
                            if userCancelled {
                                return finish(.cancelled)
                            }
                            return await succeed(surface: surface)

                        case .success(false):
                            if userCancelled {
                                return finish(.cancelled)
                            }
                            // Fall through to system prompt fallback

                        case .failure(let error):
                            if userCancelled {
                                return finish(.cancelled)
                            }
                            if let laError = error as? LAError {
                                switch laError.code {
                                case .userCancel:
                                    return finish(.cancelled)
                                case .appCancel:
                                    if !passwordFallbackRequested {
                                        return finish(.cancelled)
                                    }
                                    // Password fallback requested -> continue to Step 2
                                case .systemCancel:
                                    if elapsed >= 0.6 {
                                        return finish(.cancelled)
                                    }
                                    logger.info("Embedded auth systemCancel after \(elapsed, privacy: .public)s -> falling back to system prompt.")
                                default:
                                    logger.info("Embedded auth fallback (\(laError.code.rawValue, privacy: .public)): \(laError.localizedDescription, privacy: .public)")
                                }
                            } else {
                                logger.info("Embedded auth error -> falling back to system prompt: \(error.localizedDescription, privacy: .public)")
                            }
                        }
                    }
                } else {
                    embeddedContext.invalidate()
                }
            }
        }

        // Step 2: System modal authentication (Touch ID / Apple Watch / Mac login password).
        if userCancelled {
            return finish(.cancelled)
        }

        let systemContext = LAContext()
        systemContext.localizedCancelTitle = "取消"
        var ownerError: NSError?
        guard systemContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: &ownerError) else {
            let detail = ownerError?.localizedDescription ?? "当前系统环境无法完成身份验证"
            return await fail(surface: surface, sessionID: sessionID, message: "无法验证身份，录音已保留：\(detail)")
        }

        activeContext = systemContext
        if var existing = session {
            existing.stage = .systemPrompt
            existing.context = nil
            session = existing
        } else {
            session = DiscardAuthSession(
                id: sessionID,
                surface: surface,
                context: nil,
                stage: .systemPrompt,
                biometryType: systemContext.biometryType
            )
        }

        let sysResult = await evaluate(
            context: systemContext,
            policy: .deviceOwnerAuthentication,
            reason: reason
        )

        switch sysResult {
        case .success(true):
            if userCancelled {
                return finish(.cancelled)
            }
            return await succeed(surface: surface)

        case .success(false):
            return finish(.cancelled)

        case .failure(let error):
            if userCancelled {
                return finish(.cancelled)
            }
            if let laError = error as? LAError {
                switch laError.code {
                case .userCancel, .appCancel, .systemCancel:
                    return finish(.cancelled)
                default:
                    return await fail(
                        surface: surface,
                        sessionID: sessionID,
                        message: "身份验证失败，录音已保留：\(laError.localizedDescription)"
                    )
                }
            }
            return await fail(
                surface: surface,
                sessionID: sessionID,
                message: "身份验证失败，录音已保留：\(error.localizedDescription)"
            )
        }
    }

    func cancel() {
        userCancelled = true
        resolveHostWait(false)
        activeContext?.invalidate()
    }

    func cancelEmbedded(on surface: DiscardAuthSurface) {
        guard let current = session,
              current.surface == surface,
              current.stage == .awaitingTouch else { return }
        cancel()
    }

    func usePasswordInstead() {
        guard var current = session, current.stage == .awaitingTouch else { return }
        passwordFallbackRequested = true
        current.stage = .systemPrompt
        current.context = nil
        session = current
        resolveHostWait(false)
        activeContext?.invalidate()
    }

    func embeddedHostDidMount(sessionID: UUID) {
        guard session?.id == sessionID else { return }
        embeddedHostReady = true
        resolveHostWait(true)
    }

    func embeddedHostDidUnmount(sessionID: UUID) {
        guard let current = session,
              current.id == sessionID,
              current.stage == .awaitingTouch else { return }
        cancel()
    }

    static func capabilityFooter() -> String {
        let context = LAContext()
        var err: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err),
           context.biometryType == .touchID {
            return "开盖时轻触触控 ID 即可；合盖使用外接显示器时，可用 Apple Watch 或登录密码验证。关闭此项同样需要验证身份。"
        }
        return "此 Mac 当前无法使用触控 ID，将通过 Apple Watch 或登录密码验证。关闭此项同样需要验证身份。"
    }

    // MARK: - Private Mechanics

    private func evaluate(
        context: LAContext,
        policy: LAPolicy,
        reason: String
    ) async -> Result<Bool, Error> {
        await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, error in
                Task { @MainActor in
                    if let error {
                        continuation.resume(returning: .failure(error))
                    } else {
                        continuation.resume(returning: .success(success))
                    }
                }
            }
        }
    }

    private func waitForEmbeddedHost(timeout: TimeInterval) async -> Bool {
        if embeddedHostReady { return true }
        if userCancelled || passwordFallbackRequested { return false }

        return await withCheckedContinuation { continuation in
            hostWaitContinuation = continuation
            hostWaitTimeoutTask?.cancel()
            hostWaitTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.resolveHostWait(false)
            }
        }
    }

    private func resolveHostWait(_ ready: Bool) {
        hostWaitTimeoutTask?.cancel()
        hostWaitTimeoutTask = nil
        if let continuation = hostWaitContinuation {
            hostWaitContinuation = nil
            continuation.resume(returning: ready)
        }
    }

    private func succeed(surface: DiscardAuthSurface) async -> DiscardAuthOutcome {
        if var current = session {
            current.stage = .succeeded
            current.context = nil
            session = current
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        if surface.hasInlineFeedback {
            try? await Task.sleep(nanoseconds: UInt64(EchoMotion.authSuccessHold * 1_000_000_000))
        }
        if userCancelled {
            return finish(.cancelled)
        }
        return finish(.authenticated)
    }

    private func fail(surface: DiscardAuthSurface, sessionID: UUID, message: String) async -> DiscardAuthOutcome {
        if var current = session {
            current.stage = .failed(message)
            current.context = nil
            session = current
        } else if surface.hasInlineFeedback {
            session = DiscardAuthSession(
                id: sessionID,
                surface: surface,
                context: nil,
                stage: .failed(message),
                biometryType: .none
            )
        }
        if surface.hasInlineFeedback {
            let maxTicks = 32
            for _ in 0..<maxTicks {
                if userCancelled { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        return finish(.failed(message))
    }

    private func finish(_ outcome: DiscardAuthOutcome) -> DiscardAuthOutcome {
        resolveHostWait(false)
        activeContext = nil
        session = nil
        embeddedHostReady = false
        passwordFallbackRequested = false
        userCancelled = false
        return outcome
    }

    #if DEBUG
    func showPreview(surface: DiscardAuthSurface, stage: DiscardAuthStage) {
        session = DiscardAuthSession(
            id: UUID(),
            surface: surface,
            context: nil,
            stage: stage,
            biometryType: .touchID
        )
    }

    func clearPreview() {
        session = nil
    }
    #endif
}
