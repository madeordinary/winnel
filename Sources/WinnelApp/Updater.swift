import Foundation
import Sparkle

/// Optional updates through Sparkle, which both checks and installs. Winnel's encrypted
/// `updateChecksEnabled` setting is authoritative over Sparkle's own stored preference.
///
/// The controller is created lazily: never in fixture or diagnostic modes, and otherwise only
/// when the user asks to check or has opted in to automatic checks. Sparkle downloads and
/// installs only after the user confirms in its dialog; automatic downloads and system
/// profiling stay off. The feed and every update must carry Winnel's EdDSA signature.
@MainActor final class Updater: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    /// Runs just before Sparkle shows an update or an alert, so the floating palette can close first,
    /// including for scheduled checks that don't start from Winnel's menu.
    var onWillShowWindow: (() -> Void)?
    private var automaticChecks = false
    let isAvailable: Bool

    init(available: Bool) { isAvailable = available }

    /// Applies the saved choice. Turning checks off takes effect immediately.
    func apply(automaticChecks enabled: Bool) {
        automaticChecks = enabled
        guard isAvailable else { return }
        if let updater = controller?.updater { configure(updater) }
        else if enabled { _ = startedController() }
    }

    /// An explicit check. When automatic checks are off it checks this once and schedules nothing.
    func checkNow() {
        guard isAvailable else { return }
        startedController().checkForUpdates(nil)
    }

    var canCheck: Bool { isAvailable && (controller?.updater.canCheckForUpdates ?? true) }
    /// Whether Sparkle has been created at all; tests use it to prove consent and fixture gating.
    var hasStarted: Bool { controller != nil }

    private func startedController() -> SPUStandardUpdaterController {
        if let controller { return controller }
        let created = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        // Reconcile Sparkle's persisted preferences before its scheduler starts.
        configure(created.updater)
        created.startUpdater()
        controller = created
        return created
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if handleShowingUpdate { willShowWindow() }
    }
    nonisolated func standardUserDriverWillShowModalAlert() { willShowWindow() }
    /// Sparkle calls these on the main thread and may enter a modal alert right after returning, so
    /// the palette closes synchronously before that.
    private nonisolated func willShowWindow() {
        if Thread.isMainThread { MainActor.assumeIsolated { onWillShowWindow?() } }
        else { DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onWillShowWindow?() } } }
    }

    private func configure(_ updater: SPUUpdater) {
        updater.automaticallyChecksForUpdates = automaticChecks
        updater.automaticallyDownloadsUpdates = false
        updater.sendsSystemProfile = false
    }
}
