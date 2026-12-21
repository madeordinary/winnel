# Verification scope and provenance

Recorded 2026-10-02. This is a sanitized **maintainer-recorded summary**, not an independent audit or full PRD acceptance. Raw synthetic receipts are retained privately. Source references were remapped during documentation-history cleanup; application trees were verified unchanged, and the recorded tests predate that cleanup. Results apply only to the named source, host and exercised paths; source/tests alone cannot establish OS integration.

## Automated tests

Application source `590589742b217d0f0a0d39cae558aaccae201a7a` passed 123 XCTest tests with zero failures, exit 0, under test-process network denial using `bash scripts/test-offline.sh`. Named assertions and acceptance limits remain in the [requirement matrix](requirement-evidence.md). Earlier `9dde333` passed 111 tests (26 Core, 13 Storage, 26 Platform, 46 App); `e84664a` passed 107. These earlier results exclude subsequent fixes. Network denial verifies exercised test paths, not comprehensive traffic observation.

## Build and package

Source `5905897` package command and extraction checks exited 0. Extracted executable and license bytes matched; ad-hoc signature validation passed. Executable SHA-256: `44e1a484d4a92fdafd94d28209a9d6cbf9cc591e40b06fa7775f9008682a334d`. ZIP SHA-256: `930f10acf1854c2f3ae16d1e0fdf4f851cf65d5e44d084d4396db0aa4378c970`. These are development artifacts with no Developer ID signature or notarization.

Observed host: arm64 macOS 27.0.1 (26A434), Xcode 27.0, Swift 6.4, SDK 27. The scripts select the native SwiftPM backend with explicit SDK path: it emitted SDK 27/minimum 14 metadata where the default SwiftBuild backend emitted SDK 14/minimum 14. The native backend is deprecated and must be reassessed on toolchain upgrade. Declared deployment target does not establish macOS 14 runtime acceptance.

## Native observations

All observations use synthetic named pasteboards, temporary vaults and generated data. They are partial native observations rather than certification of complete recipes.

| Source | Bounded observations and limitations |
|---|---|
| `9dde333` | Captured synthetic text/search/preview, manual Copy then ordinary fixture Command-V, Settings pause/resume/exclusions, literal color/pin, shared stacks with rename/order/member URLs, Markdown Copy and 196-byte Markdown export; Copy Next completion/Back/cancel. Paste Next fell back, editor unchanged and queue did not advance. Membership removal preserved sibling stack; global deletion named affected stack; export remained unchanged. Stale preview, Library focus/layout/member mismatch and an empty expired queue strip were found. Later fixes require separate observations. |
| `7067ee4` | Reordered URL preview, unobstructed Library/member invalidation, queue-strip removal after a 335.420-second receipt interval (30-second maintenance, not exact expiry), Clear Recent saved-item protection, stack deletion preserving a pin, stale clipboard-clear confirmation preserving a newer fixture copy. Stale selection/loading/title defects led to later fixes. |
| `0d93cc9` | Synthetic recovery: 213-byte encrypted payload plus 1205-byte manifest exported; Retry restored pin/stack/payload without changing ciphertext; cancel preserved files; explicit reset removed payload and returned capture-off onboarding. Deliberately withheld in-memory key, not real OS Keychain denial. |
| `0d2922e` | Library header/count/first row/actions visible; member selection/pinning; Clear Recent cleared preview while preserving saved items; Available file-reference metadata. Transparent image fixture, hidden selection and unresolved export/focus mismatch produced no export. Winnel required forced termination; producer quit normally. Later final-source success does not erase this historical failure. |
| `5905897` | Capture began off; opaque 16×16 PNG preview; empty-Pinned scope and changed query cleared selection/preview/actions; generated file reference Available. Destination cancellation left no files. Reviewed mixed Markdown/image export produced 289-byte Markdown and one 187-byte PNG: 128 opaque orange and 128 opaque blue pixels; only file-reference metadata exported. Confirmation's post-action AX read failed, so inspected output files establish the outcome. Native JSON format picker remained unverified due to persistent focus disagreement. Both synthetic apps exited normally; identified temporary vault/reference removed, export retained. |

Historical offscreen renders comprise 13 component appearance checks. An active-preview synthetic measurement rendered a large image. These do not establish window interaction, keyboard, VoiceOver or complete appearance/scaling behavior. Semantic text replacement does not prove physical keyboard delivery.

## Capture fixtures

Real named-board provider callbacks replaced the board or added a concealed marker during reads; complete snapshots were discarded. Excluded synthetic source requested zero provider callbacks. AppKit warned about synchronous promise fulfillment from a background thread; passing in-process races do not establish all external providers are reliable or cancellable.

The initial timed probe produced 20 copies at each cadence: 50/250/1250 ms yielded 1/4/20 captures and 19/16/0 misses. The final `5905897` aggregate yielded 1/3/20 captures and 19/17/0 misses. Inactive-host scheduling used 1-second polls plus 150-ms settling. Task sleeps are requested cadence, not guaranteed deadlines. Ten writes before polling retained one latest copy and missed nine. These are observations, not capture-rate guarantees. Controller backpressure permits one pending save and deliberately skips later copies while busy.

## Performance

Hosted probes instantiate AppModel and PaletteView, omit AppDelegate/global shortcuts, and measure synthetic local work. Concurrent UI/build/test activity overlapped host resources. No lock/sleep prevention, security change or threshold change was used.

| Attempt / source | Recorded outcome |
|---|---|
| 1, historical | Exit 1 after 478.047 seconds, capture inactive/suspended. |
| 2, historical | Exit 1 after 1417.600 seconds, capture suspended, no recovery error; exact lifecycle notification unknown. |
| 3 / `3306e42` | Exit 0 after 1800.307 seconds; mean CPU 0.1235% of one core, peak sampled RSS 109.94 MiB. |
| 4 / `9dde333` | Exit 1 after 159.674 seconds, capture suspended, no recovery error; exact lifecycle notification unknown. |
| 5 / `9dde333` | Exit 0 after 1800.376681 seconds; mean CPU 0.1422625%, peak sampled RSS 111.734375 MiB, capture active. |
| 6 / `0d93cc9` | Exit 0 after 1800.485816 seconds; mean CPU 0.125492%, peak sampled RSS 58.15625 MiB, capture active. |
| 7 / `5905897` | Exit 0 after 1800.3767955416697 seconds; mean CPU 0.1353669968439444%, peak sampled RSS 116.46875 MiB; capture active throughout and before shutdown, no recovery state. Source hashes matched the pinned revision. Probe executable SHA-256 `c246aeecbdb51128e072f079ea8b0d82a3ce398d6862a845ff21c0567c525150`. |

The final local idle fixture passed its thresholds. It does not establish reference M1 acceptance, true cold launch or actual shortcut-to-visible timing. Historical 1200-item offscreen core-search p95 was 3.094 ms and hosting-layout p95 0.002708 ms; failed attempt 1 measured encrypted search p95 6.155 ms and layout p95 0.004792 ms; baseline attempt 3 measured encrypted search p95 7.145 ms and layout p95 0.003042 ms. These component measurements do not establish real palette-opening latency.

## UI revamp verification

Recorded 2026-10-04 for the [Supaste-informed UI revamp](ui-revamp.md). This is a new source candidate; earlier native and resource observations above do not establish acceptance of it.

- 125 XCTest tests passed with zero failures under test-process network denial, exit 0. The two additional AppModel tests exercise type filtering of authoritative payload search, preservation of matching selection, hidden-selection cleanup, cancellation of a pending hidden Copy and survival of an existing queue.
- The optimized app and synthetic producer built with the existing toolchain and passed ad-hoc signature verification. This remains a local development build without Developer ID signing or notarization.
- Diagnostics generated 29 actual SwiftUI raster renders from a 1200-item synthetic in-memory state. Inspected light/dark views include palette, selected Library, Settings (Capture category), onboarding, recovery, export, queue and combination; the other Settings categories and selection order were rendered in light appearance only. Minimum viewports include palette/queue 620×420, Library 900×500 and export 500×380. A larger-text/high-contrast hosting variant is included. Stack selection contrast, empty-state overflow and fixed export footer were corrected after inspection.
- These renders do not verify actual scroll input, native sheet placement, keyboard or VoiceOver. Combination shows an unavailable preview; selection order shows a single item with disabled arrows. No populated combination or multi-item reorder acceptance follows from those images.
- During integration, the native synthetic producer's accessibility tree was readable. Accessibility-based UI automation could not read Winnel's window state, so native export/category/filter/keyboard flows were not verified. The producer exited through Command-Q. The exact disposable Winnel process was stopped and its identified temporary vault cleaned up; no normal-quit acceptance is claimed for this run. No personal clipboard or privacy settings were changed.

The revamp application-source fingerprint is `f82bb7ae1a2d8a917c8f9f8a37fb10518177be1412ab83a2677dfb33f28a08ae` (SHA-256 of compact sorted-key JSON mapping every regular file in Sources, Tests and scripts plus Package.swift to its SHA-256). Executable SHA-256: `a7994d3f29a80d83bb0e93b1c10bec19e6142a983d0feffe039314756b96657d`. The extracted development ZIP passed signature and binary/license equality checks. The private receipt records the per-file hashes, archive hash, command exits and the native-inspection failure. The public summary intentionally excludes machine-specific paths, process identifiers and raw observations. The full PRD goal remains incomplete.

## PRD follow-up

Recorded 2026-10-04 after the initial UI revamp. Onboarding now displays the configured palette shortcut and starts practice capture from the explicit capture toggle, subject to OS consent. Completing onboarding preserves an indefinite or timed pause chosen during practice. Palette and saved-stack Combine controls disable unsupported image/file selections and display an explanation; backend payload validation remains in place.

- **131 XCTest tests passed, zero failures, exit 0**, with test-process network denied. New named-board regressions cover capture before onboarding completion, exclusion of earlier clipboard contents, separate default-off conveniences, final capture-off winning a pending enable, and preserved pauses until explicit Resume. Shortcut formatting, Combine eligibility and ordered mixed JSON export have new coverage.
- The pause regression first failed against the old completion behavior. The first fix retained the pause but exposed a shared guard that labeled indefinite pause as disabled. Both failures were retained; the final suite passed after the guard was corrected.
- Mixed JSON tests decode exact ordered text/link/image/file records, timestamps, provenance, citations and unavailable/relative references. Both image-included and image-omitted exports match preview bytes on disk; included captured asset bytes and references match exactly. Synthetic image bytes are opaque test data, so this test does not establish image decoding or native export interaction.
- The optimized ad-hoc package built successfully. Extracted signature verification and executable/license equality checks passed. Diagnostics generated **31 actual SwiftUI renders**, adding minimum onboarding and unsupported-Combine views. Inspected minimum palette/Library layouts retain visible explanations and actions; onboarding keeps its footer while the body scrolls. This does not establish physical scrolling, keyboard or VoiceOver behavior.
- A fresh native inspection attempt on the preceding `5373a3d` candidate failed before Winnel window state, while the synthetic producer remained readable. Fixture processes and temporary storage created for the run were cleaned up. No new native acceptance is claimed for this follow-up.

Application-source fingerprint: `cb5f3bc0a7cf0c6850a6483a8b95a07dfdc1b7d8375215bb163a5f0dd6c25041`, using the same per-file method above. Executable SHA-256: `904b3ee7d6ec500cd36a37c8cac79d1a2d0ffabdb296729ccfa8926ee8445492`. Development ZIP SHA-256: `883264456dc0a85fa81432895e657a76902ac6ab01385aa079a807870ec80cd9`. Private receipts retain command exits, source hashes and earlier failed regression logs. The full PRD goal remains incomplete; the production direct-paste allowlist remains empty.

## Neutral palette and card Library follow-up

Recorded 2026-10-04 for the closer [visual direction and competitor comparison](ui-revamp.md#closer-visual-direction-and-competitor-comparison). Neutral system surfaces and an adaptive blue accent replace the warm treatment. The Library adds ordered Cards/List views and a collapsible inspector; the quick panel has a smaller search-first header. Review also found stale-index reorder actions; Library and selection-order handlers now resolve item identity and validate bounds at click time.

- **131 XCTest tests, zero failures, exit 0**, with test-process network denied on the final source. Existing behavioral coverage remains; no new unit test claims visual or keyboard acceptance.
- Optimized ad-hoc packaging, extracted signature verification and executable/license equality passed.
- **36 actual SwiftUI component renders** generated from synthetic in-memory state, adding Cards/List light/dark views and a minimum card-grid view. The initial light/dark and minimum layouts were inspected; the final minimum Library render was re-inspected after scroll-to-selection hooks were added. Controls remain visible, but the initial selected card is still below the minimum offscreen viewport. Automatic selection reveal and inspector reflow need native interaction verification.
- No native UI acceptance ran for this change. Accessibility-based automation still cannot read Winnel's window state; whether that is an automation limit or a Winnel accessibility-exposure defect is undetermined. Keyboard, VoiceOver, resizing/scroll input and OS integration remain open. Unselected image cards contain metadata; no thumbnail-cache or remote-preview behavior is claimed.

Application-source fingerprint: `1c4a64a5816d8756da648ff37a100d67aaa84f6d5488b5a9519df3b66f3e8c0c`. Executable SHA-256: `85f9f4b22a05d6bc36b5e361aa93a18a031ef83bc6604c2c4e5da06556c88b59`. Development ZIP SHA-256: `9144540a7e9c790b217692dc94d0b8139a63dfff26631af445cba4a2961c3f1e`. The fingerprint uses the per-file method above; private receipts retain exact file hashes and command outcomes. The development ZIP was not distributed.

## Keyboard and safety follow-up

Recorded 2026-10-04 for the [keyboard and safety follow-up](ui-revamp.md#keyboard-and-safety-follow-up). The palette starts each fresh opening on the newest item and selects the first search result once results publish; arrow-key and Return handlers are attached to the search field (selection movement is model-tested), and a hidden Edit menu supplies standard editing key equivalents (not natively observed). Capture state uses one wording with a changing menu-bar symbol; wake after an observed lock waits for unlock, and an explicit control ends a missed suspension while keeping the saved capture choice. The menu bar shows queue position and controls; stacks can start queues; Escape cancels the queue only from the palette or Library. Multi-item deletion and removal confirmations use the real library mutations on a copy, including the RAM-only memory trim. Paste-only controls and the Accessibility request are hidden while no app is verified for direct paste.

- **149 XCTest tests, zero failures, exit 0**, with test-process network denied, on the final application source; the suite passed in three consecutive runs, then once after each of two final small changes (a fixture-only diagnostics helper, and hedged Universal Clipboard wording with an invalid-image status assertion). Eighteen new tests cover first-result selection and user precedence, palette-open revocation, arrow movement, lock/wake/user resume (including keeping a user's pause and capture-off), auto-selection revocation on lock, multi-item deletion, removal previews against the real mutations and the RAM-only trim, skipped-copy reporting through the monitor callback, concealed-copy silence, image naming and Return labeling.
- Two read-only code review rounds of the candidate found issues that were fixed before the final source, each with a regression where it is testable. The most significant: re-focusing the palette replaced a selection that an open sheet depended on, and resuming from a missed lock suspension could cancel a pause the user had chosen. Status-menu items now honor their enabled state, and skip messages state the combined-format limit.
- Optimized ad-hoc packaging, extracted signature verification and executable/license equality passed.
- **38 actual SwiftUI component renders** from synthetic in-memory state, adding a search with its auto-selected first match and the Library queue strip, and re-targeting the empty-Library render to a library with no stacks. Inspected palette light/dark, search, minimum queue, the larger-text variant, Library cards/list/minimum/queue/empty, and Settings capture/storage/shortcuts. Rows use the native list highlight as their only selection style. The Library header fits one row only in wide windows and uses two compact rows at 900–1000 pt.
- No native UI acceptance ran for this change. Arrow keys, Return and focus in the real palette; Edit-menu key equivalents in the nonactivating panel; the status item symbol, title and queue menu; lock, sleep and wake delivery and the undocumented session lock key; the app picker; and VoiceOver remain unverified.

Application-source fingerprint: `c7aab7e84e82d9e9a0781125eac6aee62422b0ef17ddddbed1c881b8bf8591de`. Executable SHA-256: `c4dca8567d656c29892d895de5b2cdf78daa8775a15ee181c550cb5864965bf9`. Development ZIP SHA-256: `8dfc1c8039f6bd33edcf1f2004e32fe2a2cd91fdf60ccbd3db08b5454ad73e80`. The fingerprint uses the per-file method above. The development ZIP was not distributed.

## v0.1 retrieval conveniences

Recorded 2026-10-07 for PRD v1.3. Copy as Plain Text and palette Shift-Return use complete stored text while retaining the original rich formats. Fresh palette openings center on the pointer's display and remember size only. Settings records Open/Next keys, stages replacements transactionally and releases Next when no queue item is ready. Until tomorrow has a dated resume deadline. English UI strings now have explicit resource-bundle lookup and typed interpolation.

- **165 XCTest tests, zero failures, exit 0**, under test-process network denial on the final source. Sixteen new tests cover full plain-text/URL output and preserved originals/queue position, unsupported selections, selection-round-trip/dismissal/lock revocation, pause-boundary baseline reset, saved shortcut settings, registration failure/swap/queue behavior, layout-character restrictions including Control-letter editing, display geometry, composition-aware routing and English resources/plurals. Shortcut registration uses an injected backend; routing and geometry tests are not native key or multi-monitor acceptance.
- The first full run had one failure: an existing assertion expected an ungrouped number where localized output used grouping. The expectation now uses locale-aware formatting. That failed run is retained with subsequent passing full runs, including the final source. Build tooling continues to emit the existing native SwiftPM backend deprecation warning.
- Optimized ad-hoc packaging and extracted signature/executable/license checks passed. Resource bytes match source. The extracted app loads a non-key localization sentinel, all English keys and a singular count while network and build-tree reads are denied. Compiler extraction check passes for **495 English keys**. No translations or other-language accessibility acceptance are claimed.
- **38 actual SwiftUI component renders** generated on the final binary from synthetic in-memory data. Inspected palette light/dark, minimum queue, Library minimum/dark and Shortcut Settings; the final minimum Library and Shortcut Settings were re-inspected after restoring the ordinary Copy button style. Recorder values in fixtures are display data, not real registration evidence. Offscreen appearance does not establish scrolling, focus, keyboard or VoiceOver behavior.
- Native acceptance remains blocked. Before implementation, two fresh-fixture Winnel inspections failed before window state while the producer was readable. Owned fixture processes were stopped. The final native inventory attempt reported a locked Mac before fixture launch. No permission changes, personal clipboard inspection or final native outcome are claimed. Use the [manual recipe](retrieval-verification.md) when the desktop and native UI access are available.

Application-source fingerprint: `5fd0cead11da72125863eae7797001a6e9bf83bdd328b417b3ea2fe4ea0bc581` using the per-file method above. Executable SHA-256: `af271d85bd855efd45be74b2e6a8cf7459f75f53e9d0062eec45e3d45aad76eb`. Development ZIP SHA-256: `1069d4a236d4bf41f4c893ed8a47422c583151a513760ee3ee508dbfa3bed556`. The archive remains a local ad-hoc development build. Production direct-paste compatibility is still empty; the full PRD and release gates remain incomplete.

## Native inspection diagnostic

Recorded 2026-10-08 after an unlocked-desktop retry. The native producer remained
readable, while Winnel inspection crashed the separate `SkyComputerUseService`.
An isolated diagnostic reduced the trigger to a standalone labelled SwiftUI
`GroupBox`; the same probe with plain text was readable. See the [reproduction,
environment and limits](native-inspection.md). Winnel's production sources and
the previously verified executable were unchanged. This diagnoses an inspection
blocker; it adds no product UI or VoiceOver acceptance.

The subsequent synthetic producer update adds rich-text generation and a named
clipboard inspector. Its native controls produced RTF and plain-text formats
with 92 UTF-8 bytes, and fixture Command-V preserved the sample's Unicode, URL
and line breaks. The updated controls fit in the actual window. The producer
built and passed ad-hoc signature verification. These observations validate the
test input and destination, not Winnel's Copy as Plain Text action. A separate
fixture build prepared the normal palette without constructing onboarding;
inspection initially reported a locked desktop. The unlocked follow-up below
records the later palette checks separately.

## Native retrieval follow-up

Recorded 2026-10-08 on macOS 27.0.1, arm64, using a named synthetic pasteboard
and temporary encrypted storage. An isolated development build of the
`9d4bcbd` application sources completed fixture onboarding at startup and added
an app-reopen callback to show the palette. It also logged content-free window
state. Copy, capture, keyboard routing, queue and panel behavior were unchanged;
the production executable was not replaced. These observations do not establish
normal onboarding or global Open-shortcut acceptance.

- **Ordinary Copy, Copy as Plain Text and Shift-Return:** a supported RTF sample
  was captured as Rich text. Ordinary Copy preserved RTF; the menu action and
  Shift-Return produced only plain text plus the own-write marker, retaining all
  92 UTF-8 bytes. Fixture Paste preserved Unicode, the URL and both line breaks.
  Ordinary Copy of the same saved item subsequently restored RTF.
- **Unsupported selections:** image and file-reference selections disabled
  Copy as Plain Text. Shift-Return on an image reported the restriction and left
  its image clipboard formats intact.
- **Keyboard and queue:** native search typing, Command-A replacement, Up/Down
  result selection and Return copying worked. Fresh reopen cleared the search.
  In-app Copy Next completed a one-item queue, Back made it ready again, and
  Escape removed it. Shift-Return preserved the ready queue's position. Active
  and inactive Next labels followed the queue state; global key delivery was
  not established.
- **Pause/resume:** the 15-minute action displayed its dated deadline. A URL
  copied while paused was absent after manual resume; a fresh subsequent color
  sample was captured. Automatic deadline expiry, Until tomorrow and time-zone
  transitions were not exercised.
- **Saved stack and export:** creating a stack, adding one rich-text member,
  switching Cards/List and showing/hiding the inspector worked. The inspector's
  plain-text Copy retained all 92 bytes. The native versioned-JSON selection,
  destination and confirmation flow wrote one `richText` item with schema
  version 1; parsing the output confirmed exact text equality. This does not
  cover mixed selections, image assets or export collision/cancellation paths.
- **Retained failures and limits:** the original macOS-generated RTF sample was
  reduced to plain text at capture because its formatting controls exceeded the
  conservative allowlist. The producer now emits a fixed supported RTF subset;
  the product compatibility limitation remains. Command-Shift-Space did not
  reopen the palette through automation; the isolated reopen hook allowed the
  other checks to proceed. Settings/onboarding inspection, composition,
  multi-selection, VoiceOver, multiple displays and direct paste remain open.

The producer build and ad-hoc signature checks passed. The replacement RTF was
independently parsed to verify exact text equality and a bold font. The earlier
165-test result remains the application test baseline; no application-source
change or new full-suite result is claimed here.

## Cocoa RTF compatibility

Recorded 2026-10-08 after the native retrieval follow-up exposed lost formatting
in macOS-exported RTF. Capture now admits Cocoa's observed paragraph defaults
and expanded color metadata. The original RTF bytes are retained. The lexical
gate still scans every control, including controls nested inside color groups;
external/resource destinations, embedded objects, images and binary data remain
excluded. Apple's [RTF guide](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/AttributedStrings/Tasks/RTFAndAttrStrings.html)
describes its extensions; the [wide-color example, slide 175](https://devstreaming-cdn.apple.com/videos/wwdc/2016/712ugi7vg8jznn3pc3u/712/712_working_with_wide_color.pdf#page=175)
shows expanded color tables. This is explicit subset support, not arbitrary RTF
acceptance.

- The new regression failed before the fix: two tests ran, with 24 failed
  rich-byte assertions. Afterward, all **30 platform tests** and the full
  **167 XCTest tests** passed with zero failures, exit 0, under network denial.
  Runtime Cocoa exports cover bold text, named system colors, gray, sRGB,
  generic RGB and Display P3, with and without an explicit plain-text flavor.
  Tests verify exact text and RTF byte preservation through capture and Copy.
  Fourteen resource-bearing cases nested in or alongside the new metadata
  remain rejected. The failed run is retained.
- Optimized ad-hoc packaging and extracted signature, executable, license and
  resource verification passed, including localization execution with network
  and build-tree reads denied. No new offscreen render acceptance is claimed;
  the change is limited to RTF admission and its test producer.
- In the isolated startup/reopen build, the Cocoa-generated native sample was
  captured as Rich text. Ordinary Copy retained RTF, the own-write marker and
  all 92 UTF-8 text bytes. Copy as Plain Text and Shift-Return from the explicitly
  focused search field removed RTF while retaining the complete text; fixture
  Paste preserved Unicode, the URL and line breaks. Ordinary recopy restored
  the original rich format. The producer again uses the OS exporter rather than
  the fixed RTF subset used to isolate the earlier failure.
- Content-free diagnostic logging reported successful Carbon handler
  installation and an active Open registration. Automated Command-Shift-Space
  did not produce a shortcut delivery event. In the physical-key follow-up,
  the tester reported that Command-Shift-Space worked; the log independently
  recorded global Open delivery followed by a visible, key palette window.
  This verifies default Open in the isolated build on this host. Custom
  bindings, recorder conflicts, global Next and normal-launch acceptance
  remain unverified.

Application-source fingerprint: `6199dcf651655e22d83d92321169a978d0e27ace50c7d702ee114f6483781bd4`, using the per-file method above.
Production executable SHA-256: `d20128d134cad2cd258317654c7a4a4df2173d760c4d87a9e92e31450804aefb`.
Development ZIP SHA-256: `4371405b44d72241d45e6daef9e76dd75c1e7a34025b1b4a825270aac2a5b40b`.
The isolated executable additionally contains fixture startup/reopen and
content-free handler/window logging; it does not change dispatch or copy logic.
No Developer ID signing, notarization or full PRD acceptance is implied.

## Queue and keyboard follow-up

Recorded 2026-10-08 using the same isolated `10aba0e` application build and
synthetic producer identified above. No production source changed.

- From palette search, Tab focused the result list and Shift-Down selected two
  items. Copy and Copy as Plain Text were disabled for that selection. The
  order-review sheet displayed both entries; Return dismissed it while retaining
  selection. A typed stack name and Return created a two-item saved stack.
- Reordering saved members was reflected in both Cards and List views. The
  running queue kept its original order. Tabbing through the Library sidebar
  into the member list enabled arrow selection and updated the inspector.
  Pointer selection followed immediately by arrows did not move the selection
  while the window retained focus; a complete keyboard-only flow is unverified.
- In-app Next copied the two queued entries in order. Ordinary fixture Paste
  delivered the exact plain text (30 UTF-8 bytes), then the rich sample's complete
  text (92 bytes). The latter clipboard output retained RTF. Completion disabled
  Next and showed its shortcut as inactive; Back restored a ready entry and the
  active label. Escape removed the queue. Escape in a naming sheet dismissed
  only the sheet, preserving the queue underneath.
- An idle queue disappeared automatically during the five-minute follow-up,
  leaving no empty queue strip. Observations were sampled; exact expiry latency
  and Carbon unregistration were not measured.
- Native export reviewed and wrote a versioned JSON file containing both saved
  members in the reordered rich/plain sequence. Parsing the actual file verified
  schema version 1, both kinds, exact text and line breaks, and no image assets.
  Mixed image/file export and destination-collision behavior remain unverified.

Automated global Next input did not visibly advance the queue. A subsequent
physical-key trial passed after restarting the same isolated binary: following
the requested Command-Shift-N and Command-V sequence, the tester supplied a
screenshot showing the exact first entry in the fixture editor. Inspection
confirmed the queue had advanced from 1 of 2 to 2 of 2 and reported that the
queue item was copied. The named clipboard had been deliberately set to the
different rich-text sample before the trial. This establishes default global
Next delivery and manual Paste for that sequence on this host; recorder/conflicts,
VoiceOver, lock/wake and direct-paste acceptance remain open. No new unit-suite
or package run was needed for this observation-only pass.

## Lock/unlock follow-up

Recorded 2026-10-08 on the same isolated `10aba0e` build. A fresh synthetic
saved stack had one rich-text item and an active one-item Copy Next queue.
The tester locked the Mac with Control-Command-Q, unlocked normally and
reported returning. Within a minute of the recorded ready checkpoint, native
inspection showed the queue removed and the saved stack still containing its
item. This was well before the five-minute idle timeout.

Without pressing Resume, a fresh synthetic 16-by-16 PNG was captured afterward.
The palette showed Capture on, Capture active and the image preview. The
isolated reopen handler was used to inspect the palette; it does not resume
capture. These observations establish queue cancellation, saved-item retention
and resumed capture for this lock/unlock sequence on this host. Capture state
throughout the locked interval was not directly observed. Sleep/wake, user
switching, pending-work races and full lifecycle acceptance remain unverified.
No product code, privacy permission or system setting changed.

## Redesign, safety fixes and updates

Recorded 2026-12-02 on macOS 27.0.1 (Apple silicon) with Xcode 27.0. Two independent automated code reviews of the branch and two of the redesign plan preceded this work, and two more reviewed the implementation before publication; every finding was checked against the source before it was fixed or recorded.

- **Data-loss fix.** Changing a setting while the library was unreadable could commit an empty manifest and garbage-collect saved payloads. The repository now refuses writes until a validated load, a verified-empty vault or a confirmed reset. The future-schema regression attempts a settings write, a capture and shutdown after rejection and compares every ciphertext file byte for byte; it fails without the fix.
- **Other review fixes** cover clipboard-write ownership across Copy and queue Next, superseded settings writes, shortcut restore after launch and recovery, Next registration transitions, reserved navigation keys, queue expiry at its deadline and Shift-Return ownership. The Copy/Next race regression fails without its fix.
- **Implementation review fixes:** a read or commit failure after a successful load now also revokes writes until a reload validates the library; maintenance, shutdown and edits skip an unreadable library; a failed cleanup is retried on reload; withdrawing update consent reaches Sparkle before the settings write commits; the menu bar shows queue position without clipboard text; Library combinations and exports use the stack's own members; Next can no longer take the working Open binding; each app bundle is assembled fresh before signing; the release script takes its signing and notary settings from the environment.
- **Tests:** 185 XCTest tests, zero failures, exit 0, with the test process's network denied.
- **Package:** `scripts/package.sh` and `scripts/verify-package.sh` passed. The extracted app launches its localization probe with build-tree reads denied and Sparkle loaded from `Contents/Frameworks`; nested signatures, the absence of the sandbox-only XPC services, the Sparkle license and the shipped update keys are checked.
- **Renders:** `scripts/diagnostics.sh` renders the redesigned palette, Library, Settings tabs, first-run steps and recovery states in light and dark. Offscreen renders show an inactive window, so selection and default buttons appear grey, and they cannot show the panel's glass, the bridged toolbar or Settings' toolbar tabs.
- **Not established:** native keyboard and VoiceOver use of the new surfaces, glass and focus behavior of the nonactivating panel on macOS 26–27 and its fallback on 14–25, the Copied pop-up and menu, and an end-to-end Sparkle update between two signed releases.

## Signed release 0.1.1

Recorded 2026-12-02 on macOS 27.0.1 (Apple silicon) with Xcode 27.0. The app was built from a clean tree at source `a25912c72f4791ba5504651f211c0d0fd2e820c8` with `scripts/release.sh`; the disk image and feed were then remade with the reviewed `scripts/release-dmg.sh` from `9a783e4`, which changes no application source.

- **Withdrawn 0.1.0.** Release `v0.1.0` (source `5f9eac6`, a ZIP) was public for about three hours and was then deleted with its tag. A review of the disk image step found that its app binary recorded absolute paths from the build machine: SwiftPM's generated resource accessor embeds the build-tree bundle path, and the debug symbol map lists every source and object file. `L10n` now finds its resource bundle by name, release builds carry no debug info, and `release.sh`, `release-dmg.sh` and `verify-package.sh` refuse any shipped file that contains a local path.
- **Signing and notarization:** Sparkle's helpers, the framework and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.1.1.dmg` (the stapled app, an Applications link and a Read Me in a laid-out window) was signed, accepted by notarization and stapled; Gatekeeper accepted the image and the app inside it, whose code directory hash matches the stapled app.
- **Update feed:** `make-appcast.py` confirmed that the Keychain update key, the app's `SUPublicEDKey` and `scripts/sparkle-public-key.txt` match, then signed and verified the disk image and the feed with Sparkle's EdDSA tools. The feed offers build 2, so an installed 0.1.0 (build 1) is offered this release.
- **Published** as the latest GitHub release `v0.1.1` (not a pre-release) with `Winnel-0.1.1.dmg`, `SHA256SUMS` and `appcast.xml`. Disk image SHA-256: `8a32e82b6d22a094ab4673599175ed7e491ae9cdfd5f9627170d2c99f3e014e6`.
- **Download check:** the three published files matched the local files byte for byte, the checksum passed, and both Sparkle signatures verified. The downloaded disk image, given a quarantine attribute, was accepted by Gatekeeper with a valid stapled ticket, and so was the app inside it. No file in the download contains `/Users/` or `/var/folders/`. The feed URL redirects through `github.com/…/releases/download/v0.1.1/appcast.xml` to `release-assets.githubusercontent.com`, as [network and privacy](network-and-privacy.md) describes.
- **Not established:** opening the window layout in Finder on another Mac, installation on a clean Mac or on macOS 14–26, and an end-to-end Sparkle update from build 1 or 2 to a later signed build.

## Signed release 0.1.2

Recorded 2026-12-06 on macOS 27.0.1 (Apple silicon) with Xcode 27.0. The app was built from a clean tree at source `090aae36a0a48a57b299bc6a874c0291016d054a` with `scripts/release.sh` (version `0.1.2`, build `3`).

- **Included changes:** first-run and window-closing fixes (`d8d64e7`…`61032ae`), Settings tab-form sizing fix (`471e678`), and the card-first Quick Palette, unified top-pill Library, bounded RAM-only LRU image thumbnails, WCAG-composited color cards and format copy, local-only styled link cards with explicit `public.url` validation, deterministic text transforms, per-type/size capture rules, frozen `(id, copiedAt)` timed Clear Recent, near-pointer placement option, optional content-free floating Queue HUD, FIFO multi-item live/stack validation, per-sheet Combine tokens, and safe Vault/Keychain diagnostic codes in Recovery Details (`18ad118`).
- **Automated checks before release:** 211 XCTest tests, zero failures, exit 0, under test-process network denial (`scripts/test-offline.sh`); 597-key English localization check (`scripts/update-localizations.sh --check`); `scripts/package.sh` and `scripts/verify-package.sh` with build-tree reads denied; light/dark offscreen component renders (`scripts/diagnostics.sh`).
- **Signing and notarization:** Sparkle's helpers, the framework, and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.1.2.dmg` was signed, accepted by notarization, and stapled; Gatekeeper accepted both the image and the app inside it, whose code directory hash matched the stapled app.
- **Update feed:** `make-appcast.py` confirmed that the Keychain update key, the app's `SUPublicEDKey`, and `scripts/sparkle-public-key.txt` match, then signed and verified the disk image and the feed with Sparkle's EdDSA tools. The feed offers build `3` (`0.1.2`), so installed `0.1.1` (build `2`) copies are offered this release.
- **Published** as the latest GitHub release `v0.1.2` (not a draft or pre-release) with `Winnel-0.1.2.dmg`, `SHA256SUMS`, and `appcast.xml`. Disk image SHA-256: `4b0283e2aa1255bb80c28fa551e1b8f7677736013b84ae841424fe0643d1790d`.
- **Download check:** all three files downloaded via `releases/latest/download/` matched the local release files byte for byte, the SHA-256 checksum passed, and both Sparkle EdDSA signatures verified. The downloaded disk image, given a quarantine attribute, passed stapler validation and Gatekeeper (`source=Notarized Developer ID`), as did the mounted `Winnel.app`. No file in the download or mounted app contains `/Users/` or `/var/folders/`.
- **Not established:** live native keyboard, Tab traversal, IME, VoiceOver, drag-and-drop, floating Queue HUD, and recovery behavior on this or another Mac; installation on a clean Mac or on macOS 14–26; and an observed end-to-end Sparkle update from `0.1.1` to `0.1.2`.

## Signed release 0.1.3

Recorded 2026-12-09 on macOS 27.2.1 (Apple silicon) with Xcode 27.2. The app was built from a clean tree at source `a62cdf1c0ad487b799e9600a71b9dca392317dc8` with `scripts/release.sh` (version `0.1.3`, build `4`).

- **Included changes:** new-install default shortcuts switched to `⌥⌘V` (Open palette, `9/2304`) and `⌥⌘N` (Queue Next, `45/2304`) to avoid macOS Spotlight/symbolic-hotkey collisions while remaining comfortable one-handed; `CopySymbolicHotKeys` scanning (respecting `kEventKeyModifierFnMask` so Globe/Fn Window Tiling chords do not false-positive) and `kEventHotKeyExclusive` registration; runtime-only fallback from legacy saved `⇧⌘Space` (`49/768`) solely to `⌥⌘V` when macOS positively claims it, without rewriting existing v1 manifests; instant-apply Settings presets (`⌥⌘V`, `⇧⌘V`, `⌃⌘V`, `⇧⌘C`), non-blocking Finder advisories, explicit **Swap Open & Next**, and inline **Test shortcuts** delivery verification; Command, Command–Shift, and Control-layer keyboard-layout validation and labels; atomic single-action shortcut persistence without pausing active clipboard capture (`9d2f970`, version bump `a62cdf1`).
- **Automated checks and bounded native checks before release:** 238 XCTest tests, zero failures, exit 0, under test-process network denial (`scripts/test-offline.sh`); 670-key English localization check (`scripts/update-localizations.sh --check`); `scripts/package.sh` and `scripts/verify-package.sh` with build-tree reads denied; light/dark offscreen component renders (`scripts/diagnostics.sh`, including shortcut settings, legacy fallback banner, onboarding keycaps, and queue footer); isolated fixture physical checks confirming `⌥⌘V` opens Winnel without triggering Spotlight and inline **Test shortcuts** verifies `⌥⌘V` delivery on macOS 27.2.1 arm64.
- **Signing and notarization:** Sparkle's helpers, the framework, and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.1.3.dmg` was signed, accepted by notarization, and stapled; Gatekeeper accepted both the image and the app inside it, whose code directory hash matched the stapled app.
- **Update feed:** `make-appcast.py` confirmed that the Keychain update key, the app's `SUPublicEDKey`, and `scripts/sparkle-public-key.txt` match, then signed and verified the disk image and the feed with Sparkle's EdDSA tools. The feed offers build `4` (`0.1.3`), so installed `0.1.1` (build `2`) and `0.1.2` (build `3`) copies are offered this release.
- **Published** as the latest GitHub release `v0.1.3` (not a draft or pre-release) with `Winnel-0.1.3.dmg`, `SHA256SUMS`, and `appcast.xml`. Disk image SHA-256: `4c6cbdff8d40dab92d81f1f73cc2db39bd3ec836a3317f4a1d5aab93a88f4d78`.
- **Download check:** all three files downloaded via `releases/latest/download/` matched the local release files byte for byte, the SHA-256 checksum passed, and both Sparkle EdDSA signatures verified. The downloaded disk image, given a quarantine attribute, passed stapler validation and Gatekeeper (`source=Notarized Developer ID`), as did the mounted `Winnel.app` (including strict deep signature verification). No file in the download or mounted app contains `/Users/` or `/var/folders/`.
- **Not established:** live native Queue Next (`⌥⌘N`), non-US keyboard layouts, VoiceOver, IME, drag-and-drop, floating Queue HUD, and recovery behavior on this or another Mac; installation on a clean Mac or on macOS 14–26; and an observed end-to-end Sparkle update from `0.1.1` or `0.1.2` to `0.1.3`.

## Signed release 0.2.0

Recorded 2026-12-10 on macOS 27.2.1 (Apple silicon) with Xcode 27.2. The app was built from a clean tree at source `7e8a0e773ef1a426e1280c3f38c411433efa0bfb` with `scripts/release.sh` (version `0.2.0`, build `5`).

- **Included changes:** PRD v1.5 local-only v0.2 expansion roadmap (Waves 1–4); Wave 1 implementation (`6507431`, version bump `7e8a0e7`): 15 deterministic local plain-text transforms across 3 groups (Case & Whitespace, Lines, JSON/Links/Markdown) with strict RFC 8259 JSON handling, O(n) inline Markdown stripping, streaming URL tracking cleanup, UTF-8 size caps, and cancellation checks; schema v1 additive encrypted per-item notes and `#tags` with explicit-Save conflict checks, exact `#tag` search, Palette/Library tag filters, and optional annotation inclusion in Markdown/JSON exports; explicit-copy local **Snippets** (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`) with full clipboard privacy gates and zero global keylogging/auto-typing; atomic FIFO **Copy & Pin** (`pinAndLoadPayload`) promoting RAM-only clips to encrypted disk with clipboard/HUD ownership gating; pasteboard capture hardening (`CapturePolicy.maxFileReferenceCount = 1_000`, deferred-settle exclusion tracking, zero-allocation blocked-marker rechecks before provider reads, `.systemTranslated` RTF rejection); and an expanded user guide in `README.md`.
- **Automated checks and reviews before release:** 275 XCTest tests, zero failures, exit 0, under test-process network denial (`scripts/test-offline.sh`); 801-key English localization check (`scripts/update-localizations.sh --check`); `scripts/package.sh` and `scripts/verify-package.sh` with build-tree reads denied; 58 light/dark/accessibility offscreen component renders (`scripts/diagnostics.sh`, `coreSearchP95` 8.28 ms, `hostingLayoutP95` 0.016 ms); independent read-only cross-agent diff reviews (Codex Rounds 1–6 until usage limit; Claude Code Rounds 7–8 ending in `APPROVE`, 0 HIGH / 0 MEDIUM).
- **Signing and notarization:** Sparkle's helpers, the framework, and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.2.0.dmg` was signed, accepted by notarization, and stapled; Gatekeeper accepted both the image and the app inside it, whose code directory hash matched the stapled app.
- **Update feed:** `make-appcast.py` confirmed that the Keychain update key, the app's `SUPublicEDKey`, and `scripts/sparkle-public-key.txt` match, then signed and verified the disk image and the feed with Sparkle's EdDSA tools. The feed offers build `5` (`0.2.0`), so installed `0.1.1` (build `2`), `0.1.2` (build `3`), and `0.1.3` (build `4`) copies are offered this release.
- **Published** as the latest GitHub release `v0.2.0` (not a draft or pre-release) with `Winnel-0.2.0.dmg`, `SHA256SUMS`, and `appcast.xml`. Disk image SHA-256: `03709fd5b6ddc6bfb80af6f19075993cabc6dd23807ed2ba892e55a1e4da9487`.
- **Download check:** all three files downloaded via `releases/latest/download/` matched the local release files byte for byte, the SHA-256 checksum passed, and both Sparkle EdDSA signatures verified. The downloaded disk image, given a quarantine attribute, passed stapler validation and Gatekeeper (`source=Notarized Developer ID`), as did the mounted `Winnel.app` (including strict deep signature verification). No file in the download or mounted app contains `/Users/` or `/var/folders/`.
- **Not established:** live native Wave 1 interaction (transforms, notes/tags sheets, Snippets tab, Copy & Pin), Queue Next (`⌥⌘N`), non-US keyboard layouts, VoiceOver, IME, drag-and-drop, floating Queue HUD, and recovery behavior on this or another Mac; installation on a clean Mac or on macOS 14–26; and an observed end-to-end Sparkle update from `0.1.x` to `0.2.0`.

## Signed release 0.2.1

Recorded 2026-12-19 on macOS 27.2.1 (Apple silicon) with Xcode 27.2. The app was built from a clean tree at source `b1e5bac65a31094bb94a1f62a9d224f9c2a246da` (`e54b453` Phase 1 hardening + `b1e5bac` version bump) with `scripts/release.sh` (version `0.2.1`, build `6`).

- **Included changes:** PRD v1.6 roadmap amendment and Phase 1 trust/data-safety/capture/vault/UI hardening (`e54b453`): batched `deleteStack`/`setMemberships` retention reconciliation; eliminated repeated full-vault payload decryption on `EncryptedVault.commit` + `names()` FD leak fix + direct `removeOrphanArtifacts` + `.partialReset` + generation-guarded 32-byte `SessionKeyCache` wiped in place via `memset_s` (interactive Keychain unlock on Recovery Retry); exact two-step capacity preflight + cold-start `.storageLimit` `diskState` adoption + centralized `failedPayloadIDs` re-verification + long file-reference search fallback; adaptive background `CaptureMonitor` polling (`CAPTURE_PROBE` 250 ms improved from 4/20 to 20/20, 0 misses) + `didActivateApplicationNotification` exclusion tracking + board+item `hasBlockedMarker` checks + Finder single-file fix + `filePathURL` normalization + skipping redundant uncompressed TIFF on valid PNG/JPEG; instant in-memory search + fast `Type → Return`, durable `pause`/`disableCapture`, `suspensionGeneration` + `derivedSearchInvalidated` on wake, 512 px cached image previews, draggable `QueueHUD`, Reduce Motion & VoiceOver fixes, 7 English plural rules, isolated `org.madeordinary.winnel.dev` dev builds, GitHub Actions CI, `SECURITY.md`, `CHANGELOG.md`, `docs/comparison.md`, and repaired benchmark harnesses.
- **Automated checks and reviews before release:** 290 XCTest tests, zero failures, zero compiler warnings, exit 0, under test-process network denial (`scripts/test-offline.sh`); 810-key English localization check (`scripts/update-localizations.sh --check`); `scripts/package.sh` and `scripts/verify-package.sh` (including Mach-O `vtool -show-build` SDK/minos gate and build-tree-denied localization check); `scripts/preview-performance.sh` (`previewReady: true`, `offscreenBitmapProduced: true`); and two independent read-only cross-agent diff-review rounds by Codex and Claude Code (all Round-1 and Round-2 findings resolved and re-verified).
- **Signing and notarization:** Sparkle's helpers, the framework, and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.2.1.dmg` was signed, accepted by notarization, and stapled; Gatekeeper accepted both the image and the app inside it, whose code directory hash matched the stapled app.
- **Update feed:** `make-appcast.py` verified matching Keychain update key, `SUPublicEDKey`, and `scripts/sparkle-public-key.txt`, and signed/verified both the DMG and `appcast.xml` with Sparkle's EdDSA tools. The feed offers build `6` (`0.2.1`) to installed `0.1.x` and `0.2.0` copies.
- **Published** as the latest GitHub release `v0.2.1` (not a draft or pre-release) with `Winnel-0.2.1.dmg`, `SHA256SUMS`, and `appcast.xml`. Disk image SHA-256: `12dba5ea096ed0819c1a01d4396ce40e5469844112b31b335f665697f2a077d6`.
- **Download check:** all three files downloaded via `releases/latest/download/` matched the local release files byte for byte, the SHA-256 checksum passed, and both Sparkle EdDSA signatures verified. The downloaded disk image, given a quarantine attribute, passed stapler validation and Gatekeeper (`source=Notarized Developer ID`), as did the mounted `Winnel.app` (including strict deep signature verification). No file in the download or mounted app contains `/Users/` or `/var/folders/`.
- **Not established:** live native interactive verification, VoiceOver walkthrough, non-US keyboard layouts, clean-Mac install, macOS 14–26 runtime, and an observed end-to-end Sparkle update from `0.2.0` to `0.2.1`.

### Signed release 0.3.0

Recorded 2026-12-19 on macOS 27.2.1 (Apple silicon) with Xcode 27.2. The app was built from a clean tree at source `0a21a91994f38486fc77867d3106b4ffe37f7a52` with `scripts/release.sh` (version `0.3.0`, build `7`).

- **Included changes:** Phase 2 (`v0.3.0`) competitive leadership (`c2ffbc6` for Milestones 2A+2B; `981581a` for Milestones 2C+2D; version bump `0a21a91`): binary manifest (`WNLM\x03`, backwards-compatible with frozen `WNLM\x02` and legacy v1 JSON) with `.unsupportedVersion` recovery and zero-rewrite legacy URL backfill, `LibraryIndexCache`, Search v2 operators + fuzzy/tiered ranking, bounded 24 MiB / 2,000-entry RAM `FullTextSearchIndex`, 5,000-item history cap, 30/90-day retention, unsaved-recent deduplication mode, encrypted custom titles; Two-Tier Opt-In Direct Paste (off by default, Strict Allowlist default + opt-in Safe Text Fields, bounded recursive AX menu scanner, end-to-end AX deadlines, metadata-only per-write clipboard receipts, dedicated `pasteTimedOut` UX); Snippet folders + bounded single-pass `{{prompt:Name}}` sheets; `Plain Text by Default`, `.pendingEmpty`-hardened `Ignore Next Copy`, FIFO `Remove Last Capture` & copy-first `Copy & Delete`, pure in-memory outbound text/URL drag, Palette List parity + full keyboard navigation, resizable Settings, `InterfaceTextSize`, high-contrast & differentiate-without-color accessibility, Onboarding practice checkmarks, and vault-preserving Homebrew Cask template (`packaging/homebrew/winnel.rb`).
- **Automated checks and reviews before release:** 321 XCTest tests, zero failures, exit 0, under test-process network denial (`scripts/test-offline.sh`, including `CAPTURE_PROBE` 250ms/1250ms 20/20 and `[SCALE_6000]` 1.55 MB binary manifest / 78.2 ms load / 12.6 ms searchMax); 927-key English localization check (`scripts/update-localizations.sh --check`); `scripts/package.sh` and `scripts/verify-package.sh` (including Mach-O `vtool -show-build` SDK/minos gate and build-tree-denied localization check); `scripts/diagnostics.sh` (58 rendered views, `coreSearchP95 = 5.03 ms`, `hostingLayoutP95 = 0.08 ms`); and 9 independent read-only cross-agent review rounds ending in unanimous `APPROVE` from both Claude Code and Codex.
- **Signing and notarization:** Sparkle's helpers, the framework, and the app were signed inside-out with the Made Ordinary LLC Developer ID and the hardened runtime. Apple accepted the app; its ticket was stapled and Gatekeeper reported `source=Notarized Developer ID`. `Winnel-0.3.0.dmg` was signed, accepted by notarization, and stapled; Gatekeeper accepted both the image and the app inside it, whose code directory hash matched the stapled app.
- **Update feed:** `make-appcast.py` verified matching Keychain update key, `SUPublicEDKey`, and `scripts/sparkle-public-key.txt`, and signed/verified both the DMG and `appcast.xml` with Sparkle's EdDSA tools. The feed offers build `7` (`0.3.0`) to installed `0.1.x` and `0.2.x` copies.
- **Published** as the latest GitHub release `v0.3.0` (not a draft or pre-release) with `Winnel-0.3.0.dmg`, `SHA256SUMS`, and `appcast.xml`. Disk image SHA-256: `8f716032ec3e25425d3cf8c02681e5aae1a374ad651b2b2d0b657dcd1c620257`.
- **Download check:** all three files downloaded via `releases/latest/download/` matched the local release files byte for byte, the SHA-256 checksum passed, and both Sparkle EdDSA signatures verified. The downloaded disk image, given a quarantine attribute, passed stapler validation and Gatekeeper (`source=Notarized Developer ID`), as did the mounted `Winnel.app` (including strict deep signature verification). No file in the download or mounted app contains `/Users/` or `/var/folders/`.
- **Not established:** live third-party app Accessibility/Direct Paste trials (declared empirical compatibility set remains `[]`), live VoiceOver walkthrough, non-US keyboard layouts, clean-Mac install, macOS 14–26 runtime, and an observed end-to-end Sparkle update from `0.2.1` to `0.3.0`.

### Pre-release verification: Wave 2 (`v0.4.0` candidate, `WNLM\x04`) and Wave 3 (`v0.5.0` candidate, `WNLM\x05`)

Recorded 2026-12-20 on macOS 27.2.1 (Apple silicon) with Xcode 27.2 against local development builds (`scripts/version.env` remains at `0.3.0` build `7` until release signing is requested).

- **Wave 2 (`72baf92`, `schemaVersion = 3` / `WNLM\x04`):** On-Device Apple Vision OCR (`VNRecognizeTextRequest` with bounded disposable persisted OCR text), Full Library Lock (`LocalAuthentication` with fail-closed lock hint, redacted UI, and session key wipe), Linear-Time Secret Ignore Rules (presets + Aho–Corasick custom rules), Composable Transform Chains, and Saved Smart Collections.
  - **Checks:** 366 XCTest tests passed in Release mode (`scripts/test-offline.sh -c release`, exit 0, network denied); `scripts/package.sh` and `scripts/verify-package.sh` exited 0; 8 independent read-only cross-agent review rounds ending in unanimous `APPROVE` from Codex and Claude Code.
- **Wave 3 (`schemaVersion = 4` / `WNLM\x05`):** Ephemeral RAM-only Floating Drop Shelf + direct inbound Saved Stack drops (with synchronous `.onDrop` provider initiation, atomic raw→normalized 64 MiB `BatchRAMByteLedger` + `LedgerByteHold` accounting across expanding UTF-16 conversions and stalled providers, mixed-provider textual-companion secret filtering, exact `"public.text"` routing without letting `public.rtf` bypass safe RTF admission, outbound `.fileURL` support, fresh-clock retention deadline enforcement and post-conversion lock/removal gate checks, monitor-originated suspension clearing, non-mutating Save-to-History provenance for aged saved clips, and accessible stack-drop feedback/cancellation), Safe Zero-WebKit Lexical Code Highlighting (strict total-order language tie-breaking) & HTML Preview (defaulting honestly to highlighted HTML Source with opt-in inert Safe Text and combining-mark/hidden-content disclaimers) + Copy as Code Block (enforcing ordinary eligibility), expanded `DisplayTextSanitizer` escaping non-whitespace C0/C1 controls, bidi/zero-width/deprecated-format/Hangul-filler spoofing scalars, and Unicode tag characters (`U+E0000–E007F`), Deterministic Smart Auto-Stack Rules (first-match-wins with FIFO 32-rule limit enforcement, RAM-only opt-in, and deleted-target draft invalidation), shared strict NUL-free UTF-8 / BOM-marked UTF-16 text admission across capture, snippets, drops, and canonical UTF-8 generic Original Copy, centralized ordinary-eligibility filtering excluding expired queue-only retained clips, and Consent-Gated Local macOS Automation (`packaging/automation/Winnel.sdef` / AppleScript with four post-commit opt-in gates, receipt-time binding, 30/min save + 60/min single-flight search & clipboard rate limits, atomic `fsync`/`F_FULLFSYNC` per-vault opt-out journal with shutdown manifest fallback + locked/quit durability warnings, and Remote Apple Event rejection).
  - **Checks:** 409 XCTest tests in Release mode (`scripts/test-offline.sh -c release`, exit 0, network denied, 0 compiler warnings — including 6 isolated-process `xcrun xctest` journal/shutdown restart checks asserting `libraryReady`, `recoveryMessage == nil`, locked-before-unlock, raw manifest OFF, positive seeded `onboardingComplete == true`, and positive completion sentinels across standard, corrupted-journal, locked-write, persistent-journal-fail, post-`unlink` dir-sync failure, and post-`rename` dir-sync failure paths; distinct `VaultError.manifestDirectorySyncFailed` (`.afterManifestRename`) vs `VaultError.garbageCollectionFailed` (`.beforeGarbageCollection`, verified via `hitCount() > 0`) durability checks preserving sibling opt-out journals and quit confirmation across no-op mutations, superseded/inverse settings completions, overtaking RAM-only snapshots with `manifestDirSyncPending == true`, cold-loaded journal entries with unconfirmed parent-directory sync (including locked already-OFF zero-orphan vaults), stale unconfirmed completion suppression after positive revision-scoped sync, journal-only startup with failing vault dir-sync (recovering via idle `tick()` as well as explicit retry), deferred orphan `.sealed` removal, and manifest directory sync failures; Cancel Quit preserving unsaved RAM-only items and payloads until confirmed quit; pre- and post-mutation `deleteAllData()` journal-removal failure tracking plus immediate repository lookup-cache release and actual idle `tick()`/`resumeAfterWake()`/explicit reconciliation retrying pending vault-directory sync; same-process `retryStorage()` unresolved journal/vault-sync failure preservation and zero main-actor dir-`fsync` on ordinary settings commits; immediate idle-lock arming on `unlockLibrary()` before background cleanup awaits with post-await lock/auth revalidation; pre-save + `.beforeManifestRename` fresh-clock and independent FIFO restrictive pending-retention promotion deadline enforcement across Copy & Pin, `pinItem`, `setPinned`, `createStack`, `addItems`, and library-to-stack `runExplicitBatch` with reopened persistence verification; strict non-optimistic retention eligibility across Copy, Copy & Delete, Copy & Pin, Color, Link, Code Block, Queue, Combination (including queue-retained expiry invalidation), Export (with pre-publication staging/authorization barriers, `0o600`/`0o700` exclusive staging, real `.modalPanel` confirmation modal presentation & expiry dismissal, `chmod 0500` & `chmod 0000` fault-injected staging cleanup tracking with quit confirmation and automatic retry, and verified blocked `shutdown()` export-worker draining for both Combination and Selection exports), Drag (including denied sentinel `AccessGate.deniedGenerationSentinel`, no-op wake live-map rebuild, monitor-originated suspension revocation, and missed-wake reopen), Drop Shelf (including immediate pending-retention purge, restrictive provider & save checks, and live sanitized title refresh on annotation rename/clear), Preview, card thumbnails, & OCR (including background OCR `.beforeManifestRename` pending-retention abort, mixed-batch session-only expiry filtering, `.cleanupFailed` no-write OCR publication, and queue-retained expired images), Full-Text UI search & base visible collections (including immediate pending-retention hiding, suspended-hydration expiry rejection, and queue-retained cache pruning), Smart Collections (including unlock, wake, and duplicate overlapping wake repopulation), and Automation; denied, post-commit-warning, sleep-interrupted, and storage-failed `automationResumeCapture` protective pause restoration (retaining unresolved pause obligations through quit confirmation and `retryStorage()` with reopened deadline verification); repository RAM-only incoming-copy protection and `LibraryState.isOlder` eviction ordering across `ingest` and `insertExplicit`; invocation-time `excludedBundleIdentifiers` union and bounded final-rescan Secret Ignore Rules preservation across deterministic UI snippet races; unified `LibraryState.isMoreRecent`/`isOlder` ordering across UI and repository search (including equal-timestamp batch insertion offsets and non-empty equal-rank ties), Auto-Stack dedupe, and capacity/RAM/OCR evictions; parsed-empty `""` scope checks across Palette and Library, `addItems` missing-stack/item failure reporting, stale-metadata rejection in `automationSearchClips`, and cached FIFO multi-item validation performance checks; immediate post-provider passive-capture and per-flavor snippet settled-board checks; standalone custom-element `<user-card>`, quoted `<` attribute, multiline quoted HTML attribute, `</\u{0301}div>`, and Swift generic `<A>`/`<P>`/`<T>` SafeHTML/CodeHighlight parity checks; 64 MiB expanding UTF-16 + companion-text + stalled-provider Drop Shelf & Stack Drop peak-ledger checks; zero-decryption >64 MiB Save-to-History & RAM-promotion preflight checks; reversed-completion-order and pending-journal-cleanup Settings toggle checks; and synthetic callback-lifetime drop checks); 1,302-key English localization check (`scripts/update-localizations.sh --check`, exit 0); `scripts/package.sh` and `scripts/verify-package.sh` (including `.sdef` XML validation, `osacompile` of all 6 AppleScript commands, absence of `NSAppleEventsUsageDescription`, literal path-free development sidecar scanning, and build-tree-denied localization check, exit 0); `scripts/diagnostics.sh` actual-view renders (exit 0); and 18 independent read-only cross-agent review rounds by Codex and Claude Code (all Round 1–18 findings resolved and verified; Claude Code `APPROVE` at Round 17).
- **Not established:** live third-party macOS Automation TCC prompts or live AppleScript execution via `osascript` against a running packaged app, live Touch ID / Apple Watch / Mac password dialog evaluation, real cross-application third-party drag-and-drop providers, VoiceOver walkthrough, clean-Mac install, or signed/notarized release artifacts.

## Remaining verification

Use synthetic fixtures and record source revision, OS/toolchain/device, exact steps, expected versus actual output and failures. Avoid extrapolating historical observations to later binaries.

- Capture/privacy: real consent, denial/revocation, lock/sleep/user switch, third-party markers/provider behavior, protected files and cross-device clipboard isolation.
- Clipboard/paste: exact app/version/build/control trials, adversarial focus/caret/modifier changes and observed destination consumption; production direct-paste allowlist remains empty.
- Library/retention: durable production reopen, age/count/storage boundaries in native UX, saved-item deletion/recovery and RAM-only lifecycle.
- Combine/export: complete five-format native preview, JSON selection/export, missing/protected/relative file labels and remaining cancellation/collision flows.
- Queue: shortcut configuration/conflicts, mode changes, Escape and real lifecycle cancellation, and the menu-bar queue indicator.
- Recovery: actual Keychain denial/lock, corruption, disk-full and revoked permission causes.
- Accessibility/appearance: all keyboard and VoiceOver flows, sizing, light/dark, scaling, contrast and reduced motion.
- Performance/release: cold launch/palette/reference M1/macOS 14/external display, two-week beta, naming checks, a clean-Mac install of the signed release and an end-to-end Sparkle update between two signed releases.

See [compatibility](compatibility.md), [requirements](requirement-evidence.md) and [release checklist](release.md) for acceptance bounds.
