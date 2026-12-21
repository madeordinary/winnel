# Winnel

**Winnel by Made Ordinary** is a private clipboard history for the Mac. It remembers what you copy so you can bring it back, and lets you keep related copies together in ordered stacks you can paste one after another.

It is a native Swift app (SwiftUI and AppKit) that keeps everything on your Mac, encrypted. There is no account, cloud, analytics or AI. The source is MIT-licensed.

## What it does

- **Find an earlier copy instantly.** Press ⌥⌘V in any app (default on new installs; existing installs keep their saved shortcut, and the menu bar shows your active shortcut). A palette opens high on the screen your pointer is on, ready to type with Search v2 operators (`app:`, `type:`, `tag:`, `stack:`, `has:note`, `has:tag`, `has:ocr`, `is:pinned`, `before:YYYY-MM-DD`, `after:YYYY-MM-DD`), `#tag` exact search, `#HEX` color search, typo-tolerant fuzzy matching, on-device Apple Vision OCR text recognition in screenshots, read-only **Smart Collections**, and a bounded RAM-only full-text index across up to 5,000 recent copies. Press Return to copy (or paste when opt-in Direct Paste is enabled), then ⌘V where you want it. Shift-Return toggles plain-text vs original formatting.
- **Transform, annotate, inspect, and reuse locally.** Copy plain text transformed (single transforms or composable **Transform Chains**), inspect code with zero-WebKit lexical syntax highlighting and inert offline HTML previews (plus **Copy as Code Block** with adaptive backtick fences), attach encrypted custom **Titles**, notes, and `#tags`, use single-step **Copy & Pin** or copy-first **Copy & Delete**, arm **Ignore Next Copy** or **Remove Last Capture**, or organize explicit-copy local **Snippets** in **folders** with interactive **`{{prompt:Name}}`** arguments alongside `{{date}}`, `{{time}}`, `{{datetime}}`, and `{{clipboard}}`—expanding only when you copy them from Winnel, never while typing in other apps.
- **Keep what matters.** Pin an item, stage temporary copies in the ephemeral RAM-only floating **Drop Shelf** (clears automatically on quit, sleep, or lock), configure deterministic capture-only **Smart Auto-Stack Rules**, or save items into ordered **stacks** (including dropping external files/text/links straight onto a stack pill). Stacks live in the Library, where you can reorder, attach a source link, combine text and links into one block, or export to Markdown or JSON. Complete text and URL clips can also be dragged out in memory to other apps without writing temporary files to disk.
- **Paste in order (or opt-in Direct Paste).** Start a queue from a selection or a stack; each ⌥⌘N puts the next item on the clipboard from any app, and the menu bar shows your place (for example 2/4). Optional **Two-Tier Direct Paste** (off by default in **Settings › Shortcuts**) defaults to a **Strict Allowlist** and offers an explicit **Safe Text Fields** opt-in using `Edit › Paste` menu dispatch—while always blocking terminals, password managers, secure fields, integrated terminals, and focus changes.
- **Forget by default.** Recent copies are removed after 24 hours or 200 items (configurable up to 1 hour, 24 hours, 7 days, 30 days, 90 days, or memory only, and 200 / 500 / 1,000 / 5,000 recent copies with optional move-existing-to-top deduplication). Pins, stacks and saved snippets stay until you remove them; adding a title, note or tag does not silently pin a recent copy.

Winnel never changes how ⌘V works. A short "Copied" pop-up under the menu bar confirms each copy without showing what you copied.

## Privacy

- Capture is off until you turn it on, and you can pause it any time from the menu bar or the palette.
- Everything Winnel keeps (content, previews, search data, stack names) is encrypted at rest with a key in your Keychain. If the library can't be read, Winnel stops and protects it instead of overwriting it.
- You can tell Winnel to ignore apps such as your password manager, enable optional **Full Library Lock** behind Touch ID / Mac password (ADR 003), and enable best-effort linear-time Secret & Pattern Ignore Rules (AWS keys, JWTs, PEM/PGP private keys, API tokens, Luhn payment cards, and custom case-insensitive `.contains` rules). Winnel also skips copies apps mark as private or temporary and Universal Clipboard copies. Optional local macOS AppleScript / Shortcuts automation (`.sdef`, ADR 004) stays off across all four granular capability toggles until explicitly enabled in **Settings › Privacy**. It can't promise to detect every secret.
- Nothing leaves your Mac except optional update checks, which are off until you turn them on. See [network and privacy](docs/network-and-privacy.md) for exactly what an update check sends.

## Download

Download the latest **Winnel-x.y.z.dmg** from [Releases](https://github.com/madeordinary/winnel/releases/latest), open it and drag Winnel into Applications. It is signed with Made Ordinary's Developer ID and notarized by Apple. It needs an Apple silicon Mac; the deployment target is macOS 14, and so far it has been run on macOS 27 only.

**Updates** use [Sparkle](https://sparkle-project.org). Choose Check for Updates… in the menu bar, or turn on automatic checks in Settings › General. Updates are signed twice (Winnel's update key and Apple's notarization), and nothing is downloaded or installed until you confirm.

## Keyboard

| Action | Keys |
|---|---|
| Open the palette | ⌥⌘V (default on new installs; change it in Settings) |
| Move through results / next & previous | ↑ ↓ ← → or ⌃N / ⌃P (Home / End jump to first / last) |
| Multi-select cards | ⌘-click, ⇧Arrows, or Space (when grid is focused) |
| Focus search bar | ⌘F |
| Switch tabs (Pinned, History, All, Snippets, Stacks) | ⌘[ / ⌘] |
| Copy (or Paste / expand Snippet) / Toggle plain vs original format | Return / ⇧Return |
| All actions (with live filter) | ⌘K |
| Quick copy or paste visible items 1–9 | ⌘1–⌘9 |
| Toggle preview panel | ⌘Y |
| Save as stack, Pin, Export, Combine, Delete | ⌘S, ⌘P, ⌘E, ⌘M, ⌘⌫ |
| Next queue item, from any app | ⌥⌘N (default on new installs; change it in Settings) |
| Move an item in a stack | ⌥⌘↑ ⌥⌘↓ |
| Close | Esc |

## How to use Winnel

### 1. First run & setup
1. Download the latest `Winnel-x.y.z.dmg` from [Releases](https://github.com/madeordinary/winnel/releases/latest), open it, and drag **Winnel** into **Applications**.
2. Launch Winnel. It lives in your menu bar (no Dock clutter).
3. Complete the short setup window to turn clipboard capture on—capture starts off until you enable it.
4. Open **Settings › Capture** if you want Winnel to ignore specific apps (such as password managers), and **Settings › Shortcuts** if you want to customize or test your global shortcut (`⌥⌘V` by default on new installs).

### 2. Find and reuse recent copies
- Copy normally (`⌘C`) in any app.
- Press **`⌥⌘V`** from any app to open the Quick Palette on the display your pointer is on.
- Start typing immediately to search across clip text, notes, and `#tags`.
- Use the top pills (**Pinned**, **History**, **All**, **Snippets**, and your **Saved Stacks**) or press **`⌘[`** / **`⌘]`** to switch views, and use the filter menus to narrow by content type, source app, or tag.
- Press **`Return`** (or **`⌘1`–`⌘9`**) to copy the selected item (or send a paste request when opt-in Direct Paste is enabled), then press **`⌘V`** if you copied manually. Press **`⇧Return`** to toggle plain-text vs original formatting without altering the stored rich clip. Press **`⌘Y`** to toggle the preview pane.

### 3. Transform text & Copy & Pin
- Select a clip and press **`⌘K`** (or right-click the card, or use the Library inspector) to open its actions:
  - **Copy & Pin** copies the item and pins it in one step, keeping it out of automatic history expiration.
  - **Copy Transformed** copies a modified plain-text version without changing what is stored:
    - **Case & Whitespace:** `UPPERCASE`, `lowercase`, `Title Case`, `Trim Whitespace`, `Single Line`, `camelCase`, `snake_case`, `kebab-case`
    - **Lines:** `Sort Lines`, `Deduplicate Lines`
    - **JSON, Links & Markdown:** `Pretty JSON`, `Minify JSON`, `Clean URL (Remove Tracking)`, `URL to Markdown Link`, `Strip Markdown`
- Copied hex color codes (`#RGB`, `#RRGGBB`, `#RRGGBBAA`) show color swatch cards with one-click **HEX**, **RGB**, **HSL**, and **CMYK** copy buttons.

### 4. Notes & `#tags`
- Choose **Edit Note & Tags** from `⌘K`, the right-click menu, or the Library inspector to attach an encrypted local note and tags (separated by commas, or space-separated `#tags`; spaces inside a comma-separated tag become hyphens).
- Type **`#tagname`** in search for an exact tag match, or pick a tag from the **Tag** filter menu in the Palette or Library.
- Adding a note or tag does **not** automatically pin a recent clip—pin it (`⌘P` or the **Pin Item** button in the editor) if you want to keep it permanently.

### 5. Local Snippets (Quick Templates)
- Switch to the **Snippets** tab in the Palette or Library to create and organize reusable text templates (email sign-offs, commands, checklists, replies).
- Snippets can be grouped into optional **folders** and support five placeholders that expand when you copy the snippet:
  - `{{date}}`, `{{time}}`, `{{datetime}}` — current local date/time
  - `{{prompt:Name}}` — interactive fill-in arguments requested in a local sheet before copying
  - `{{clipboard}}` — current clipboard plain text (respects your app exclusions and concealed/private clipboard rules)
- Press **`Return`** or **`⌘1`–`⌘9`** in the Snippets tab to expand and copy a snippet, then press **`⌘V`** to paste. Snippets never monitor keystrokes or auto-type in other apps.

### 6. Saved Stacks, Combine, Export & Paste Queues
- **Stacks:** Select one or more clips and press **`⌘S`** (or drag cards onto a stack pill in the Library) to build an ordered collection. Open the **Library** from the menu bar or palette to reorder items by drag-and-drop or **`⌥⌘↑` / `⌥⌘↓`** and attach a source link to any item.
- **Combine:** Select text/link clips (or open a stack) and press **`⌘M`** to preview and copy them merged into a single block.
- **Export:** Press **`⌘E`** to export a selection or stack to **Markdown** or **JSON**, with an optional toggle to include your notes and tags.
- **Paste Queue:** Choose **Start Queue** from a selection or stack, switch to your target app, and press **`⌥⌘N`** before each `⌘V` to load the next item in order. The menu bar displays your current position (e.g., `2/4`), and **`Esc`** cancels the queue from the palette or Library.

### 7. Privacy, retention & updates
- Click the Winnel menu bar icon to **Pause Capture** anytime (temporarily or indefinitely).
- Open **Settings › Storage** to choose how long recent copies stay (`1 hour`, `24 hours`, `7 days`, or `Clear on quit (RAM only)`), and **Settings › Capture** to adjust per-type or per-copy capture rules.
- Open **Settings › General** to toggle Launch at Login or automatic **Sparkle** update checks (or run **Check for Updates…** from the menu bar).

## Status

This is `v0.3.0` + unreleased Waves 2 & 3 on `main` (storage `WNLM\x05` / `schemaVersion = 4`, on-device Vision OCR, Full Library Lock, linear-time Secret Ignore Rules, Transform Chains, Smart Collections, ephemeral RAM-only Drop Shelf + inbound stack drops, zero-WebKit code highlighting & inert HTML preview, Smart Auto-Stack Rules, and consent-gated local `.sdef` automation). The automated offline test suite (run with network access denied), the 6,000-item Release stress benchmark, the English localization catalog check, packaging checks, and synthetic offscreen renders pass. Full native checks of keyboard and VoiceOver use, live third-party Direct Paste empirical trials (declared empirical compatibility set remains `[]`), the floating panel's focus and glass on each macOS version, and an observed end-to-end Sparkle update between two signed releases remain open.

The [verification summary](docs/verification.md), [requirement evidence](docs/requirement-evidence.md), [comparison](docs/comparison.md), and [changelog](CHANGELOG.md) record what has and hasn't been observed. The [design direction](docs/ui-revamp.md) explains the interface choices, and [SECURITY.md](SECURITY.md) covers vulnerability reporting and release verification.

## Build from source

Requires Apple silicon and Xcode 27 (Swift 6.4, macOS 27 SDK). SwiftPM downloads Sparkle 2.10.1 the first time (or reuses its cache) and verifies its checksum.

```sh
bash scripts/test.sh          # or test-offline.sh to deny the test process network access
bash scripts/build.sh         # ad-hoc signed development bundles in build/ (isolated org.madeordinary.winnel.dev vault)
bash scripts/run-fixture.sh   # recommended safe contributor mode (named synthetic pasteboard & temp store)
```

`DEVELOPER_DIR` is set per command; the global Xcode selection is unchanged. More scripts:

```sh
bash scripts/diagnostics.sh    # render real views with synthetic data
bash scripts/package.sh        # optimized development ZIP and receipts
bash scripts/verify-package.sh # check the extracted ZIP without build-tree access
bash scripts/release.sh        # Developer ID signing, notarization and the signed update feed
```

Renders show component appearance, not keyboard, VoiceOver or cross-app behavior. Signed releases are covered in [release preparation](docs/release.md).

## Safe development fixture

```sh
bash scripts/build.sh
bash scripts/run-fixture.sh
```

This launches **Winnel Fixture** and `Winnel --fixture`. They share only the named pasteboard `org.madeordinary.winnel.fixture` and use a temporary encrypted store with an in-memory key, so your real clipboard and library are never touched. Fixture mode disables update checks. The fixture app can copy synthetic text, a 16 × 16 PNG and a temporary file reference.

`open -n build/Winnel.app --args --fixture-recovery` opens the real recovery surface over a temporary vault whose key is withheld; Try Again releases only that test key. It exercises the recovery controls, not real Keychain denial.

## Contributing

Start with [CONTRIBUTING.md](CONTRIBUTING.md), [PRD.md](PRD.md) and the [architecture](docs/architecture.md). Original app code is MIT. Sparkle (MIT) is the only runtime dependency; Serel is development tooling only. Notices are in `THIRD_PARTY_NOTICES/`, and the [dependency inventory](docs/dependencies.md) lists versions and checksums.
