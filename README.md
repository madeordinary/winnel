# Winnel

**Winnel by Made Ordinary** is a private clipboard history for the Mac. It remembers what you copy so you can bring it back, and lets you keep related copies together in ordered stacks you can paste one after another.

It is a native Swift app (SwiftUI and AppKit) that keeps everything on your Mac, encrypted. There is no account, cloud, analytics or AI. The source is MIT-licensed.

## What it does

- **Find an earlier copy.** Press ⌥⌘V in any app (default on new installs; existing installs keep their saved shortcut, and the menu bar shows your active shortcut). A palette opens high on the screen your pointer is on, ready to type. Press Return to copy, then ⌘V where you want it. Shift-Return copies plain text without changing what was saved.
- **Keep what matters.** Pin an item, or save several as an ordered **stack**. Stacks live in the Library, where you can reorder, attach a source link, combine text and links into one block, or export to Markdown or JSON.
- **Paste in order.** Start a queue from a selection or a stack; each ⌥⌘N (default on new installs; existing installs keep their saved shortcut, shown in the active queue menu) puts the next item on the clipboard from any app, and the menu bar shows your place (for example 2/4).
- **Forget by default.** Recent copies are removed after 24 hours or 200 items (you can choose 1 hour, 7 days, or memory only). Pins and stacks stay until you remove them.

Winnel never changes how ⌘V works. A short "Copied" pop-up under the menu bar confirms each copy without showing what you copied.

## Privacy

- Capture is off until you turn it on, and you can pause it any time from the menu bar or the palette.
- Everything Winnel keeps (content, previews, search data, stack names) is encrypted at rest with a key in your Keychain. If the library can't be read, Winnel stops and protects it instead of overwriting it.
- You can tell Winnel to ignore apps such as your password manager. It also skips copies that apps mark as private or temporary, and copies arriving from your other devices through Universal Clipboard. It can't promise to detect every secret.
- Nothing leaves your Mac except optional update checks, which are off until you turn them on. See [network and privacy](docs/network-and-privacy.md) for exactly what an update check sends.

## Download

Download the latest **Winnel-x.y.z.dmg** from [Releases](https://github.com/madeordinary/winnel/releases/latest), open it and drag Winnel into Applications. It is signed with Made Ordinary's Developer ID and notarized by Apple. It needs an Apple silicon Mac; the deployment target is macOS 14, and so far it has been run on macOS 27 only.

**Updates** use [Sparkle](https://sparkle-project.org). Choose Check for Updates… in the menu bar, or turn on automatic checks in Settings › General. Updates are signed twice (Winnel's update key and Apple's notarization), and nothing is downloaded or installed until you confirm.

## Keyboard

| Action | Keys |
|---|---|
| Open the palette | ⌥⌘V (default on new installs; change it in Settings) |
| Move through results | ↑ ↓ ← → |
| Copy / Copy as plain text | Return / ⇧Return |
| All actions for the selection | ⌘K |
| Quick copy visible items 1–9 | ⌘1–⌘9 |
| Toggle preview panel | ⌘Y |
| Save as stack, Pin, Export, Combine | ⌘S, ⌘P, ⌘E, ⌘M |
| Next queue item, from any app | ⌥⌘N (default on new installs; change it in Settings) |
| Move an item in a stack | ⌥⌘↑ ⌥⌘↓ |
| Close | Esc |

## Status

This is an early v0.1. The automated suite (185 tests, run with network access denied), the packaging checks and synthetic renders pass, and earlier builds have been exercised natively with synthetic data. The redesigned interface still needs native checks of keyboard and VoiceOver use, the floating panel's focus and glass on each macOS version, and a full update between two signed releases. Direct paste into other apps stays off until specific apps are verified; Winnel copies and you press ⌘V.

The [verification summary](docs/verification.md) and [requirement evidence](docs/requirement-evidence.md) record exactly what has and hasn't been observed. The [design direction](docs/ui-revamp.md) explains the interface choices.

## Build from source

Requires Apple silicon and Xcode 27 (Swift 6.4, macOS 27 SDK). SwiftPM downloads Sparkle 2.10.1 the first time (or reuses its cache) and verifies its checksum.

```sh
bash scripts/test.sh          # or test-offline.sh to deny the test process network access
bash scripts/build.sh         # ad-hoc signed development bundles in build/
open build/Winnel.app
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
