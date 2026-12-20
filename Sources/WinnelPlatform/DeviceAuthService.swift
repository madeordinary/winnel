import Foundation
import LocalAuthentication

public enum DeviceAuthResult: Equatable, Sendable {
    case authenticated
    case canceled
    case unavailable
    case failed
}

/// Abstract local device-owner authentication interface (Touch ID, Apple Watch, or Mac password)
/// enabling deterministic offline testing of all lock, unlock, cancel, and lifecycle-invalidation paths.
public protocol DeviceAuthenticating: Sendable {
    func canAuthenticate() -> Bool
    func authenticate(reason: String) async -> DeviceAuthResult
    func cancelActiveAuthentication()
}

/// Native macOS `LAContext` authenticator using `.deviceOwnerAuthentication` so Touch ID, Apple Watch,
/// and macOS login password fallback all work reliably (including clamshell / desktop Macs).
/// Sets `touchIDAuthenticationAllowableReuseDuration = 0` so every unlock requires a fresh evaluation,
/// and invalidates any in-flight context immediately when Winnel locks, suspends, or quits.
public final class LAContextDeviceAuthenticator: DeviceAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    private var activeContext: LAContext?

    public init() {}

    public func canAuthenticate() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    public func authenticate(reason: String) async -> DeviceAuthResult {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .unavailable
        }

        let previous: LAContext? = lock.withLock {
            let old = activeContext
            activeContext = context
            return old
        }
        previous?.invalidate()

        defer {
            lock.withLock {
                if activeContext === context {
                    activeContext = nil
                }
            }
        }

        do {
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return success ? .authenticated : .failed
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                return .canceled
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                return .unavailable
            default:
                return .failed
            }
        } catch {
            return .failed
        }
    }

    public func cancelActiveAuthentication() {
        let current: LAContext? = lock.withLock {
            let ctx = activeContext
            activeContext = nil
            return ctx
        }
        current?.invalidate()
    }
}
