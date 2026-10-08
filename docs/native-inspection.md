# Native inspection reproduction

On 2026-10-08, native inspection of Winnel's synthetic onboarding session crashed
`SkyComputerUseService` before returning window state. Winnel remained running.
A standalone, labelled SwiftUI `GroupBox` reproduced the failure without any
Winnel model, clipboard, storage, status item, global shortcut or custom
accessibility implementation.

## Run the minimal case

From the repository root, run:

```sh
bash scripts/run-native-inspection-probe.sh --plain
```

Inspect `build/AXGroupProbe.app` through the native computer-use tool. The window
contains the text “Synthetic probe content.” Quit the probe with Command-Q or
stop its foreground terminal process before launching the other mode:

```sh
bash scripts/run-native-inspection-probe.sh --group
```

Inspect the same application again. This mode puts the same text inside
`GroupBox("Probe group")`. It should return a readable window and group. In the
recorded environment, inspection instead returned:

```text
Sky Computer Use native pipe closed before response
```

The tool operation was `cua.getApp` with the full path to `AXGroupProbe.app`.
The [Swift source](../scripts/native-inspection-probe.swift) and
[runner](../scripts/run-native-inspection-probe.sh) are self-contained. The runner
builds an ad-hoc signed, regular Dock app under `build/`; it does not rebuild
Winnel. Neither mode reads the clipboard, opens a vault, requests permissions or
uses the network. A failed inspection may leave the probe running; quit it before
the next run.

## Recorded environment and observations

- macOS 27.0.1, build 26A434, Apple silicon; Apple Swift 6.4.
- Inspection service version `26.929.1001365`, build `1001365`.
- Plain-text inspection succeeded, grouped inspection failed, and returning to
  plain text succeeded using the same compiled binary and bundle identity.
  A second grouped inspection also failed after the service restarted. A
  screenshot attempt on the grouped window returned the same pipe error. The
  final runner, with an explicit macOS 14 deployment target, again passed in plain
  mode and failed in grouped mode.
- Correlated service crash reports contain `EXC_BREAKPOINT` / `SIGTRAP` with
  `_assertionFailure`, `Array.remove(at:)`, unsymbolicated service frames and
  `Sequence.compactMap`. The top three service-frame offsets match across the
  original Winnel failures and the reduced reproduction; the latter has an
  additional deeper service frame.
- In isolated Winnel source copies, regular Dock activation did not fix the
  failure. Removing the status item and main menu did not fix it. Replacing
  onboarding with a single text view worked even with accessory activation,
  status item and main menu restored. Removing all three onboarding option
  groups worked; restoring only the capture group, even with text-only content,
  reproduced the failure.

These observations identify a small trigger for the inspection-service failure.
They do not identify the exact internal indexing defect, establish a SwiftUI or
Winnel accessibility violation, or certify Winnel's UI. Raw logs, process details
and source snapshots remain in ignored local evidence.

## Remaining work

The inspection service needs to handle the grouped reproduction successfully.
Then rerun the actual Winnel fixture using the [retrieval verification
recipe](retrieval-verification.md). Native keyboard, clipboard, window-placement
and VoiceOver acceptance remain open. The diagnostic does not justify replacing
Winnel's standard group controls or treating a reduced probe as product
acceptance.
