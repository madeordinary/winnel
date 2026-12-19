# Changelog

All notable changes to Winnel are documented in this file. Release signatures, checksums, and verification bounds are recorded in [docs/verification.md](docs/verification.md).

## [Unreleased] — Phase 1 Reliability, Capture & Vault Speed (`v0.2.1` target)

### Fixed
- **Data safety (multi-item stack deletion):** Fixed `LibraryState.deleteStack` and `setMemberships` reconciling released items one-by-one, which could purge still-young members before they returned to Recent history.
- **Vault write performance:** Eliminated repeated full-vault payload decryption on every `EncryptedVault.commit` (checking only newly written or colliding payloads plus stat size bounds while preserving payload immutability checks and full read authentication).
- **Keychain recovery & session caching:** Explicit **Try Again** in Recovery now clears any stale cached key and permits interactive macOS Keychain unlock instead of permanently failing with `errSecInteractionNotAllowed`; `KeychainVaultKeyProvider` caches the unlocked session key in a generation-guarded 32-byte buffer zeroed in place via `memset_s` on lock, sleep, auth failure, reset, and shutdown.
- **Background clipboard capture reliability:** Removed the inverted `!(NSApp?.isActive ?? false)` polling condition in `CaptureMonitor` so background copying polls adaptively at 120 ms (backing off cleanly when idle), added `NSWorkspace.didActivateApplicationNotification` tracking to close sub-second and mid-read app-exclusion bypasses, added `deinit` observer cleanup, triggered an immediate poll when opening the palette, and retained RAM-bounded single-in-flight capture backpressure with visible skip feedback.
- **Finder single-file copies & multi-format image bloat:** Finder-style single-file copies (`.fileURL` without rich text, PNG/JPEG, or web URL payloads) now treat items as file-only references (preventing Finder's multi-frame icon TIFF from failing `.invalidImage` or writing duplicate items), resolve macOS `file:///.file/id=...` references via `filePathURL`, and skip redundant uncompressed `public.tiff` when valid `public.png`/`public.jpeg` is present.
- **Clipboard permission handling:** Moved `NSPasteboard.accessBehavior` reads onto `@MainActor` (rechecked before dispatch and publication), added **Open System Settings** (Privacy & Security deep link) and **Recheck access** to the `.required` UI, and safely probed permitted plain/link/file types without triggering blocked markers or Finder icon TIFFs.
- **Lifecycle, reset & recovery correctness:** Cleared stale `pauseUntil` deadlines on `Delete All Data`, recovery retry, and indefinite pause so timed pauses never auto-resume capture after reset/recovery; guarded the 30-second retention timer during lock/sleep and shutdown; fixed `.storageFull → .unreadable` deadlock in `LibraryRepository.load`; added `.partialReset` recovery state; preflighted capacity evictions so impossible captures never evict innocent recent items; re-verified failed payload IDs during recovery retry; reconciled crash orphan files on load; fixed `queueDispatchPending` deadlock and active-queue reconciliation when items are deleted; drained confirmed deletions on shutdown; avoided pausing capture on UI-only settings changes; rolled back `SMAppService` on failed settings writes; awaited settlement properly for `{{clipboard}}` snippets.
- **Search, transforms & Core fixes:** Populated instant in-memory search results without blanking the grid on keystrokes so fast `Type → Return` always acts; removed raw `bundleIdentifier`/`kind.rawValue` noise from plain search; allowed literal `#HEX` color queries to find hex swatch cards alongside exact `#tag` matches; fixed `Combination.preview(.markdownLinks)` to prefer `explicitURLString` on `.url` clips; fixed locale-dependent comma decimals in `ColorLiteral` `rgba()`/`hsla()`; bounded `textPreview`/`searchText` by UTF-8 bytes; tightened `StrictJSONFormatter` depth for 512 KiB cooperative thread stacks.
- **UI, HUD, security & accessibility:** Fixed dual `.defaultAction` clash between `RecoveryView` and `PaletteView`; anchored `QueueHUD` on its active display and enabled dragging; reused a shared `RelativeDateTimeFormatter` in `WinnelStyle.age`; cached decoded 512 px preview images off `body`; wrapped file preview names/URLs in `WinnelStyle.displayText` (preventing bidi spoofing); respected `accessibilityReduceMotion` on scroll animations; fixed VoiceOver labels/hidden decorative icons in `Wave1Sheets`, `OnboardingView`, `LibraryView`, and `SettingsView`; fixed singular/plural strings in `Localizable.stringsdict`; added installed password-manager Quick Exclude suggestions and legacy password-manager pasteboard markers.

### Added
- GitHub Actions macOS CI workflow (`.github/workflows/ci.yml`), `SECURITY.md`, issue/PR templates, and factual `docs/comparison.md`.
- Isolated development bundle ID (`org.madeordinary.winnel.dev`), vault directory, and Keychain service in `scripts/build.sh` so debug runs never touch production vaults.
- Automated `test-offline.sh`, localization `--check`, and Mach-O `vtool -show-build` gates in `scripts/release.sh` and `scripts/verify-package.sh`.
- Fixed Sparkle `@rpath` and active-preview rendering in `scripts/performance.sh`, `scripts/preview-performance.sh`, and `FixturePreviewPerformance.swift`.

## [0.2.0] — 2026-12-10 (Build 5)

### Added
- PRD v1.5 local-only expansion roadmap and **Wave 1**: 15 deterministic local plain-text transforms (Case & Whitespace, Lines, JSON/Links/Markdown), encrypted per-item notes and `#tags` with exact `#tag` search and export toggle, explicit-copy local **Snippets** (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`, zero global keylogging), atomic FIFO **Copy & Pin**, pasteboard hardening (`maxFileReferenceCount = 1_000`, `.systemTranslated` RTF rejection), and a step-by-step usage guide in `README.md`.

## [0.1.3] — 2026-12-09 (Build 4)

### Changed
- Switched default global shortcuts on new installs to `⌥⌘V` (Open) and `⌥⌘N` (Queue Next) with `CopySymbolicHotKeys` conflict scanning (respecting Globe/Fn), `kEventHotKeyExclusive`, runtime fallback from legacy `⇧⌘Space`, instant-apply presets, explicit Swap, inline Test mode, and layout-aware labels.

## [0.1.2] — 2026-12-06 (Build 3)

### Added
- Card-first Quick Palette (with List toggle), unified top-pill Library with `HStack` inspector, bounded RAM-only LRU image thumbnails, WCAG-composited hex color cards + HEX/RGB/HSL/CMYK copy, local-only styled link cards, Finder UTType file cards, `⌘1`–`⌘9` quick copy, `⌘Y` on-demand preview, per-type/size capture rules, timed Clear Recent, near-pointer placement, optional content-free floating `QueueHUD`, and Vault/Keychain diagnostic codes in Recovery Details.
- First-run window-ordering, click-away palette close, and Settings tab-form sizing fixes.

## [0.1.1] — 2026-12-02 (Build 2)

### Added
- Initial Developer ID signed, Apple-notarized DMG distribution (`Winnel-0.1.1.dmg`) with EdDSA-signed Sparkle 2.10.1 updates (off by default), Liquid Glass palette chrome, native Settings/Library/Onboarding/Recovery, and zero-local-path package verification. *(Supersedes withdrawn `v0.1.0` ZIP.)*
