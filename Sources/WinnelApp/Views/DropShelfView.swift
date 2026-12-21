import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WinnelCore
import WinnelPlatform

/// Own-process reorder payload so Drop Shelf row-to-row drags never rely on stale view `@State`
/// and cancelled or outbound drags can never swallow later external drops.
struct DropShelfReorderPayload: Codable, Equatable, Sendable {
    static let contentType = UTType(exportedAs: "org.madeordinary.winnel.shelf-reorder", conformingTo: .data)
    static let maxEncodedBytes = 2_048
    let entryID: UUID
    let shelfGeneration: UInt64
    let token: UUID

    init(entryID: UUID, shelfGeneration: UInt64, token: UUID = WinnelItemDragID.processToken) {
        self.entryID = entryID
        self.shelfGeneration = shelfGeneration
        self.token = token
    }

    var isCurrentProcess: Bool { token == WinnelItemDragID.processToken }
}

/// Synchronized aggregate RAM byte ledger enforcing the 64 MiB in-flight + committed memory budget
/// across all concurrently started `NSItemProvider` requests, normalized payloads, and staged shelf entries.
final class BatchRAMByteLedger: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var occupiedBytes: Int = 0
    private var inFlightReservedBytes: Int = 0
    private var peakAccountedBytes: Int = 0

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    private func recordPeakLocked() {
        let total = occupiedBytes + inFlightReservedBytes
        if total > peakAccountedBytes {
            peakAccountedBytes = total
        }
    }

    func setOccupiedBytes(_ bytes: Int) {
        lock.withLock {
            occupiedBytes = max(0, bytes)
            recordPeakLocked()
        }
    }

    var currentInFlightBytes: Int {
        lock.withLock { inFlightReservedBytes }
    }

    var currentTotalAccountedBytes: Int {
        lock.withLock { occupiedBytes + inFlightReservedBytes }
    }

    var peakTotalAccountedBytes: Int {
        lock.withLock { peakAccountedBytes }
    }

    func resetPeakForTesting() {
        lock.withLock {
            peakAccountedBytes = occupiedBytes + inFlightReservedBytes
        }
    }

    var remainingBytes: Int {
        lock.withLock { max(0, maxBytes - occupiedBytes - inFlightReservedBytes) }
    }

    func tryReserve(_ bytes: Int) -> Bool {
        guard bytes >= 0 else { return false }
        return lock.withLock {
            guard occupiedBytes <= maxBytes,
                  inFlightReservedBytes <= maxBytes - occupiedBytes,
                  bytes <= maxBytes - occupiedBytes - inFlightReservedBytes else {
                return false
            }
            inFlightReservedBytes += bytes
            recordPeakLocked()
            return true
        }
    }

    func tryReserveHold(_ bytes: Int) -> LedgerByteHold? {
        guard tryReserve(bytes) else { return nil }
        return LedgerByteHold(bytes: bytes, ledger: self)
    }

    /// Atomically exchanges raw acquired provider reservations for a normalized serialized-payload
    /// (plus any retained companion text) reservation without any zero-reservation gap. Returns
    /// `nil` (rejecting conversion) if the total cannot fit alongside committed + sibling charges.
    func tryExchange(releasing rawTracked: [LedgerTrackedData], reserving normalizedBytes: Int) -> LedgerByteHold? {
        guard normalizedBytes >= 0 else { return nil }
        return lock.withLock {
            let released = rawTracked.reduce(0) { $0 + ($1.isReleasedUnderLedgerLock ? 0 : $1.byteCount) }
            let remainingInFlight = max(0, inFlightReservedBytes - released)
            guard occupiedBytes <= maxBytes,
                  remainingInFlight <= maxBytes - occupiedBytes,
                  normalizedBytes <= maxBytes - occupiedBytes - remainingInFlight else {
                return nil
            }
            for item in rawTracked { item.markReleasedUnderLedgerLock() }
            inFlightReservedBytes = remainingInFlight + normalizedBytes
            recordPeakLocked()
            return LedgerByteHold(bytes: normalizedBytes, ledger: self)
        }
    }

    /// Atomically shrinks an active hold once temporary retained buffers (such as decoded
    /// companion strings after privacy validation) have been dropped.
    func shrinkHold(_ hold: LedgerByteHold, to newByteCount: Int) {
        let clamped = max(0, newByteCount)
        lock.withLock {
            guard !hold.isReleasedUnderLedgerLock, clamped < hold.byteCount else { return }
            let delta = hold.byteCount - clamped
            hold.setByteCountUnderLedgerLock(clamped)
            inFlightReservedBytes = max(0, inFlightReservedBytes - delta)
        }
    }

    /// Atomically releases an in-flight normalized hold as it becomes committed shelf occupancy.
    func commitHold(_ hold: LedgerByteHold, newCommittedTotal: Int) {
        lock.withLock {
            if !hold.isReleasedUnderLedgerLock {
                hold.markReleasedUnderLedgerLock()
                inFlightReservedBytes = max(0, inFlightReservedBytes - hold.byteCount)
            }
            occupiedBytes = max(0, newCommittedTotal)
            recordPeakLocked()
        }
    }

    func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        lock.withLock {
            inFlightReservedBytes = max(0, inFlightReservedBytes - bytes)
        }
    }

    func releaseTrackedIfNeeded(_ tracked: LedgerTrackedData) {
        lock.withLock {
            guard !tracked.isReleasedUnderLedgerLock else { return }
            tracked.markReleasedUnderLedgerLock()
            inFlightReservedBytes = max(0, inFlightReservedBytes - tracked.byteCount)
        }
    }

    func releaseHoldIfNeeded(_ hold: LedgerByteHold) {
        lock.withLock {
            guard !hold.isReleasedUnderLedgerLock else { return }
            hold.markReleasedUnderLedgerLock()
            inFlightReservedBytes = max(0, inFlightReservedBytes - hold.byteCount)
        }
    }
}

/// ARC-owned normalized-payload reservation against a `BatchRAMByteLedger`.
/// Releases its reserved byte count automatically on `deinit` unless already atomically committed.
final class LedgerByteHold: @unchecked Sendable {
    fileprivate private(set) var byteCount: Int
    private let ledger: BatchRAMByteLedger
    fileprivate var isReleasedUnderLedgerLock = false

    init(bytes: Int, ledger: BatchRAMByteLedger) {
        self.byteCount = max(0, bytes)
        self.ledger = ledger
    }

    fileprivate func setByteCountUnderLedgerLock(_ bytes: Int) {
        byteCount = max(0, bytes)
    }

    fileprivate func markReleasedUnderLedgerLock() {
        isReleasedUnderLedgerLock = true
    }

    deinit {
        ledger.releaseHoldIfNeeded(self)
    }
}

/// ARC-owned wrapper for provider-loaded bytes charged against a `BatchRAMByteLedger`.
/// Releases its reserved byte count back to the ledger exactly once on `deinit` unless already
/// atomically exchanged into a `LedgerByteHold`.
final class LedgerTrackedData: @unchecked Sendable {
    let data: Data
    let byteCount: Int
    private let ledger: BatchRAMByteLedger
    fileprivate var isReleasedUnderLedgerLock = false

    init(data: Data, ledger: BatchRAMByteLedger) {
        self.data = data
        self.byteCount = data.count
        self.ledger = ledger
    }

    fileprivate func markReleasedUnderLedgerLock() {
        isReleasedUnderLedgerLock = true
    }

    deinit {
        ledger.releaseTrackedIfNeeded(self)
    }
}

/// Thread-safe, persistent-terminal-state continuation bridge.
/// Uses distinct `.consumed` (completed normally — never cancels an inline-returned `Progress`)
/// and `.cancelled` (explicitly cancelled — drops any buffered payload immediately and cancels
/// any attached `Progress`) terminal states, guaranteeing that any later `installContinuation`
/// resumes immediately with `canceledFallback` instead of stranding a checked continuation.
final class OnceDropContinuationBox<T: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case resolved(T)
        case consumed
        case cancelled
    }

    private let lock = NSLock()
    private let canceledFallback: T
    private var state: State = .pending
    private var continuation: CheckedContinuation<T, Never>?
    private var progress: Progress?

    init(canceledFallback: T) {
        self.canceledFallback = canceledFallback
    }

    func installContinuation(_ continuation: CheckedContinuation<T, Never>) {
        let immediateValue: T? = lock.withLock {
            switch state {
            case .pending:
                self.continuation = continuation
                return nil
            case .resolved(let value):
                state = .consumed
                return value
            case .consumed, .cancelled:
                return canceledFallback
            }
        }
        if let immediateValue {
            continuation.resume(returning: immediateValue)
        }
    }

    func attachProgress(_ progress: Progress?) {
        let shouldCancel: Bool = lock.withLock {
            switch state {
            case .pending:
                self.progress = progress
                return false
            case .resolved, .consumed:
                return false
            case .cancelled:
                return true
            }
        }
        if shouldCancel { progress?.cancel() }
    }

    func resumeOnce(with value: T) {
        let cont: CheckedContinuation<T, Never>? = lock.withLock {
            guard case .pending = state else { return nil }
            if let c = continuation {
                continuation = nil
                progress = nil
                state = .consumed
                return c
            }
            progress = nil
            state = .resolved(value)
            return nil
        }
        cont?.resume(returning: value)
    }

    func cancel() {
        let (cont, prog): (CheckedContinuation<T, Never>?, Progress?) = lock.withLock {
            let c = continuation
            let p = progress
            continuation = nil
            progress = nil
            // Entering `.cancelled` drops any `.resolved` payload immediately while preserving
            // a persistent terminal state so any subsequent `installContinuation` resumes safely.
            state = .cancelled
            return (c, p)
        }
        prog?.cancel()
        cont?.resume(returning: canceledFallback)
    }
}

/// Shared bounded inbound drag-and-drop payload loader for BOTH the floating Drop Shelf
/// and direct external drops onto Saved Stacks.
///
/// Guarantees:
/// - Preflights concealed/transient/self-write blocked markers BEFORE requesting any provider bytes.
/// - Initiates ALL required `NSItemProvider` requests **synchronously** inside SwiftUI's `.onDrop`
///   callback (`beginLoading`) before returning `true`, honoring Apple's OS-managed drop lifetime
///   contract while charging completed buffers against a synchronized 64 MiB `BatchRAMByteLedger`
///   and shedding overflowing data immediately inside the callback.
/// - Evaluates supported textual companions (`public.utf8-plain-text`, `public.utf16-external-plain-text`,
///   `public.utf16-plain-text`, `public.text`, `public.plain-text`, `public.rtf`) on mixed providers
///   before accepting, and verifies the exact serialized raw payload size off `@MainActor` before
///   invoking any content parser (PRD §5 C-09 / ADR 002).
@MainActor
enum ExternalDropPayloadLoader {
    static let acceptedDropTypes: [UTType] = [
        DropShelfReorderPayload.contentType,
        WinnelItemDragID.dragContentType,
        .fileURL,
        .url,
        .png,
        .jpeg,
        .tiff,
        .rtf,
        .utf8PlainText,
        .utf16ExternalPlainText,
        .utf16PlainText,
        .text,
        .plainText,
    ]

    enum LoadedRawBytes: Sendable {
        case data(LedgerTrackedData)
        case tooLarge
        case empty
    }

    enum TextEncodingKind: Sendable {
        case utf8
        case utf16External
        case utf16Native
        case genericStrict
    }

    /// Cancellable handle for a single `NSItemProvider` representation request that was started
    /// synchronously inside `.onDrop`. Charges buffered bytes against `batchLedger` and sheds
    /// oversized or over-budget data immediately inside the callback.
    final class PendingDataRequest: @unchecked Sendable {
        private let box = OnceDropContinuationBox<LoadedRawBytes>(canceledFallback: .empty)

        init(
            provider: NSItemProvider,
            typeIdentifier: String,
            maxRawBytes: Int,
            batchLedger: BatchRAMByteLedger
        ) {
            let capturedBox = self.box
            let cap = max(0, maxRawBytes)
            let progress = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                if let data, !data.isEmpty {
                    if data.count > cap || !batchLedger.tryReserve(data.count) {
                        capturedBox.resumeOnce(with: .tooLarge)
                    } else {
                        let tracked = LedgerTrackedData(data: data, ledger: batchLedger)
                        capturedBox.resumeOnce(with: .data(tracked))
                    }
                } else {
                    capturedBox.resumeOnce(with: .empty)
                }
            }
            capturedBox.attachProgress(progress)
        }

        func value() async -> LoadedRawBytes {
            guard !Task.isCancelled else {
                box.cancel()
                return .empty
            }
            let capturedBox = self.box
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    capturedBox.installContinuation(continuation)
                    if Task.isCancelled {
                        capturedBox.cancel()
                    }
                }
            } onCancel: {
                capturedBox.cancel()
            }
        }

        func cancel() {
            box.cancel()
        }
    }

    struct CompanionTextRequest: Sendable {
        let repType: String
        let kind: TextEncodingKind
        let request: PendingDataRequest
    }

    enum PrimaryExternalRequest: Sendable {
        case fileURL(PendingDataRequest)
        case url(PendingDataRequest)
        case image(repType: String, request: PendingDataRequest)
        case textOrRTF
    }

    struct ExternalPendingRequests: Sendable {
        let primary: PrimaryExternalRequest
        let rtfRequest: PendingDataRequest?
        let textRequests: [CompanionTextRequest]
        let batchLedger: BatchRAMByteLedger

        func cancelAll() {
            switch primary {
            case .fileURL(let req), .url(let req), .image(_, let req): req.cancel()
            case .textOrRTF: break
            }
            rtfRequest?.cancel()
            for item in textRequests { item.request.cancel() }
        }
    }

    struct SynchronousDropRequest: Sendable {
        enum Kind: Sendable {
            case immediate(LoadedDrop)
            case shelfReorder(PendingDataRequest)
            case internalLibraryItem(PendingDataRequest)
            case external(ExternalPendingRequests)
        }
        let kind: Kind

        var startedProviderWork: Bool {
            if case .immediate = kind { return false }
            return true
        }

        func cancel() {
            switch kind {
            case .immediate: break
            case .shelfReorder(let req), .internalLibraryItem(let req): req.cancel()
            case .external(let ext): ext.cancelAll()
            }
        }
    }

    struct LoadedDrop: Sendable {
        enum Kind: Sendable {
            case shelfReorder(DropShelfReorderPayload)
            case internalLibraryItem(id: UUID, occurrence: ItemOccurrence?)
            case external(payload: ClipPayload, serializedByteCount: Int, title: String?, companionTexts: [String], ledgerHold: LedgerByteHold)
            case rejectedSecret
            case rejectedTooLarge
            case rejectedUnsupported
        }
        let kind: Kind
    }

    /// Synchronously preflights and starts all required `NSItemProvider` data requests BEFORE
    /// SwiftUI's `.onDrop` callback returns, honoring Apple's provider lifetime contract and charging
    /// completed buffers against the shared `batchLedger` (<= 64 MiB).
    static func beginLoading(
        provider: NSItemProvider,
        maxRawEntryBytes: Int,
        batchLedger: BatchRAMByteLedger
    ) -> SynchronousDropRequest {
        // Preflight blocked privacy/self-write markers BEFORE requesting any provider bytes.
        if provider.registeredTypeIdentifiers.contains(where: { WinnelPlatform.CapturePolicy.blockedMarkers.contains($0) }) {
            return SynchronousDropRequest(kind: .immediate(LoadedDrop(kind: .rejectedSecret)))
        }

        if provider.hasItemConformingToTypeIdentifier(DropShelfReorderPayload.contentType.identifier) {
            let req = PendingDataRequest(
                provider: provider,
                typeIdentifier: DropShelfReorderPayload.contentType.identifier,
                maxRawBytes: DropShelfReorderPayload.maxEncodedBytes,
                batchLedger: batchLedger
            )
            return SynchronousDropRequest(kind: .shelfReorder(req))
        }

        if provider.hasItemConformingToTypeIdentifier(WinnelItemDragID.dragContentType.identifier) {
            let req = PendingDataRequest(
                provider: provider,
                typeIdentifier: WinnelItemDragID.dragContentType.identifier,
                maxRawBytes: WinnelInternalDragToken.maxEncodedBytes,
                batchLedger: batchLedger
            )
            return SynchronousDropRequest(kind: .internalLibraryItem(req))
        }

        guard maxRawEntryBytes > 0 else {
            return SynchronousDropRequest(kind: .immediate(LoadedDrop(kind: .rejectedTooLarge)))
        }

        let primary: PrimaryExternalRequest
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            primary = .fileURL(PendingDataRequest(provider: provider, typeIdentifier: UTType.fileURL.identifier, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger))
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            primary = .url(PendingDataRequest(provider: provider, typeIdentifier: UTType.url.identifier, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger))
        } else {
            let imageTypes: [(UTType, String)] = [(.png, "public.png"), (.jpeg, "public.jpeg"), (.tiff, "public.tiff")]
            if let matchedImage = imageTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.0.identifier) }) {
                primary = .image(
                    repType: matchedImage.1,
                    request: PendingDataRequest(provider: provider, typeIdentifier: matchedImage.0.identifier, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger)
                )
            } else {
                primary = .textOrRTF
            }
        }

        // Start supported textual/RTF requests synchronously too so BOTH text/RTF drops AND
        // mixed providers (image+text, URL+text, file+text, multi-flavor text) have every
        // companion representation requested inside the drop callback and inspected for secrets.
        let rtfRequest: PendingDataRequest? = provider.hasItemConformingToTypeIdentifier(UTType.rtf.identifier)
            ? PendingDataRequest(provider: provider, typeIdentifier: UTType.rtf.identifier, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger)
            : nil

        // Match `"public.text"` ONLY as an exact registered identifier (never via conformance,
        // because `public.rtf` conforms to `public.text` and must go strictly through safe RTF admission).
        let textSpecs: [(typeID: String, repType: String, kind: TextEncodingKind, allowConformanceFallback: Bool)] = [
            (UTType.utf8PlainText.identifier, "public.utf8-plain-text", .utf8, true),
            (UTType.utf16ExternalPlainText.identifier, "public.utf16-external-plain-text", .utf16External, true),
            (UTType.utf16PlainText.identifier, "public.utf16-plain-text", .utf16Native, true),
            (UTType.text.identifier, "public.text", .genericStrict, false),
            (UTType.plainText.identifier, UTType.plainText.identifier, .genericStrict, true),
        ]
        let registered = Set(provider.registeredTypeIdentifiers)
        var textRequests: [CompanionTextRequest] = []
        let exactTextMatches = textSpecs.filter { registered.contains($0.typeID) }
        if !exactTextMatches.isEmpty {
            for spec in exactTextMatches {
                textRequests.append(CompanionTextRequest(
                    repType: spec.repType,
                    kind: spec.kind,
                    request: PendingDataRequest(provider: provider, typeIdentifier: spec.typeID, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger)
                ))
            }
        } else if let conformingSpec = textSpecs.first(where: { $0.allowConformanceFallback && provider.hasItemConformingToTypeIdentifier($0.typeID) }) {
            textRequests.append(CompanionTextRequest(
                repType: conformingSpec.repType,
                kind: conformingSpec.kind,
                request: PendingDataRequest(provider: provider, typeIdentifier: conformingSpec.typeID, maxRawBytes: maxRawEntryBytes, batchLedger: batchLedger)
            ))
        }

        if case .textOrRTF = primary, rtfRequest == nil && textRequests.isEmpty {
            return SynchronousDropRequest(kind: .immediate(LoadedDrop(kind: .rejectedUnsupported)))
        }

        return SynchronousDropRequest(kind: .external(ExternalPendingRequests(
            primary: primary,
            rtfRequest: rtfRequest,
            textRequests: textRequests,
            batchLedger: batchLedger
        )))
    }

    /// Finishes validating and admitting a synchronously started `SynchronousDropRequest` off `@MainActor`.
    static func finishLoading(
        _ request: SynchronousDropRequest,
        captureByteLimit: Int,
        maxAllowedBudgetBytes: Int,
        secretIgnore: SecretIgnoreConfiguration
    ) async -> LoadedDrop {
        defer { request.cancel() }
        guard !Task.isCancelled else { return LoadedDrop(kind: .rejectedUnsupported) }

        switch request.kind {
        case .immediate(let result):
            return result

        case .shelfReorder(let req):
            switch await req.value() {
            case .data(let tracked) where tracked.data.count <= DropShelfReorderPayload.maxEncodedBytes:
                return await Task.detached {
                    if let reorder = try? JSONDecoder().decode(DropShelfReorderPayload.self, from: tracked.data),
                       reorder.isCurrentProcess {
                        return LoadedDrop(kind: .shelfReorder(reorder))
                    }
                    return LoadedDrop(kind: .rejectedUnsupported)
                }.value
            default:
                return LoadedDrop(kind: .rejectedUnsupported)
            }

        case .internalLibraryItem(let req):
            switch await req.value() {
            case .data(let tracked) where tracked.data.count <= WinnelInternalDragToken.maxEncodedBytes:
                return await Task.detached {
                    if let dragToken = try? JSONDecoder().decode(WinnelInternalDragToken.self, from: tracked.data),
                       dragToken.isValidLocalDrag {
                        return LoadedDrop(kind: .internalLibraryItem(id: dragToken.itemID, occurrence: dragToken.occurrence))
                    }
                    // An invalid or revoked internal Winnel drag must NEVER fall through to external text!
                    return LoadedDrop(kind: .rejectedUnsupported)
                }.value
            default:
                return LoadedDrop(kind: .rejectedUnsupported)
            }

        case .external(let ext):
            let effectiveMaxEntry = min(DropShelfState.effectiveMaxEntryBytes(captureByteLimit: captureByteLimit), max(0, maxAllowedBudgetBytes))
            guard effectiveMaxEntry > 0 else {
                return LoadedDrop(kind: .rejectedTooLarge)
            }

            // Await primary request and all advertised textual/RTF companions, enforcing an early
            // raw-byte ceiling before moving to `Task.detached` for exact raw JSON size admission.
            var totalRawBytes = 0
            let primaryRaw: (tag: String, tracked: LedgerTrackedData)?
            switch ext.primary {
            case .fileURL(let req):
                switch await req.value() {
                case .tooLarge: return LoadedDrop(kind: .rejectedTooLarge)
                case .empty: primaryRaw = nil
                case .data(let tracked):
                    guard tracked.data.count <= effectiveMaxEntry - totalRawBytes else {
                        return LoadedDrop(kind: .rejectedTooLarge)
                    }
                    totalRawBytes += tracked.data.count
                    primaryRaw = ("public.file-url", tracked)
                }
            case .url(let req):
                switch await req.value() {
                case .tooLarge: return LoadedDrop(kind: .rejectedTooLarge)
                case .empty: primaryRaw = nil
                case .data(let tracked):
                    guard tracked.data.count <= effectiveMaxEntry - totalRawBytes else {
                        return LoadedDrop(kind: .rejectedTooLarge)
                    }
                    totalRawBytes += tracked.data.count
                    primaryRaw = ("public.url", tracked)
                }
            case .image(let repType, let req):
                switch await req.value() {
                case .tooLarge: return LoadedDrop(kind: .rejectedTooLarge)
                case .empty: return LoadedDrop(kind: .rejectedUnsupported)
                case .data(let tracked):
                    guard tracked.data.count <= effectiveMaxEntry - totalRawBytes else {
                        return LoadedDrop(kind: .rejectedTooLarge)
                    }
                    totalRawBytes += tracked.data.count
                    primaryRaw = (repType, tracked)
                }
            case .textOrRTF:
                primaryRaw = nil
            }
            guard !Task.isCancelled else { return LoadedDrop(kind: .rejectedUnsupported) }

            var acquiredRTF: LedgerTrackedData? = nil
            if let rtfReq = ext.rtfRequest {
                switch await rtfReq.value() {
                case .tooLarge: return LoadedDrop(kind: .rejectedTooLarge)
                case .empty: break
                case .data(let tracked):
                    guard tracked.data.count <= effectiveMaxEntry - totalRawBytes else {
                        return LoadedDrop(kind: .rejectedTooLarge)
                    }
                    totalRawBytes += tracked.data.count
                    acquiredRTF = tracked
                }
            }
            guard !Task.isCancelled else { return LoadedDrop(kind: .rejectedUnsupported) }

            var acquiredTexts: [(repType: String, kind: TextEncodingKind, tracked: LedgerTrackedData)] = []
            for textReq in ext.textRequests {
                guard !Task.isCancelled else { return LoadedDrop(kind: .rejectedUnsupported) }
                switch await textReq.request.value() {
                case .tooLarge: return LoadedDrop(kind: .rejectedTooLarge)
                case .empty: continue
                case .data(let tracked):
                    guard tracked.data.count <= effectiveMaxEntry - totalRawBytes else {
                        return LoadedDrop(kind: .rejectedTooLarge)
                    }
                    totalRawBytes += tracked.data.count
                    acquiredTexts.append((textReq.repType, textReq.kind, tracked))
                }
            }
            guard !Task.isCancelled else { return LoadedDrop(kind: .rejectedUnsupported) }

            let capturedPrimary = primaryRaw
            let capturedRTF = acquiredRTF
            let capturedTexts = acquiredTexts
            let capturedPrimaryKind = ext.primary
            let batchLedger = ext.batchLedger

            return await Task.detached {
                let policy = WinnelPlatform.CapturePolicy()

                // Exact raw serialized admission check (PRD §5 C-09 / ADR 002) covering EVERY
                // acquired primary and companion representation BEFORE invoking any content decoder!
                var completeAcquiredReps: [PayloadRepresentation] = []
                var allTrackedRaw: [LedgerTrackedData] = []
                if let (tag, tracked) = capturedPrimary {
                    completeAcquiredReps.append(PayloadRepresentation(type: tag, data: tracked.data))
                    allTrackedRaw.append(tracked)
                }
                if let rtfTracked = capturedRTF {
                    completeAcquiredReps.append(PayloadRepresentation(type: "public.rtf", data: rtfTracked.data))
                    allTrackedRaw.append(rtfTracked)
                }
                for item in capturedTexts {
                    completeAcquiredReps.append(PayloadRepresentation(type: item.repType, data: item.tracked.data))
                    allTrackedRaw.append(item.tracked)
                }
                guard !completeAcquiredReps.isEmpty else {
                    return LoadedDrop(kind: .rejectedUnsupported)
                }
                let completeRawPayload = ClipPayload(representations: completeAcquiredReps)
                guard let exactRawSerialized = policy.serializedSize(completeRawPayload),
                      exactRawSerialized <= effectiveMaxEntry else {
                    return LoadedDrop(kind: .rejectedTooLarge)
                }

                var companionTexts: [String] = []

                func extractCompanionTexts(excludingTextIndex: Int?, includeRTF: Bool) -> [String] {
                    var out: [String] = []
                    if includeRTF, let rtf = capturedRTF?.data, let plain = policy.safePlainTextFromRTF(rtf), !plain.isEmpty {
                        out.append(plain)
                    }
                    for (idx, item) in capturedTexts.enumerated() where idx != excludingTextIndex {
                        switch item.kind {
                        case .utf8:
                            if !item.tracked.data.contains(0), let s = String(data: item.tracked.data, encoding: .utf8), !s.isEmpty {
                                out.append(s)
                            }
                        case .utf16External:
                            if let s = WinnelPlatform.CapturePolicy.decodeDeclaredUTF16(item.tracked.data, external: true), !s.isEmpty {
                                out.append(s)
                            }
                        case .utf16Native:
                            if let s = WinnelPlatform.CapturePolicy.decodeDeclaredUTF16(item.tracked.data, external: false), !s.isEmpty {
                                out.append(s)
                            }
                        case .genericStrict:
                            if let s = WinnelPlatform.CapturePolicy.decodeStrictGenericPlainText(item.tracked.data), !s.isEmpty {
                                out.append(s)
                            }
                        }
                    }
                    return out
                }

                // 1. File URL primary
                if case .fileURL = capturedPrimaryKind, let (_, rawTracked) = capturedPrimary {
                    guard let fileURL = Self.parseURLData(rawTracked.data), fileURL.isFileURL else {
                        return LoadedDrop(kind: .rejectedUnsupported)
                    }
                    companionTexts = extractCompanionTexts(excludingTextIndex: nil, includeRTF: true)
                    let normalized = (fileURL as NSURL).filePathURL ?? fileURL
                    let ref = FileReference(
                        urlString: normalized.absoluteString,
                        displayName: normalized.lastPathComponent,
                        availability: .available
                    )
                    let admitted = policy.admitDroppedPayload(
                        rawRepresentations: [],
                        fileReferences: [ref],
                        additionalCompanionTexts: companionTexts,
                        byteLimit: effectiveMaxEntry,
                        secretIgnore: secretIgnore
                    )
                    return Self.mapAdmission(admitted, preferredTitle: ref.displayName, companionTexts: companionTexts, batchLedger: batchLedger, releasingRaw: allTrackedRaw)
                }

                // 2. Web/Mail URL primary (also inspects any advertised companion text/RTF for secrets!)
                if case .url = capturedPrimaryKind, let (_, rawTracked) = capturedPrimary {
                    guard let url = Self.parseURLData(rawTracked.data), !url.isFileURL else {
                        return LoadedDrop(kind: .rejectedUnsupported)
                    }
                    companionTexts = extractCompanionTexts(excludingTextIndex: nil, includeRTF: true)
                    let raw = url.absoluteString
                    let reps = [
                        PayloadRepresentation(type: "public.url", data: Data(raw.utf8)),
                        PayloadRepresentation(type: "public.utf8-plain-text", data: Data(raw.utf8)),
                    ]
                    let admitted = policy.admitDroppedPayload(
                        rawRepresentations: reps,
                        fileReferences: [],
                        additionalCompanionTexts: companionTexts,
                        byteLimit: effectiveMaxEntry,
                        secretIgnore: secretIgnore
                    )
                    return Self.mapAdmission(admitted, preferredTitle: url.host ?? raw, companionTexts: companionTexts, batchLedger: batchLedger, releasingRaw: allTrackedRaw)
                }

                // 3. Image primary (also inspects any advertised companion text/RTF for secrets!)
                if case .image(let repType, _) = capturedPrimaryKind, let (_, tracked) = capturedPrimary {
                    companionTexts = extractCompanionTexts(excludingTextIndex: nil, includeRTF: true)
                    let reps = [PayloadRepresentation(type: repType, data: tracked.data)]
                    let admitted = policy.admitDroppedPayload(
                        rawRepresentations: reps,
                        fileReferences: [],
                        additionalCompanionTexts: companionTexts,
                        byteLimit: effectiveMaxEntry,
                        secretIgnore: secretIgnore
                    )
                    let title: String?
                    if case .admitted = admitted {
                        title = policy.imageDescriptor(tracked.data, type: repType) ?? "Image"
                    } else {
                        title = nil
                    }
                    return Self.mapAdmission(admitted, preferredTitle: title, companionTexts: companionTexts, batchLedger: batchLedger, releasingRaw: allTrackedRaw)
                }

                // 4. Text / RTF primary: select the FIRST strictly decodable text flavor in priority
                //    order (so a malformed higher-priority flavor never suppresses a valid alternative),
                //    while still scanning ALL other valid text companions against Secret Ignore Rules!
                var allReps: [PayloadRepresentation] = []
                if let rtfTracked = capturedRTF {
                    allReps.append(PayloadRepresentation(type: "public.rtf", data: rtfTracked.data))
                }
                var primaryTextIndex: Int? = nil
                for (idx, item) in capturedTexts.enumerated() {
                    switch item.kind {
                    case .utf8:
                        guard !item.tracked.data.isEmpty, !item.tracked.data.contains(0), String(data: item.tracked.data, encoding: .utf8) != nil else { continue }
                        allReps.append(PayloadRepresentation(type: item.repType, data: item.tracked.data))
                        primaryTextIndex = idx
                    case .genericStrict:
                        guard WinnelPlatform.CapturePolicy.decodeStrictGenericPlainText(item.tracked.data) != nil else { continue }
                        allReps.append(PayloadRepresentation(type: item.repType, data: item.tracked.data))
                        primaryTextIndex = idx
                    case .utf16External:
                        guard let decoded = WinnelPlatform.CapturePolicy.decodeDeclaredUTF16(item.tracked.data, external: true) else { continue }
                        allReps.append(PayloadRepresentation(type: "public.utf8-plain-text", data: Data(decoded.utf8)))
                        primaryTextIndex = idx
                    case .utf16Native:
                        guard let decoded = WinnelPlatform.CapturePolicy.decodeDeclaredUTF16(item.tracked.data, external: false) else { continue }
                        allReps.append(PayloadRepresentation(type: "public.utf8-plain-text", data: Data(decoded.utf8)))
                        primaryTextIndex = idx
                    }
                    break
                }
                guard !allReps.isEmpty else {
                    return LoadedDrop(kind: .rejectedUnsupported)
                }
                companionTexts = extractCompanionTexts(excludingTextIndex: primaryTextIndex, includeRTF: false)
                let admitted = policy.admitDroppedPayload(
                    rawRepresentations: allReps,
                    fileReferences: [],
                    additionalCompanionTexts: companionTexts,
                    byteLimit: effectiveMaxEntry,
                    secretIgnore: secretIgnore
                )
                return Self.mapAdmission(admitted, preferredTitle: nil, companionTexts: companionTexts, batchLedger: batchLedger, releasingRaw: allTrackedRaw)
            }.value
        }
    }

    /// Convenience single-provider entry point (starts synchronously and awaits admission).
    static func loadSingle(
        provider: NSItemProvider,
        captureByteLimit: Int,
        maxAllowedBudgetBytes: Int,
        secretIgnore: SecretIgnoreConfiguration
    ) async -> LoadedDrop {
        let effectiveMax = min(DropShelfState.effectiveMaxEntryBytes(captureByteLimit: captureByteLimit), max(0, maxAllowedBudgetBytes))
        let ledger = BatchRAMByteLedger(maxBytes: max(effectiveMax, DropShelfState.maxTotalSerializedBytes))
        let request = beginLoading(provider: provider, maxRawEntryBytes: effectiveMax, batchLedger: ledger)
        return await finishLoading(
            request,
            captureByteLimit: captureByteLimit,
            maxAllowedBudgetBytes: maxAllowedBudgetBytes,
            secretIgnore: secretIgnore
        )
    }

    nonisolated private static func parseURLData(_ data: Data) -> URL? {
        if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !str.isEmpty,
           let parsed = URL(string: str), parsed.scheme != nil {
            return parsed
        }
        // AppKit/Finder sometimes serialize URLs as a tiny property list (`[urlString, baseString]`).
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            if let arr = plist as? [String], let first = arr.first?.trimmingCharacters(in: .whitespacesAndNewlines),
               !first.isEmpty, let parsed = URL(string: first), parsed.scheme != nil {
                return parsed
            }
            if let single = plist as? String {
                let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let parsed = URL(string: trimmed), parsed.scheme != nil {
                    return parsed
                }
            }
        }
        return nil
    }

    nonisolated private static func mapAdmission(
        _ result: WinnelPlatform.CapturePolicy.DroppedPayloadAdmissionResult,
        preferredTitle: String?,
        companionTexts: [String],
        batchLedger: BatchRAMByteLedger,
        releasingRaw: [LedgerTrackedData]
    ) -> LoadedDrop {
        switch result {
        case let .admitted(payload, bytes, _):
            // Charge BOTH the normalized serialized payload AND any decoded companion text strings
            // retained for async privacy rechecks against the 64 MiB ledger until released/shrunk.
            let companionUTF8Bytes = companionTexts.reduce(0) { $0 + $1.utf8.count }
            guard companionUTF8Bytes <= Int.max - bytes,
                  let hold = batchLedger.tryExchange(releasing: releasingRaw, reserving: bytes + companionUTF8Bytes) else {
                return LoadedDrop(kind: .rejectedTooLarge)
            }
            let resolvedTitle: String? = {
                if let preferredTitle, !preferredTitle.isEmpty {
                    let sanitized = DropShelfState.sanitizeTitle(preferredTitle)
                    if !sanitized.isEmpty { return sanitized }
                }
                let bounded = DropShelfState.boundedTitle(from: payload)
                return bounded.isEmpty ? nil : bounded
            }()
            return LoadedDrop(kind: .external(
                payload: payload,
                serializedByteCount: bytes,
                title: resolvedTitle,
                companionTexts: companionTexts,
                ledgerHold: hold
            ))
        case .secretMatched:
            return LoadedDrop(kind: .rejectedSecret)
        case .oversized:
            return LoadedDrop(kind: .rejectedTooLarge)
        case .unsupported:
            return LoadedDrop(kind: .rejectedUnsupported)
        }
    }

    static func loadData(
        using starter: (@escaping @Sendable (Data?) -> Void) -> Progress?
    ) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let box = OnceDropContinuationBox<Data?>(canceledFallback: nil)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Install continuation BEFORE invoking the provider so synchronous/inline
                // completions or early cancellations ALWAYS resume exactly once.
                box.installContinuation(continuation)
                let progress = starter { data in
                    box.resumeOnce(with: data)
                }
                box.attachProgress(progress)
                if Task.isCancelled {
                    box.cancel()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}

/// Ephemeral RAM-only floating Drop Shelf surface.
/// Clears ALL entries on quit, screen lock, sleep, user switch, and Library Lock.
struct DropShelfView: View {
    @ObservedObject var model: AppModel
    @State private var isDropTargeted = false
    @State private var showingNewStackSheet = false
    private var textScale: CGFloat { model.state.settings.effectiveInterfaceTextSize.scale }

    var body: some View {
        Group {
            if model.isHardRecovery {
                RecoveryView(model: model)
            } else if model.isLibraryLocked {
                LockedLibraryView(model: model)
            } else {
                shelfContent
            }
        }
        .frame(minWidth: 280, minHeight: 260)
        .onChange(of: model.editorInvalidationGeneration) { _, _ in
            showingNewStackSheet = false
        }
        .sheet(isPresented: $showingNewStackSheet) {
            NamedTextSheet(
                title: String(localized: "Save Shelf to New Stack", bundle: L10n.bundle),
                fieldLabel: String(localized: "Stack name", bundle: L10n.bundle),
                actionLabel: String(localized: "Create & Save", bundle: L10n.bundle),
                initialValue: ""
            ) { name in
                model.saveDropShelfToNewStack(named: name)
            }
        }
    }

    private var shelfContent: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if model.dropShelf.isEmpty {
                emptyDropZone
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        let entries = model.dropShelf.entries
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            entryRow(entry, index: index, totalCount: entries.count)
                        }
                    }
                    .padding(10)
                }
            }
            if let feedback = model.dropShelfFeedback, !feedback.isEmpty {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Text(feedback)
                        .font(.system(size: 11 * textScale))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        model.clearDropShelfFeedback()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9 * textScale, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Dismiss notice", bundle: L10n.bundle))
                    .accessibilityLabel(String(localized: "Dismiss shelf notice", bundle: L10n.bundle))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(WinnelStyle.paper.opacity(0.6))
            }
            Divider()
            footerBar
        }
        .background(isDropTargeted ? WinnelStyle.accent.opacity(0.08) : WinnelStyle.canvas)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isDropTargeted ? WinnelStyle.accent : Color.clear, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .padding(4)
        )
        .onDrop(of: ExternalDropPayloadLoader.acceptedDropTypes, isTargeted: $isDropTargeted) { providers in
            model.handleDropShelfProviders(providers)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .foregroundStyle(WinnelStyle.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(localized: "Drop Shelf (RAM Only)", bundle: L10n.bundle))
                    .font(.system(size: 12.5 * textScale, weight: .semibold))
                Text(
                    model.isDropShelfLoading
                        ? String(localized: "Loading dropped items… · \(model.dropShelf.entries.count)/\(DropShelfState.maxEntries) items", bundle: L10n.bundle)
                        : String(localized: "\(model.dropShelf.entries.count)/\(DropShelfState.maxEntries) items · \(WinnelStyle.bytes(model.dropShelf.totalCommittedBytes))", bundle: L10n.bundle)
                )
                .font(.system(size: 10.5 * textScale))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            Spacer()
            if model.isDropShelfLoading {
                Button {
                    model.cancelDropShelfLoads()
                } label: {
                    Text(
                        model.dropShelf.isEmpty
                            ? String(localized: "Cancel", bundle: L10n.bundle)
                            : String(localized: "Cancel Load", bundle: L10n.bundle)
                    )
                    .font(.system(size: 11 * textScale, weight: .medium))
                }
                .buttonStyle(.bordered)
                .disabled(model.dropShelfSaving)
            }
            if !model.dropShelf.isEmpty {
                Button {
                    model.clearDropShelf()
                } label: {
                    Text(String(localized: "Clear", bundle: L10n.bundle))
                        .font(.system(size: 11 * textScale, weight: .medium))
                }
                .buttonStyle(.bordered)
                .disabled(model.dropShelfSaving)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var emptyDropZone: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(isDropTargeted ? WinnelStyle.accent : .secondary)
                .accessibilityHidden(true)
            Text(String(localized: "Drop text, links, images, files or clips here", bundle: L10n.bundle))
                .font(.system(size: 12.5 * textScale, weight: .medium))
                .multilineTextAlignment(.center)
            Text(String(localized: "Stays in memory only and clears automatically on quit, sleep or lock.", bundle: L10n.bundle))
                .font(.system(size: 11 * textScale))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 230)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func entryRow(_ entry: DropShelfEntry, index: Int, totalCount: Int) -> some View {
        let safeTitle = WinnelStyle.displayText(entry.title)
        return HStack(spacing: 6) {
            ClipTypeBadge(kind: entry.kind, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(safeTitle)
                    .font(.system(size: 12 * textScale, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    Text(entry.libraryItemID != nil
                         ? String(localized: "Library clip", bundle: L10n.bundle)
                         : String(localized: "Staged external", bundle: L10n.bundle))
                    Text(verbatim: "·").accessibilityHidden(true)
                    Text(WinnelStyle.bytes(entry.serializedByteCount)).monospacedDigit()
                }
                .font(.system(size: 10.5 * textScale))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if totalCount > 1 {
                Button {
                    model.moveDropShelfEntry(entry.id, by: -1)
                } label: {
                    Image(systemName: "chevron.up").font(.system(size: 10 * textScale))
                }
                .buttonStyle(.borderless)
                .disabled(index == 0 || model.dropShelfSaving)
                .help(String(localized: "Move Up", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Move \(safeTitle) up", bundle: L10n.bundle))

                Button {
                    model.moveDropShelfEntry(entry.id, by: 1)
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 10 * textScale))
                }
                .buttonStyle(.borderless)
                .disabled(index >= totalCount - 1 || model.dropShelfSaving)
                .help(String(localized: "Move Down", bundle: L10n.bundle))
                .accessibilityLabel(String(localized: "Move \(safeTitle) down", bundle: L10n.bundle))
            }
            Button {
                model.copyDropShelfEntry(entry.id)
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 11 * textScale))
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Copy", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Copy \(safeTitle)", bundle: L10n.bundle))

            Button {
                model.removeDropShelfEntry(entry.id)
            } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 12 * textScale)).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(model.dropShelfSaving)
            .help(String(localized: "Remove from Drop Shelf", bundle: L10n.bundle))
            .accessibilityLabel(String(localized: "Remove \(safeTitle) from Drop Shelf", bundle: L10n.bundle))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(WinnelStyle.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WinnelStyle.paperEdge, lineWidth: 0.5))
        .accessibilityAction(named: Text(String(localized: "Move Up", bundle: L10n.bundle))) {
            model.moveDropShelfEntry(entry.id, by: -1)
        }
        .accessibilityAction(named: Text(String(localized: "Move Down", bundle: L10n.bundle))) {
            model.moveDropShelfEntry(entry.id, by: 1)
        }
        .onDrag {
            buildDragProvider(for: entry)
        }
        .onDrop(of: ExternalDropPayloadLoader.acceptedDropTypes, isTargeted: nil) { providers in
            model.handleDropShelfRowProviders(providers, targetEntryID: entry.id)
        }
    }

    private func buildDragProvider(for entry: DropShelfEntry) -> NSItemProvider {
        guard !model.dropShelfSaving else { return NSItemProvider() }
        let shelfGen = model.dropShelfGeneration
        let entryID = entry.id
        let currentAccessGen = model.accessGeneration
        let provider = NSItemProvider()

        // Always register own-process reorder representation so row reordering never relies on stale view state.
        let reorder = DropShelfReorderPayload(entryID: entryID, shelfGeneration: shelfGen)
        if let reorderData = try? JSONEncoder().encode(reorder) {
            provider.registerDataRepresentation(forTypeIdentifier: DropShelfReorderPayload.contentType.identifier, visibility: .ownProcess) { completion in
                DropShelfDragGate.shared.deliverIfAuthorized(
                    accessGeneration: currentAccessGen,
                    entryID: entryID,
                    data: reorderData,
                    completion: completion
                )
                return nil
            }
        }

        if let itemID = entry.libraryItemID,
           let live = model.indexCache.itemsByID[itemID],
           live.occurrenceToken == entry.libraryOccurrence,
           model.isOrdinarilyEligibleStrict(live, at: model.nowProvider(), savedIDs: model.indexCache.savedIDs),
           WinnelItemDragID.AccessGate.shared.isAuthorized(for: currentAccessGen, itemID: itemID, occurrence: entry.libraryOccurrence),
           DropShelfDragGate.shared.isEntryAuthorized(entryID: entryID, now: model.nowProvider()) {
            let dragID = model.dragPayload(for: live)
            let libOccurrence = entry.libraryOccurrence
            if let encoded = try? JSONEncoder().encode(dragID.internalToken) {
                provider.registerDataRepresentation(forTypeIdentifier: WinnelItemDragID.dragContentType.identifier, visibility: .ownProcess) { completion in
                    DropShelfDragGate.shared.deliverIfAuthorized(
                        accessGeneration: dragID.accessGeneration,
                        entryID: entryID,
                        libraryItemID: itemID,
                        libraryOccurrence: libOccurrence,
                        data: encoded,
                        completion: completion
                    )
                    return nil
                }
            }
            if let utf8Data = dragID.outboundUTF8 {
                provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                    DropShelfDragGate.shared.deliverIfAuthorized(
                        accessGeneration: dragID.accessGeneration,
                        entryID: entryID,
                        libraryItemID: itemID,
                        libraryOccurrence: libOccurrence,
                        data: utf8Data,
                        completion: completion
                    )
                    return nil
                }
            }
            if let urlData = dragID.outboundURLData {
                provider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
                    DropShelfDragGate.shared.deliverIfAuthorized(
                        accessGeneration: dragID.accessGeneration,
                        entryID: entryID,
                        libraryItemID: itemID,
                        libraryOccurrence: libOccurrence,
                        data: urlData,
                        completion: completion
                    )
                    return nil
                }
            }
            return provider
        }

        if let external = entry.externalPayload,
           DropShelfDragGate.shared.isEntryAuthorized(entryID: entryID) {
            DropShelfOutboundProviderBuilder.attachExternalRepresentations(
                external,
                to: provider,
                entryID: entryID,
                accessGeneration: currentAccessGen
            )
        }
        return provider
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.state.stacks) { stack in
                    Button(WinnelStyle.displayText(stack.name)) {
                        model.saveDropShelf(intoStackID: stack.id)
                    }
                }
                if !model.state.stacks.isEmpty { Divider() }
                Button(String(localized: "New Stack…", bundle: L10n.bundle)) {
                    showingNewStackSheet = true
                }
            } label: {
                Label(
                    model.dropShelfSaving
                        ? String(localized: "Saving…", bundle: L10n.bundle)
                        : String(localized: "Save to Stack", bundle: L10n.bundle),
                    systemImage: "square.stack.3d.up"
                )
                .font(.system(size: 11 * textScale, weight: .medium))
            }
            .disabled(model.dropShelf.isEmpty || model.isDropShelfLoading || model.dropShelfSaving || model.editsLocked)

            Spacer(minLength: 4)

            Button {
                model.saveDropShelf(intoStackID: nil)
            } label: {
                Text(String(localized: "Save to History", bundle: L10n.bundle))
                    .font(.system(size: 11 * textScale, weight: .medium))
            }
            .buttonStyle(.bordered)
            .disabled(model.dropShelf.isEmpty || model.isDropShelfLoading || model.dropShelfSaving || model.editsLocked)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Shared outbound drag representation builder for staged external Drop Shelf entries.
/// Pre-validates URL and file-URL representations before registration and ALWAYS rechecks BOTH
/// `WinnelItemDragID.AccessGate` and `DropShelfDragGate` immediately before calling `completion`
/// (including after any generic-text conversion) so lock or shelf-entry removal revokes delivery.
enum DropShelfOutboundProviderBuilder {
    static func attachExternalRepresentations(
        _ external: ClipPayload,
        to provider: NSItemProvider,
        entryID: UUID,
        accessGeneration: UInt64
    ) {
        // Pre-validate `.fileURL` so file entries staged on the shelf can be dragged out to Finder/Mail.
        if let firstFile = external.fileReferences.first,
           let fileURL = URL(string: firstFile.urlString),
           fileURL.isFileURL {
            let fileURLData = Data(fileURL.absoluteString.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
                DropShelfDragGate.shared.deliverIfAuthorized(
                    accessGeneration: accessGeneration,
                    entryID: entryID,
                    data: fileURLData,
                    completion: completion
                )
                return nil
            }
        }
        // Pre-validate `.url` once at drag start so disallowed schemes (e.g. ssh://, slack://)
        // never register an empty `public.url` flavor on the drag provider.
        if let urlRep = external.representations.first(where: { $0.type == "public.url" }),
           let rawStr = String(data: urlRep.data, encoding: .utf8),
           let validatedURL = LocalLinkInfo.validatedOpenURL(rawStr) {
            let validatedURLData = Data(validatedURL.absoluteString.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
                DropShelfDragGate.shared.deliverIfAuthorized(
                    accessGeneration: accessGeneration,
                    entryID: entryID,
                    data: validatedURLData,
                    completion: completion
                )
                return nil
            }
        }
        if let utf8Rep = external.representations.first(where: { $0.type == "public.utf8-plain-text" }) {
            let utf8Data = utf8Rep.data
            provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                DropShelfDragGate.shared.deliverIfAuthorized(
                    accessGeneration: accessGeneration,
                    entryID: entryID,
                    data: utf8Data,
                    completion: completion
                )
                return nil
            }
        } else if let textRep = external.representations.first(where: { $0.type == "public.text" }) {
            let rawTextData = textRep.data
            provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                guard WinnelItemDragID.AccessGate.shared.isAuthorized(for: accessGeneration),
                      DropShelfDragGate.shared.isEntryAuthorized(entryID: entryID) else {
                    completion(Data(), nil)
                    return nil
                }
                guard let decoded = WinnelPlatform.CapturePolicy.decodeStrictGenericPlainText(rawTextData) else {
                    completion(Data(), nil)
                    return nil
                }
                let converted = Data(decoded.utf8)
                // Deterministic post-conversion seam for tests, followed by an immediate serialized
                // recheck of BOTH authorization gates before delivering bytes.
                DropShelfDragGate.invokeBeforeExternalCompletionHookIfInstalled()
                DropShelfDragGate.shared.deliverIfAuthorized(
                    accessGeneration: accessGeneration,
                    entryID: entryID,
                    data: converted,
                    completion: completion
                )
                return nil
            }
        }
        for (repType, utType) in [("public.png", UTType.png), ("public.jpeg", UTType.jpeg), ("public.tiff", UTType.tiff)] {
            if let imgData = external.representations.first(where: { $0.type == repType })?.data {
                provider.registerDataRepresentation(forTypeIdentifier: utType.identifier, visibility: .all) { completion in
                    DropShelfDragGate.shared.deliverIfAuthorized(
                        accessGeneration: accessGeneration,
                        entryID: entryID,
                        data: imgData,
                        completion: completion
                    )
                    return nil
                }
                break
            }
        }
    }
}
