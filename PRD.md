# Winnel Product Requirements Document

| Field | Value |
|---|---|
| Version | 1.7 — Wave 2 (`v0.4.0`: On-Device Vision OCR, Full Library Lock ADR 003, Linear-Time Secret Ignore Rules, Transform Chains, Smart Collections) and Wave 3 (`v0.5.0`: Ephemeral Drop Shelf, Safe Zero-WebKit Code/HTML Preview, Smart Auto-Stack Rules, Consent-Gated Local `.sdef` Automation ADR 004); optional updates through Sparkle (1.4) and all v0.1 safety, encryption and release gates retained |
| Readiness | v0.1–v0.3.0 signed/notarized and published; Waves 2 & 3 implemented and offline-verified locally on `main` ahead of release; native OS/VoiceOver/Direct Paste acceptance remains open |
| Owner | Made Ordinary |
| Public name | Winnel by Made Ordinary — approved 2026-10-01. Final naming checks remain outstanding; see [naming review](docs/naming-review.md). |
| Platform | Apple silicon Mac; deployment target macOS 14.0 |
| Technology | Native Swift, SwiftUI and AppKit |
| Release | Free, open-source v0.1 / v0.2; direct signed/notarized download |
| Supersedes | 2026-09-26 Stack discussion draft (historical; this document is canonical) |

## 1. Product and audience

The app helps a Mac user recover earlier copies and collect related text, links, images and file references into reusable groups. A keyboard shortcut opens a compact palette; the user selects a copy, pastes it, or combines several text items into one output.

> Copy freely. Bring back exactly what you need.

Primary users repeatedly move information between browsers, documents, messages, editors and AI tools. A common job is collecting several excerpts and links, then using them together in a document or new AI conversation. The product must also work well for someone who simply wants the thing they copied five minutes ago.

Recent copies are collected automatically only after capture is enabled. Saved groups are deliberate. We do not describe automatic clipboard observation as manual capture or imply that exclusions can detect every secret.

Success depends on a fast, understandable UI and useful collection/paste workflows. Existing clipboard managers and macOS clipboard history already cover much of this category; saved groups and open source are product choices, not claims of a unique invention.

## 2. Decisions fixed for v0.1

| Area | Requirement |
|---|---|
| Core loop | Copy normally → open palette → find/select → copy or paste |
| Durable organization | Pins plus named, ordered groups called stacks |
| Recent history | 24 hours or 200 unretained items, whichever limit is reached first |
| Storage budget | 20 MiB serialized payload per capture; 2 GiB managed data total; visible usage and limits |
| Capture | Explicit opt-in; pause, app exclusions, concealed/transient marker handling |
| Paste | Copy-to-clipboard always available; optional direct paste after Accessibility permission and compatibility validation |
| Sequential use | Explicit queue with a separate configurable Next shortcut, registered only while an item is ready; ordinary Command-V is never intercepted |
| Formatting | Deterministic text combination with preview |
| AI | No inference, model download, semantic search or rewriting in v0.1 |
| Network | Core functions work offline; optional update traffic only after user choice |
| UI language | English first; strings structured for later localization |
| License | MIT for original app code; dependency licenses and notices audited before reuse |
| Delivery | Single native Mac app; no backend, account, subscription, sync, helper daemon or mobile app |

Minimum OS is a release target, not proof of compatibility. Phase 0 must demonstrate behavior on macOS 14 and supported newer releases. An OS-target change requires an explicit PRD revision rather than an undocumented implementation change.

## 3. Launch scope and exclusions

v0.1 includes text and safe rich-text representations, URLs, bounded images, file references, color previews for recognized text literals, search, pins, saved stacks, combination, sequential use, exports, exclusions, pause, retention, launch at login and optional updates.

v0.1 also includes a named **Copy as Plain Text** action for one text or URL item. It writes the complete stored plain-text representation without changing the original item, copying file contents, or parsing additional rich formats. Unsupported selections remain unavailable. In the palette, Shift-Return invokes this action without interfering with text composition.

A freshly opened palette appears on the display containing the pointer, falling back to the primary display if necessary. Its remembered size is constrained to the display's usable area for that invocation; moving to a smaller display does not replace the preferred size. An already visible palette or attached sheet keeps its position and state.

Outside v0.1: OCR, browser extensions, automatic source-page discovery, text expansion/templates, cloud or iCloud sync, shared libraries, generative AI, audio/video storage, automatic form filling, automatic submission and a notch surface. No calendar, microphone or screen recording access is required. Intel builds and an App Store edition are later decisions.

Selected local-only items from that v0.1 exclusion list enter the **v0.2–v1.0 Local Expansion** roadmap below under strict privacy and permission boundaries: explicit-copy local templates/snippets (`v0.2.0`, never global auto-typing or keystroke monitoring), configurable retention/storage limits and two-tier opt-in Direct Paste (`v0.3.0`), on-device Vision OCR (`v0.4.0`, on-demand plus an opt-in background toggle off by default), and an ephemeral floating drop shelf (`v0.5.0`). The optional top-edge/notch pill surface is deferred post-1.0. Cloud or iCloud sync, accounts, telemetry, remote AI/inference, browser extensions, automatic source-page scraping, global text-expansion keylogging, audio/video storage, automatic form filling, automatic submission, and default Input Monitoring or Screen Recording permissions remain out of scope through v1.0.

Direct paste evolves to a **Two-Tier Opt-In** model in `v0.3.0` (amending the original v0.1 exact-build allowlist gate, which left production direct paste permanently empty):
- **Tier 1 (Verified Safe Targets):** Standard focus/target validation (PID, window, non-secure field, non-terminal/password-manager denylist, explicit Accessibility permission, and irreversible focus-loss observer) without requiring fragile exact-build pinning for every app update.
- **Tier 2 (Strict Allowlist Mode):** Optional high-security toggle restricting direct paste strictly to user-approved bundle identifiers and verified controls.

Secure fields, terminals, password managers, changed focus, and unverified permissions still fail closed to Copy with a clear manual Command-V notice. Failure to demonstrate zero wrong-target dispatches blocks direct-paste release claims.

## 4. Native interface and everyday flows

The app has onboarding, a menu-bar menu, a compact palette, a saved-stacks window and Settings. Every action works with keyboard and VoiceOver. Pointer hover is optional. The palette remembers its size and supports light/dark appearance, Reduce Motion and Increase Contrast.

### Onboarding

Explain capture and the 24-hour/200-item retention rule, then let the user enable capture. Show the keyboard shortcut and a three-copy practice example. Offer direct paste as an optional convenience, explaining Accessibility immediately before the macOS request. Launch at login and update checks are separate explicit choices, initially off. If the OS asks for clipboard access, explain the request and respect denial.

### Retrieve one item

Copy normally, open the palette, type to search, inspect a preview and select an item. Return uses the configured default action, visibly labeled Copy or Paste. Copy leaves the selected item on the system clipboard and dismisses the palette. Direct paste revalidates the original target before sending a paste event. Unsupported targets use Copy and tell the user to press Command-V.

### Collect and combine

Select recent entries and choose Create Stack, then name and reorder it. Select compatible text entries to preview one of: newline-separated text, bullets, numbered list, Markdown link list, or JSON string array. Copy, paste or export the exact preview. Original entries remain unchanged. Combine is disabled for unsupported mixed selections with a clear explanation.

### Sequential use

Select and order entries, start a queue, and use its dedicated Next action for one entry at a time. The indicator shows the current item, position, Copy Next/Paste Next mode, Back and Cancel. In manual mode each Next copies one item and the user pastes it. In direct mode each Next validates the currently intended target and sends a single paste request. The queue never sends Tab or Return. Blocked target or failed dispatch does not advance. Escape, five minutes without queue interaction, lock, sleep or user switch cancels it. Queue creation retains the selected entries only for that session; it does not turn them into permanent pins.

Settings records key combinations for Open and Next, with reset defaults and feedback for reserved, duplicate or unavailable bindings. Common editing/navigation shortcuts and Option-only typing are protected. Registration failures preserve existing working shortcuts, and settings are saved only after registration succeeds. System registration cannot detect every conflict with another app; users can test the result. Next becomes inactive at completion or cancellation and returns when Back makes an item ready again. Buttons and the menu bar remain available when a shortcut cannot register.

## 5. Functional requirements

| ID | Requirement and acceptance behavior |
|---|---|
| C-01 Capture lifecycle | Capture starts only after opt-in and stops on pause, quit, lock, sleep or user switch. Resume begins with the current pasteboard change counter and does not import items copied during the pause. State and failure are visible. |
| C-02 Ingestion | Read only supported types after checking exclusions and concealed/transient markers. Detect a pasteboard change during a read and discard the incomplete capture. Own writes carry an app marker and are not recaptured. Polling is bounded and backs off when inactive. |
| C-03 Type fidelity | Plain/rich text and URL representations are preserved from an explicit allowlist. Images use bounded decoding and previews. File references remain references. Unknown/private types, lazy file promises and oversized payloads are skipped without blocking normal copying. Color swatches are derived from recognized literal text, not a separate capture permission. |
| C-04 Provenance | Store copy time and source-app attribution when reasonably established; label inferred attribution and use Unknown when uncertain. Ordinary copied text often has no page URL: never invent one, scrape a browser tab, or infer a citation from nearby clips. A user can explicitly associate a copied URL with a stack item. |
| C-05 Exclusions | Match applications using stable identity. Check foreground/source evidence conservatively; uncertain attribution during an excluded-app transition is skipped. Exclusions and source inference are best-effort boundaries; Pause is the clear option when the user needs all capture stopped. No blanket promise to skip every password. |
| C-06 Deduplication | Consecutive identical user copies may share payload storage but record the latest actual copy time. Search, viewing or app-generated paste does not renew expiration. Rich representations and file identities are part of equality. |
| C-07 Search | Search captured text, item notes, item tags (`#tag` exact tag matching and general queries), stack names and known metadata locally. No semantic inference or remote indexing; Wave 2 adds optional on-device Vision OCR text indexing (off by default). Highlight matching text and show content type and timestamp. Indexes/previews obey the same encryption and deletion rules as payloads. |
| C-08 Saved stacks | Create, rename, reorder, pin, remove membership and delete. An item may belong to several stacks without duplicating its payload. Removing a membership affects only that stack. Global deletion states all affected locations. |
| C-09 Limits | Expire eligible recent entries by age, count and storage budget, oldest first. Pins/saved items are never silently evicted. If saved data fills the budget, capture pauses with a management action. Enforce the 20 MiB serialized input-payload limit before content decoding, indexing and persistence. Clipboard-provider retrieval may allocate data before its size is known; perform retrieval off the UI thread, serialize it, discard oversized results and document that OS/provider boundary. Derived text/file metadata must also fit the final 20 MiB serialized retained-payload limit before indexing and persistence. Establish independent decoded-image limits and preview-cache budgets. See the approved [C-09 decision](docs/decisions/002-capture-allocation-feasibility.md). |
| C-10 Direct paste | Optional, compatible-app-only behavior as specified below. Permission loss immediately falls back to explicit Copy. No automatic retries into a different target and no form submission. |
| C-11 Queue | A separate shortcut and visible queue state; normal Command-V remains unchanged. Supported dispatch may advance, but UI must not claim the destination consumed the item merely because an event was sent. Back/retry lets the user recover. |
| C-12 Export | User-initiated Markdown, versioned JSON and optional image assets; preview destination and included content. File entries export metadata/links only in v0.1, never read/copy arbitrary referenced file contents. Missing or relative references are labeled. No export is automatically uploaded or opened. |
| C-13 Settings | Shortcut test, direct-paste toggle, retention, exclusions, pause, limits/usage, launch/update choices, clear controls and readable privacy information. Timed pause: 15 minutes, one hour or until tomorrow; the exact resume time is shown. |
| C-14 Failure recovery | Keychain unavailable, corrupt data, disk full, permission revocation or storage failure pauses affected work and preserves existing saved content. Never silently fall back to plaintext or replace a database/key. A visible recovery/export/reset choice is provided. |

### Paste destination and system clipboard contract

For palette-driven direct paste, capture target application, process identity, window and focused control where exposed before activating the palette. Revalidate that destination after restoring focus. Any competing user focus change, missing target or ambiguous state routes to Copy; do not chase a moved caret. Secure fields are blocked when identified. Phase 0 must establish a conservative compatibility list and zero wrong-target dispatches in its adversarial fixtures.

Queue mode intentionally allows the user to choose a new destination for each invocation, so it validates the target at that invocation. It never uses an old palette destination silently. Known terminal/shell targets and controls where pasting may immediately execute text use manual Copy in v0.1; not sending Return alone is not an execution guarantee.

Selecting Copy or Paste deliberately replaces the system clipboard. v0.1 does not restore an older clipboard after an arbitrary delay, which could overwrite a newer user copy. Writes should use Apple's local-host option where supported; test the behavior per OS. Other local apps can still observe the system clipboard, and the product cannot retract content they already obtained. Capture never modifies the original user's clipboard simply to suppress Universal Clipboard.

### Retention and deletion contract

- Retention choices are 1 hour, 24 hours, 7 days, 30 days, 90 days, or clear-on-quit (RAM-only recent history), with configurable recent-count caps up to 5,000 items (default 24 hours / 200 items). Count/storage caps still apply. Saved stacks, pins and saved snippets are deliberate persistent exceptions. Adding a title, note or tag to an unsaved recent item does not implicitly pin it; the UI notes expiry and offers one-click pinning.
- Clear Recent clears the recent view and releases content not retained by pins or stacks. It leaves saved content and saved snippets intact and says so.
- Removing a final saved reference returns an item to recent storage only if its actual copy timestamp remains within the configured retention window; otherwise it is purged along with its notes and tags.
- Delete Everywhere removes the selected item and all references from app-managed data after stating the affected stacks. Delete All Data clears content, notes, tags, saved snippets, indexes, previews and pending queues; settings may remain. Key handling must account for the active store and later recapture.
- Startup/wake enforces expiration before showing search results. Crashes and reboot cannot revive expired recent entries.
- Clearing app history does not erase the system clipboard, previous exports, backups or original files. A separate explicit Clear System Clipboard action is available; it must not clear a newer clipboard change than the user approved.
- Deletion means removal from active app-managed storage and its journal/cache lifecycle. No forensic erasure guarantee is made for SSDs, OS snapshots or backups. Key deletion is not a promise that existing exported plaintext becomes inaccessible.

## 6. Privacy, network and permissions

All core processing is on the Mac. Captured contents, paths, stack names, indexes and previews are encrypted at rest with an established authenticated-encryption design and a key stored in macOS Keychain. Search may use a bounded in-memory index. SQLite/sidecar files, journals and temporary files must not contain plaintext content. Do not implement novel cryptography.

This protects app-managed storage; it does not protect against every program running as the user, a compromised/unlocked Mac, OS clipboard observers or user-created exports. Imported rich text is rendered without executing HTML/scripts or fetching remote images. Link previews use local information only; no favicon or page-title network fetches.

No analytics or third-party crash upload SDK. App logs exclude captured text, URLs, titles and paths; operational logs use codes and counts. OS-controlled crash dumps are outside the app's erasure guarantee and must not be automatically forwarded by the app.

No-Accessibility mode remains useful but may still require OS clipboard consent. Do not request Input Monitoring, Full Disk Access or Screen Recording by default. Any newly necessary permission is a documented Phase 0 decision. Unavailable protected-file access results in an unavailable reference rather than broader permission demands.

Optional update checks may contact documented release infrastructure; manual checks are also available. Updates use Sparkle with an EdDSA-signed feed and archives on top of Developer ID signing and notarization; Sparkle downloads and installs only after the user confirms. Domains, data fields and signature behavior are published in docs/network-and-privacy.md. Direct distribution is a product choice for the selected paste workflow. An unsandboxed build cannot prove a no-network promise merely by omitting a network entitlement; inspect code paths and verify network behavior during testing.

## 7. Swift architecture and data model

- SwiftUI: onboarding, settings, saved-stack library and reusable views.
- AppKit: NSPasteboard integration, menu-bar item, panel lifecycle, shortcuts, focus restoration and compatible paste dispatch.
- A single app process, with capture, storage, search, export and presentation separated into testable components. Expensive work runs off the main thread. The only exception is Sparkle's bundled installer helper, which runs during an update the user confirmed and then exits; it is not a daemon.
- Entities: ClipboardItem (typed payload, timestamps, provenance, optional encrypted note and tags), SavedSnippet (explicit-copy local template), Stack, ordered StackMembership, Pin, ephemeral PasteQueue and Settings. Persisted schema is versioned and migrations are recoverable. Additive optional v0.2 fields within schema v1 decode existing v0.1 manifests without rewriting unchanged ciphertext; once Wave 1 metadata (`note`, `tags`, `snippets`) is saved, compatibility is upgrade-only (older v0.1 writers omit unknown fields on their next save).
- Select an established local encrypted-storage implementation in Phase 0. Record the exact dependency versions, license and key/backup behavior before persisting real user content.
- Swift 6 language/concurrency direction with a pinned supported Xcode/SDK version in the project. Runtime APIs remain availability-checked against macOS 14. No embedded Python, Node, Electron or required inference runtime.
- Original source uses MIT. Reusing permissive projects requires preserving notices; copyleft dependencies cannot be casually relabeled MIT. Maintain dependency/license inventory and build instructions. Each app gets its own repository and storage keys; no shared permissions or content store with Within.

## 8. Performance, accessibility and release tests

Initial product budgets are targets to measure, not existing benchmark results. Reference fixture: M1 MacBook Air with 8 GB RAM, 200 recent entries and 1,000 saved entries with a documented text/image mixture. Include an external display, a newer Apple silicon Mac, lowest supported OS and latest stable supported OS. Publish the fixture sizes and warm/cold conditions.

| Gate | Passing result |
|---|---|
| Palette and search | Warm open p95 ≤100 ms; local search p95 ≤100 ms. Cold launch ≤2 seconds. No main-thread blocking decode. |
| Idle overhead | Mean CPU ≤0.5% where 100% means one logical core, over 30 minutes; idle RSS ≤150 MiB including frameworks on the fixture. Active preview budget is separately measured. |
| Capture fidelity | Supported representations survive round trips; concealed/transient/excluded/self-generated fixtures never enter retained history. Rapid-copy misses are measured; no unsupported “captures every copy” claim. |
| Paste reliability | ≥98% successful outcomes in the declared supported-app test matrix and zero wrong-target dispatches. Ambiguous/secure/terminal cases reliably use manual fallback. |
| Data lifecycle | Expiration, shared membership, clear-on-quit crash recovery, disk-full, locked keychain, corrupt payload, moved file and migration tests pass. No plaintext payload/index/journal artifacts in the chosen storage design. |
| Access and export | Keyboard/VoiceOver can complete onboarding, retrieve, manage a stack, combine, queue, export and delete. Reduced Motion/contrast and scaling work. Exports contain only previewed material. |
| Offline and privacy | Core works with network disabled. Optional update traffic contains no content. Denied/revoked permissions and OS clipboard-access changes are visible and recoverable. |
| Release quality | No unresolved data-loss or wrong-target defects; signed/notarized build; public source, dependency notices, build instructions and compatibility/network documentation. |

Product validation uses voluntary dogfood feedback rather than installed analytics: a new user retrieves an earlier copy within three minutes, and repeated users find saved groups useful during at least one real weekly workflow. Record actual research results before making adoption claims.

## 9. Post-v0.2 Trust & Local Expansion roadmap

Every wave keeps all user content and expansion features **100% local and offline-only** using native macOS frameworks and Winnel's AES-GCM encrypted local vault. Optional Sparkle update checks (off by default, user-confirmed download/install) remain the sole optional network path. Zero cloud, accounts, telemetry, remote AI, global keylogging / Input Monitoring, or default Screen Recording permissions are added through v1.0.

| Milestone | Target release | Scope and local-only boundary |
|---|---|---|
| Wave 1 (Shipped) | `v0.2.0` | **Power Clipboard Actions, Notes/Tags, Quick Snippets & Atomic Copy & Pin.** Expanded deterministic local text transforms, encrypted per-item notes and `#tags`, explicit-copy local Snippets (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`), and atomic Copy & Pin inside one FIFO repository transaction. |
| Phase 1 (Trust Gate) | `v0.2.1` | **Trust, Data Safety, Capture Reliability, Vault Speed & UI Polish.** Fix multi-item stack deletion retention bug, eliminate repeated decryption of unchanged payloads on `EncryptedVault.commit` + Keychain session caching, adaptive background capture polling (eliminating `NSApp.isActive` inversion), single-file Finder copy handling, exact two-step capacity preflight without destructive eviction, instant in-memory search, truthful partial-reset recovery, accessibility & localization fixes, CI workflow, and benchmark harness fixes. |
| Phase 2 (Power Core) | `v0.3.0` | **Power User Parity.** Two-Tier Opt-In Direct Paste, configurable retention & capacity caps (up to 5,000 items / 90 days) backed by Storage Format v2 (binary manifest + split search index), fuzzy/subsequence ranking with match highlighting, snippet folders/arguments & interactive `⌘1–9` ergonomics, and Homebrew Cask distribution. |
| Wave 2 | `v0.4.0` | **On-Device Vision OCR, Full Library Lock & Linear-Time Privacy Rules.** Apple `VNRecognizeTextRequest` (local on-device only, no model downloads — on-demand per image plus opt-in background toggle off by default with `has:ocr` search), optional Touch ID / Mac password **Full Library Lock** (ADR 003, zero-content lock screen, idle auto-lock, outbound drag revocation), linear-time Secret & Pattern Ignore Rules (5 built-in presets + custom Aho–Corasick `.contains` rules), composable **Transform Chains**, and read-only **Smart Collections** (`WNLM\x04`, `schemaVersion = 3`). |
| Wave 3 | `v0.5.0` | **Ephemeral Floating Drop Shelf, Safe Code/HTML Preview, Smart Auto-Stack Rules & Local `.sdef` Automation.** RAM-only floating Drop Shelf (32-item / 64 MiB budget, clears on quit/lock/sleep/switch, atomic batch Save to Stack) + inbound external drops onto Saved Stacks, zero-WebKit bounded lexical syntax highlighting + inert HTML preview + adaptive-fence **Copy as Code Block**, deterministic capture-only **Smart Auto-Stack Rules**, and consent-gated local macOS `.sdef` / AppleScript automation with 4 independent opt-in gates all OFF by default (ADR 004; `WNLM\x05`, `schemaVersion = 4`). |
| Post-1.0 (Deferred) | `> v1.0` | **Optional Notch / Top-Edge Pill Surface** and any future opt-in local-only surfaces (evaluated only after v1.0 core clipboard polish and accessibility/release gates are closed). |

## 10. Delivery plan and feasibility decisions

1. **Phase 0 — prove platform behavior.** Validate clipboard consent on each supported OS; capture/source/exclusion limits; multi-type/file behavior; focus-safe paste and queue dispatch; encrypted storage/key recovery; shortcuts and VoiceOver. Produce a tested compatibility matrix, dependency decision and performance baseline. Use synthetic data. No feature is declared reliable merely because an API exists.
2. **Core alpha.** Capture, history, search, pins, pause, exclusions and manual Copy. Demonstrate expiration and encrypted persistence before regular private-data dogfooding.
3. **Workflow beta.** Saved stacks, combine/export, direct paste and explicit queue; complete the lifecycle and accessibility tests. Dogfood for two weeks with voluntary reports.
4. **Public v0.1.** Close release gates, complete final naming checks for Winnel, sign/notarize and publish source/builds. Domain/branding choices must not reshape stable data IDs after beta.
5. **v0.2 Local Expansion (Waves 1–4).** Ship each wave sequentially with full offline verification, privacy/permission invariants, independent diff review, and signed/notarized builds before enabling the next wave.

Feasibility failures are recorded with evidence and a proposed PRD amendment. They do not silently authorize remote processing, expanded permissions or dropping launch functionality. Beyond v0.2, future options such as explicit local-model transforms, private sync or an iOS share extension require their own scope decision.

## 11. Sources and decision record

Finalized decisions: recent recovery plus deliberate saved stacks; 24-hour/200-item recent limit; optional Accessibility offered during onboarding; saved stacks, deterministic combine, direct paste and explicit sequential use in launch scope; English/Apple silicon first; no generative AI or cloud sync; v0.2 Local Expansion (Waves 1–4) approved 2026-12-09 with strict 100% local/offline user-content boundaries (Sparkle retained as the sole optional user-authorized update path). The product name is Winnel. Final naming checks remain a release task, not an unresolved product boundary.

C-09 retains the single-process architecture with an explicit boundary: provider retrieval can allocate an oversized item before its size is available. This accepted technical limitation does not establish OS compatibility or change the direct-paste and accessibility gates. See ADR 002. Wave 2 Library Lock & content privacy boundaries are recorded in [ADR 003](docs/decisions/003-library-lock-and-content-privacy.md); Wave 3 consent-gated local `.sdef` automation boundaries are recorded in [ADR 004](docs/decisions/004-local-automation-sdef.md) (PRD v1.7).

Technical references checked 2026-09-29:

- [Apple NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard) and [accessBehavior](https://developer.apple.com/documentation/appkit/nspasteboard/accessbehavior-9k4t4): clipboard API and user-controlled access.
- [Apple currentHostOnly](https://developer.apple.com/documentation/appkit/nspasteboard/contentsoptions/currenthostonly): confines app-written clipboard contents to the current device; it does not prevent observation by other local apps.
- [Apple App Sandbox restrictions](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox): supports evaluating direct-paste distribution separately from basic clipboard storage.
- [Naming review](docs/naming-review.md): Winnel name approval and reasons for retiring the earlier Stack brand proposal.
