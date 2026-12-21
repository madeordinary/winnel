# ADR 004 — Consent-Gated Local macOS Automation (`.sdef` / AppleScript)

- **Date:** 2026-12-20
- **Status:** Accepted (Wave 3, `schemaVersion = 4` / `WNLM\x05`)
- **Context:** PRD v1.7 Section 9 (Wave 3 Ecosystem Automation), ADR 001 (Encrypted Vault), ADR 003 (Library Lock & Content Privacy)

## Decision

Expose strictly local, opt-in macOS automation through a static Cocoa Scripting Definition (`packaging/automation/Winnel.sdef`) and async `NSScriptCommand` handlers (`WinnelAutomationBridge`), rather than adding App Intents / Shortcuts indexing that could push clipboard metadata into Spotlight or Siri/Apple Intelligence surfaces, or adding a localhost HTTP/WebSocket daemon.

## Architecture & Packaging

- **Outside SwiftPM resources:** `packaging/automation/Winnel.sdef` lives outside `Sources/WinnelApp/Resources/` so SwiftPM's resource bundler (`Winnel_WinnelApp.bundle`) never embeds or duplicates it. `scripts/build.sh` copies it directly to `Winnel.app/Contents/Resources/Winnel.sdef` (and omits it from `WinnelFixture.app`), setting `NSAppleScriptEnabled = true` and `OSAScriptingDefinition = Winnel.sdef` in `Info.plist`.
- **No `NSAppleEventsUsageDescription`:** Winnel only *receives* local Apple Events sent by user-authorized callers (Script Editor, `osascript`, Apple Shortcuts "Run AppleScript"); Winnel never sends outbound Apple Events to control other apps. `scripts/verify-package.sh` verifies both valid XML well-formedness (`xmllint --noout`) and the absence of `NSAppleEventsUsageDescription`.
- **Async execution:** Every `NSScriptCommand` immediately invokes `suspendExecution()`, hops to `@MainActor`, runs repository/clipboard work asynchronously without blocking the Apple Event run loop, and calls `resumeExecution(withResult:)` with either a result string or a structured `scriptErrorNumber` / `scriptErrorString`.

## Granular Opt-In Security Boundary

All four automation capabilities default to **OFF** (`nil` / `false`), are stored as optional Wave 3 fields in manifest `WNLM\x05`, activate strictly **post-commit** (and deactivate immediately while a pending opt-out write is in flight), and are rechecked after every `await` and inside repository FIFO `isStillAuthorized` callbacks:

1. **Capture Control (`automationControlEnabled`):**
   - `pause capture [for minutes N]` (1–1,440 min or indefinite) — **explicitly permitted while locked** so emergency privacy shortcuts can pause capture without unlocking.
   - `resume capture` — refused while locked, suspended, or in recovery.
2. **Write (`automationWriteEnabled`):**
   - `save text "..." [into stack "..."]` — routes through atomic `LibraryRepository.insertExplicitBatch` (never updating `lastUserCopyID`), enforces active Secret Ignore Rules inside FIFO, enforces a sliding **30-calls-per-minute** rate limit plus a single-flight save guard (preventing concurrent oversized payloads from queuing in RAM behind a blocked FIFO), and fails closed while locked, suspended, or in recovery.
3. **Clipboard Actions (`automationClipboardEnabled`):**
   - `copy latest clip` and `run snippet "<title>"` — enforce a monotonic **60-calls-per-minute** sliding-window rate limit and single-flight guard BEFORE claiming the clipboard (so rejected runaway calls never cancel foreground user copies), claim Winnel's clipboard ownership token, write with Winnel's self-write marker, exclude expired queue-only retained items, reject snippets containing interactive `{{prompt:...}}` placeholders headlessly, evaluate `{{clipboard}}` through the same secret-checked `readPlainTextForSnippet` path, and fail closed while locked, suspended, or in recovery.
4. **Read (`automationReadEnabled`):**
   - `search clips "<query>" [limit N]` (clamped `1...50`) — enforces a monotonic **60-calls-per-minute** rate limit plus single-flight guard, runs authoritative `repository.search(query)` over ordinarily eligible (saved or unexpired recent) clips, and returns a JSON array of bounded metadata (`id`, `kind`, `title`, 240-char `preview`, `isPinned`, `copiedAt`), failing closed while locked, suspended, or in recovery.

## Threat Model & Limitations

- Local macOS Automation relies on macOS's per-caller Automation TCC consent (e.g., Terminal or Shortcuts asking the user before sending Apple Events to Winnel) **plus** Winnel's four independent in-app opt-in toggles, bound synchronously at Apple Event receipt time (`AutomationInvocationSnapshot`) so commands arriving while disabled or stopping never inherit later grants.
- **Remote Apple Events rejected:** `WinnelAutomationBridge.isRemoteAppleEvent(_:)` inspects `keyEventSourceAttr` (`kAERemoteProcess`) as well as `keyOriginalAddressAttr` / `keyAddressAttr` (`eppc://` application URLs and legacy `'targ'` descriptors) before suspending execution, keeping automation local to this Mac even if an administrator enables macOS Remote Apple Events.
- **Durable opt-out reconciliation:** Unresolved automation opt-outs canceled by Library Lock, sleep, or storage failure are persisted atomically in a non-content per-vault sibling journal (`AutomationRevocationJournal` with mode `0600`, `O_NOFOLLOW`, `fsync` + `F_FULLFSYNC`, atomic POSIX `rename`, and parent directory `fsync`) and reconciled through FIFO as soon as the library becomes unlocked and writable. Any unreadable or failed journal state fails closed across affected capabilities until reconciled.
- As documented in ADR 003, any program running under the same unlocked macOS user account already operates within the OS user boundary; Winnel's toggles prevent accidental exposure and keep read/write/clipboard access off by default until explicitly enabled. Note that enabling **Clipboard Actions** (`copy latest clip` / `run snippet`) writes to the system clipboard, which the calling script can read back, and when Winnel is locked, consent checks execute before lock checks (so disabled capabilities consistently report `.consentDisabled`).
