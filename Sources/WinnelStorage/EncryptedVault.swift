import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Darwin

public enum VaultError: Error, Equatable, Sendable {
    case keyUnavailable, invalidKey, corruptData, unsupportedVersion, unsafePath, busy
    case sizeLimit, storageLimit, missingPayload, immutablePayload, ioFailure, manifestDirectorySyncFailed, garbageCollectionFailed
    case partialReset

    /// Stable, non-secret diagnostic code safe to display in Recovery Details without local paths.
    public var diagnosticCode: String {
        switch self {
        case .keyUnavailable: "vault.keyUnavailable"
        case .invalidKey: "vault.invalidKey"
        case .corruptData: "vault.corruptData"
        case .unsupportedVersion: "vault.unsupportedVersion"
        case .unsafePath: "vault.unsafePath"
        case .busy: "vault.busy"
        case .sizeLimit: "vault.sizeLimit"
        case .storageLimit: "vault.storageLimit"
        case .missingPayload: "vault.missingPayload"
        case .immutablePayload: "vault.immutablePayload"
        case .ioFailure: "vault.ioFailure"
        case .manifestDirectorySyncFailed: "vault.manifestDirectorySyncFailed"
        case .garbageCollectionFailed: "vault.garbageCollectionFailed"
        case .partialReset: "vault.partialReset"
        }
    }
}

/// Carries the exact Keychain operation and OSStatus for a failing key request, avoiding shared
/// global diagnostic state and never including secrets or file paths.
public struct KeychainVaultError: Error, Equatable, Sendable {
    public let operation: String
    public let status: OSStatus
    public init(operation: String, status: OSStatus) { self.operation = operation; self.status = status }

    public var diagnosticCode: String {
        let detail: String
        switch status {
        case errSecInteractionNotAllowed: detail = " (interaction disallowed)"
        case errSecAuthFailed: detail = " (authentication failed)"
        case errSecUserCanceled: detail = " (user canceled)"
        case errSecDuplicateItem: detail = " (duplicate item)"
        default: detail = ""
        }
        return "vault.keychain.\(operation) (OSStatus \(status))\(detail)"
    }
}

public enum VaultCommitStage: Sendable { case beforePayloads, afterPayloads, beforeManifestRename, afterManifestRename, beforeGarbageCollection }

public protocol VaultKeyProvider: Sendable {
    func key(createIfMissing: Bool) async throws -> Data?
    func key(createIfMissing: Bool, allowInteraction: Bool) async throws -> Data?
    func clearCache() async
}

public extension VaultKeyProvider {
    func key(createIfMissing: Bool, allowInteraction: Bool) async throws -> Data? {
        try await key(createIfMissing: createIfMissing)
    }
    func clearCache() async {}
}

public struct KeychainVaultKeyProvider: VaultKeyProvider {
    private final class SessionKeyCache: @unchecked Sendable {
        private let lock = NSLock()
        private let buffer: UnsafeMutableRawPointer
        private var hasKey = false
        private var generation: UInt64 = 0
        init() {
            buffer = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 1)
            memset_s(buffer, 32, 0, 32)
        }
        deinit {
            memset_s(buffer, 32, 0, 32)
            buffer.deallocate()
        }
        func currentGeneration() -> UInt64 { lock.withLock { generation } }
        func get() -> Data? {
            lock.withLock {
                guard hasKey else { return nil }
                return Data(bytes: buffer, count: 32)
            }
        }
        func set(_ data: Data, expectedGeneration: UInt64) {
            guard data.count == 32 else { return }
            lock.withLock {
                guard generation == expectedGeneration else { return }
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(buffer, base, 32)
                        hasKey = true
                    }
                }
            }
        }
        func clear() {
            lock.withLock {
                generation &+= 1
                memset_s(buffer, 32, 0, 32)
                hasKey = false
            }
        }
    }

    public let service: String
    private let cache = SessionKeyCache()
    public init(service: String = "org.madeordinary.winnel.storage") { self.service = service }
    public func clearCache() async { cache.clear() }
    public func key(createIfMissing: Bool) async throws -> Data? {
        try await key(createIfMissing: createIfMissing, allowInteraction: false)
    }
    public func key(createIfMissing: Bool, allowInteraction: Bool) async throws -> Data? {
        if allowInteraction {
            // Explicit user Retry always refreshes from Keychain so an obsolete cached key
            // can never mask a restored or updated Keychain entry.
            cache.clear()
        } else if let cached = cache.get(), cached.count == 32 {
            return cached
        }
        let lookupGeneration = cache.currentGeneration()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "vault-key",
            kSecAttrSynchronizable as String: false]
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            read[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, data.count == 32 else { throw VaultError.invalidKey }
            cache.set(data, expectedGeneration: lookupGeneration)
            return data
        }
        guard status == errSecItemNotFound else { throw KeychainVaultError(operation: "read", status: status) }
        guard createIfMissing else { return nil }
        var bytes = Data(count: 32)
        let randomStatus = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard randomStatus == errSecSuccess else { throw KeychainVaultError(operation: "random", status: randomStatus) }
        var insert = query
        insert[kSecValueData as String] = bytes
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(insert as CFDictionary, nil)
        if added == errSecDuplicateItem { return try await key(createIfMissing: false, allowInteraction: allowInteraction) }
        guard added == errSecSuccess else { throw KeychainVaultError(operation: "add", status: added) }
        cache.set(bytes, expectedGeneration: lookupGeneration)
        return bytes
    }
}

public struct VaultLimits: Sendable {
    public var payloadBytes: Int
    public var manifestBytes: Int
    public var totalBytes: Int
    public init(payloadBytes: Int = 20 * 1024 * 1024, manifestBytes: Int = 32 * 1024 * 1024,
                totalBytes: Int = 2 * 1024 * 1024 * 1024) {
        self.payloadBytes = payloadBytes; self.manifestBytes = manifestBytes; self.totalBytes = totalBytes
    }
}

/// All files are ciphertext; UUID payloads are immutable. The manifest rename is the transaction boundary.
/// Callers must retain IDs referenced by the manifest. A failed garbage collection means the new manifest committed.
public actor EncryptedVault {
    private let provider: any VaultKeyProvider
    private let limits: VaultLimits
    private let failureInjector: (@Sendable (VaultCommitStage) throws -> Void)?
    private let fd: Int32
    private var operationInProgress = false
    private static let header = Data([0x57, 0x4e, 0x4c, 1])
    public static let sealOverhead = 32
    private static let overhead = sealOverhead

    public init(directory: URL, keyProvider: any VaultKeyProvider = KeychainVaultKeyProvider(), limits: VaultLimits = .init(), failureInjector: (@Sendable (VaultCommitStage) throws -> Void)? = nil) throws {
        guard directory.isFileURL, limits.payloadBytes > 0, limits.payloadBytes <= Int.max - Self.overhead, limits.manifestBytes > 0, limits.manifestBytes <= Int.max - Self.overhead, limits.totalBytes > 0 else { throw VaultError.unsafePath }
        let parent = directory.deletingLastPathComponent().standardizedFileURL
        guard parent.resolvingSymlinksInPath() == parent else { throw VaultError.unsafePath }
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw VaultError.ioFailure }
        let opened = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw VaultError.unsafePath }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else { close(opened); throw VaultError.busy }
        self.fd = opened; self.provider = keyProvider; self.limits = limits; self.failureInjector = failureInjector
    }
    deinit { close(fd) }

    private func names() throws -> [String] {
        // Enumerate the held directory, never a substituted pathname.
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw VaultError.ioFailure }
        guard let stream = fdopendir(duplicate) else { close(duplicate); throw VaultError.ioFailure }
        rewinddir(stream)
        defer { closedir(stream) }
        var result: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
        return result
    }
    private func size(_ name: String) throws -> Int {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw VaultError.ioFailure }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw VaultError.unsafePath }
        guard info.st_size >= 0, info.st_size <= Int.max else { throw VaultError.sizeLimit }
        return Int(info.st_size)
    }
    public func usageBytes() throws -> Int {
        try names().reduce(0) { total, name in
            let bytes = try size(name)
            guard bytes <= Int.max - total else { throw VaultError.storageLimit }
            return total + bytes
        }
    }
    public func payloadFileSizes() throws -> (totalBytes: Int, manifestBytes: Int, payloadSizes: [UUID: Int]) {
        let existing = try names()
        var total = 0
        var manifestSize = 0
        var payloadSizes: [UUID: Int] = [:]
        for name in existing {
            let bytes = try size(name)
            guard bytes <= Int.max - total else { throw VaultError.storageLimit }
            total += bytes
            if name == "manifest.sealed" {
                manifestSize = bytes
            } else if name.hasSuffix(".sealed"), let id = UUID(uuidString: String(name.dropLast(7))) {
                payloadSizes[id] = bytes
            }
        }
        return (total, manifestSize, payloadSizes)
    }
    public func hasOrphanArtifacts(retaining: Set<UUID>) throws -> Bool {
        let keep = Set(retaining.map(payloadName)).union(["manifest.sealed"])
        for name in try names() where !keep.contains(name) {
            if isStageName(name) || (name.hasSuffix(".sealed") && UUID(uuidString: String(name.dropLast(7))) != nil) {
                return true
            }
        }
        return false
    }
    /// Removes app-owned leftover stage files and unreferenced sealed payloads directly without
    /// rewriting `manifest.sealed`, so orphan cleanup succeeds even when the vault is at capacity.
    public func removeOrphanArtifacts(retaining: Set<UUID>) throws {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        let keep = Set(retaining.map(payloadName)).union(["manifest.sealed"])
        var removedAny = false
        for name in try names() where !keep.contains(name) {
            guard isStageName(name) || (name.hasSuffix(".sealed") && UUID(uuidString: String(name.dropLast(7))) != nil) else { continue }
            _ = try size(name)
            guard unlinkat(fd, name, 0) == 0 else { throw VaultError.garbageCollectionFailed }
            removedAny = true
        }
        if removedAny {
            guard fsync(fd) == 0 else { throw VaultError.garbageCollectionFailed }
        }
    }
    /// Explicitly synchronizes the vault directory entry table so a previously visible manifest
    /// rename whose directory `fsync` failed can be confirmed durable without rewriting `manifest.sealed`.
    public func syncManifestDirectory() throws {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        do { try failureInjector?(.afterManifestRename) } catch { throw VaultError.manifestDirectorySyncFailed }
        guard fsync(fd) == 0 else { throw VaultError.manifestDirectorySyncFailed }
    }
    public func clearCachedKey() async { await provider.clearCache() }
    private func key(create: Bool, allowInteraction: Bool = false) async throws -> SymmetricKey {
        let shouldCreate: Bool
        if create {
            let existing = try names()
            shouldCreate = existing.isEmpty
        } else {
            shouldCreate = false
        }
        guard let data = try await provider.key(createIfMissing: shouldCreate, allowInteraction: allowInteraction) else { throw VaultError.keyUnavailable }
        guard data.count == 32 else { throw VaultError.invalidKey }
        return SymmetricKey(data: data)
    }
    private func isStageName(_ name: String) -> Bool {
        name.hasPrefix("stage-") && Self.isUUIDString(name.utf8.dropFirst(6))
    }
    private static func isSealedPayloadName(_ name: String) -> Bool {
        let utf8 = name.utf8
        guard utf8.count == 43, name.hasSuffix(".sealed") else { return false }
        return isUUIDString(utf8.prefix(36))
    }
    private static func isUUIDString<S: Collection>(_ bytes: S) -> Bool where S.Element == UInt8 {
        guard bytes.count == 36 else { return false }
        var idx = bytes.startIndex
        for pos in 0..<36 {
            let b = bytes[idx]
            if pos == 8 || pos == 13 || pos == 18 || pos == 23 {
                if b != 0x2D { return false } // '-'
            } else {
                let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
                if !isHex { return false }
            }
            bytes.formIndex(after: &idx)
        }
        return true
    }
    private func payloadName(_ id: UUID) -> String { id.uuidString.lowercased() + ".sealed" }
    private func read(_ name: String, bound: Int) throws -> Data {
        let count = try size(name)
        guard count <= bound else { throw VaultError.sizeLimit }
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw VaultError.ioFailure }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == count else { throw VaultError.unsafePath }
        var data = Data(count: count)
        let success = data.withUnsafeMutableBytes { buffer -> Bool in
            var offset = 0
            while offset < count {
                let n = Darwin.read(file, buffer.baseAddress!.advanced(by: offset), count - offset)
                if n <= 0 { return false }; offset += n
            }
            return true
        }
        guard success else { throw VaultError.ioFailure }
        return data
    }
    private func seal(_ data: Data, role: String, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(data, using: key, authenticating: Self.header + Data(role.utf8))
        guard let combined = box.combined else { throw VaultError.corruptData }
        return Self.header + combined
    }
    private func unseal(_ data: Data, role: String, key: SymmetricKey) throws -> Data {
        guard data.count >= Self.overhead, data.prefix(3) == Self.header.prefix(3) else { throw VaultError.corruptData }
        guard data[3] == 1 else { throw VaultError.unsupportedVersion }
        do { return try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(4)), using: key, authenticating: Self.header + Data(role.utf8)) }
        catch { throw VaultError.corruptData }
    }
    public func loadManifest(allowInteractiveKey: Bool = false) async throws -> Data? {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        let existing = try names()
        guard !existing.isEmpty else { return nil }
        let secret = try await key(create: false, allowInteraction: allowInteractiveKey)
        guard existing.contains("manifest.sealed") else { throw VaultError.corruptData }
        do {
            return try unseal(read("manifest.sealed", bound: limits.manifestBytes + Self.overhead), role: "manifest", key: secret)
        } catch VaultError.corruptData {
            await provider.clearCache()
            throw VaultError.corruptData
        }
    }
    public func readPayload(id: UUID, allowInteractiveKey: Bool = false) async throws -> Data {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        let secret = try await key(create: false, allowInteraction: allowInteractiveKey)
        let name = payloadName(id)
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw errno == ENOENT ? VaultError.missingPayload : VaultError.ioFailure
        }
        do {
            return try unseal(read(name, bound: limits.payloadBytes + Self.overhead), role: name, key: secret)
        } catch VaultError.corruptData {
            await provider.clearCache()
            throw VaultError.corruptData
        }
    }
    private func write(_ data: Data, name: String) throws {
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw VaultError.ioFailure }
        defer { close(file) }
        let success = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(file, buffer.baseAddress!.advanced(by: offset), data.count - offset)
                if n <= 0 { return false }; offset += n
            }
            // Flush through the device write cache before making the manifest reachable.
            // An unsupported/full-sync failure is a storage error, never a silent weaker write.
            return fsync(file) == 0 && fcntl(file, F_FULLFSYNC) == 0
        }
        guard success else { throw VaultError.ioFailure }
    }
    @discardableResult
    public func commit(manifest: Data, newPayloads: [UUID: Data], retaining: Set<UUID>, allowInteractiveKey: Bool = false, isStillAuthorized: @Sendable () async -> Bool = { true }) async throws -> Int {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        guard manifest.count <= limits.manifestBytes, newPayloads.values.allSatisfy({ $0.count <= limits.payloadBytes }), Set(newPayloads.keys).isSubset(of: retaining) else { throw VaultError.sizeLimit }
        let secret = try await key(create: true, allowInteraction: allowInteractiveKey)
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        let before = try names()
        var beforeSizes: [String: Int] = [:]
        beforeSizes.reserveCapacity(before.count)
        var current = 0
        for name in before {
            guard name == "manifest.sealed" || isStageName(name) || Self.isSealedPayloadName(name) else { throw VaultError.unsafePath }
            let fileBytes = try size(name)
            guard fileBytes <= Int.max - current else { throw VaultError.storageLimit }
            current += fileBytes
            beforeSizes[name] = fileBytes
        }
        if !before.isEmpty {
            guard beforeSizes["manifest.sealed"] != nil else { throw VaultError.corruptData }
            do {
                _ = try unseal(read("manifest.sealed", bound: limits.manifestBytes + Self.overhead), role: "manifest", key: secret)
            } catch VaultError.corruptData {
                await provider.clearCache()
                throw VaultError.corruptData
            }
        }
        // Compute filename once per retained UUID and verify presence BEFORE byte accounting so a
        // missing live payload is always reported as `.missingPayload` regardless of Set iteration order.
        var keep = Set<String>(minimumCapacity: retaining.count + 1)
        keep.insert("manifest.sealed")
        var retainedEntries: [(id: UUID, name: String, existingBytes: Int?)] = []
        retainedEntries.reserveCapacity(retaining.count)
        for id in retaining {
            let name = payloadName(id)
            keep.insert(name)
            if let existingBytes = beforeSizes[name] {
                guard existingBytes <= limits.payloadBytes + Self.overhead else { throw VaultError.sizeLimit }
                retainedEntries.append((id: id, name: name, existingBytes: existingBytes))
            } else if newPayloads[id] != nil {
                retainedEntries.append((id: id, name: name, existingBytes: nil))
            } else {
                throw VaultError.missingPayload
            }
        }
        var additions: [(id: UUID, name: String, data: Data)] = []
        additions.reserveCapacity(newPayloads.count)
        let manifestBytes = manifest.count + Self.overhead
        var extra = manifestBytes
        var finalBytes = manifestBytes
        for entry in retainedEntries {
            if let existingBytes = entry.existingBytes {
                if let replacement = newPayloads[entry.id] {
                    do {
                        let old = try unseal(read(entry.name, bound: limits.payloadBytes + Self.overhead), role: entry.name, key: secret)
                        if replacement != old { throw VaultError.immutablePayload }
                    } catch VaultError.corruptData {
                        await provider.clearCache()
                        throw VaultError.corruptData
                    }
                }
                guard existingBytes <= limits.totalBytes, finalBytes <= limits.totalBytes - existingBytes else { throw VaultError.storageLimit }
                finalBytes += existingBytes
            } else if let added = newPayloads[entry.id] {
                let bytes = added.count + Self.overhead
                guard bytes <= limits.totalBytes, extra <= limits.totalBytes - bytes else { throw VaultError.storageLimit }
                extra += bytes
                guard finalBytes <= limits.totalBytes - bytes else { throw VaultError.storageLimit }
                finalBytes += bytes
                additions.append((id: entry.id, name: entry.name, data: added))
            }
        }
        guard extra <= limits.totalBytes, current <= limits.totalBytes - extra else { throw VaultError.storageLimit }
        // Reserve space for a second copy of the next manifest. Otherwise a nearly full
        // vault could accept growth and later reject a shrinking deletion transaction.
        guard manifestBytes <= limits.totalBytes, finalBytes <= limits.totalBytes - manifestBytes else { throw VaultError.storageLimit }
        var created: [String] = []
        let stage = "stage-" + UUID().uuidString.lowercased()
        do {
            try failureInjector?(.beforePayloads)
            for addition in additions {
                created.append(addition.name)
                try write(seal(addition.data, role: addition.name, key: secret), name: addition.name)
            }
            try failureInjector?(.afterPayloads)
            created.append(stage)
            try write(seal(manifest, role: "manifest", key: secret), name: stage)
            try failureInjector?(.beforeManifestRename)
            guard fsync(fd) == 0 else { throw VaultError.ioFailure }
            // Authorization is linearized at this final check; rename follows without suspension.
            guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
            guard renameat(fd, stage, fd, "manifest.sealed") == 0 else { throw VaultError.ioFailure }
        } catch {
            for name in created { _ = unlinkat(fd, name, 0) }
            throw error
        }
        do { try failureInjector?(.afterManifestRename) } catch { throw VaultError.manifestDirectorySyncFailed }
        guard fsync(fd) == 0 else { throw VaultError.manifestDirectorySyncFailed }
        do {
        try failureInjector?(.beforeGarbageCollection)
        for name in try names() where !keep.contains(name) {
            // Only app-owned artifact names are eligible; unknown files require recovery.
            guard isStageName(name) || Self.isSealedPayloadName(name) else { throw VaultError.garbageCollectionFailed }
            _ = try size(name)
            guard unlinkat(fd, name, 0) == 0 else { throw VaultError.garbageCollectionFailed }
        }
        guard fsync(fd) == 0 else { throw VaultError.garbageCollectionFailed }
        } catch { throw VaultError.garbageCollectionFailed }
        return finalBytes
    }
    /// Copies only encrypted app-owned artifacts; never asks for the unavailable key.
    /// Destination is a new explicit user-selected folder. Bounded record-at-a-time copying.
    public func exportEncryptedRecovery(to directory: URL) throws {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        let manager = FileManager.default
        let parent = directory.deletingLastPathComponent().standardizedFileURL
        guard directory.isFileURL, parent.resolvingSymlinksInPath() == parent,
              !manager.fileExists(atPath: directory.path) else { throw VaultError.unsafePath }
        let files = try names()
        guard try usageBytes() <= limits.totalBytes else { throw VaultError.storageLimit }
        for name in files {
            guard name == "manifest.sealed" || isStageName(name) || (name.hasSuffix(".sealed") && UUID(uuidString: String(name.dropLast(7))) != nil) else { throw VaultError.unsafePath }
            _ = try size(name)
        }
        let staging = parent.appendingPathComponent(".winnel-recovery-" + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for name in files {
                let bytes = try read(name, bound: max(limits.payloadBytes, limits.manifestBytes) + Self.overhead)
                try bytes.write(to: staging.appendingPathComponent(name), options: .withoutOverwriting)
            }
            try manager.moveItem(at: staging, to: directory)
        } catch { try? manager.removeItem(at: staging); throw error }
    }
    /// Explicit UI-confirmed reset removes active app artifacts, retaining the app key for later capture.
    /// Rechecks `isStillAuthorized` immediately before the first destructive `unlinkat` so a screen lock
    /// or authorization revocation arriving while clearing cache or validating files still aborts cleanly.
    /// If deletion fails after removing at least one file, throws `.partialReset` so Recovery never
    /// falsely claims existing content was preserved.
    public func reset(isStillAuthorized: @Sendable () async -> Bool = { true }) async throws {
        guard !operationInProgress else { throw VaultError.busy }; operationInProgress = true
        defer { operationInProgress = false }
        await provider.clearCache()
        let files = try names()
        for name in files {
            guard name == "manifest.sealed" || isStageName(name) || (name.hasSuffix(".sealed") && UUID(uuidString: String(name.dropLast(7))) != nil) else { throw VaultError.unsafePath }
            _ = try size(name)
        }
        guard await isStillAuthorized(), !Task.isCancelled else { throw CancellationError() }
        var removedAny = false
        for name in files {
            guard unlinkat(fd, name, 0) == 0 else { throw removedAny ? VaultError.partialReset : VaultError.ioFailure }
            removedAny = true
        }
        guard fsync(fd) == 0 else { throw removedAny ? VaultError.partialReset : VaultError.ioFailure }
    }
}
