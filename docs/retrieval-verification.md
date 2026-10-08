# Retrieval verification

Use a disposable fixture session started with `bash scripts/run-fixture.sh`. It uses a named synthetic pasteboard and temporary encrypted storage. Keep personal clipboard content and production libraries out of the run. Record the source fingerprint, executable hash, OS, keyboard layout, displays, exact steps, expected/actual results and failures. Automated tests and offscreen renders do not replace these observations.

The producer's **Copy synthetic rich text** button writes a fixed, supported RTF
subset: a bold, two-line sample with Unicode and a URL. Both RTF and plain text
are published together in one pasteboard item. **Inspect synthetic
clipboard** reports the named board's format identifiers and UTF-8 byte count.
Before testing Winnel, expect `public.rtf`, plain-text formats and 92 UTF-8 bytes.
After Winnel's ordinary Copy, rich text must remain available; after Copy as
Plain Text or Shift-Return, RTF must be absent and all 92 text bytes must remain.
macOS may expose equivalent plain-text aliases. Paste into the fixture editor to
check the actual text and line breaks. The editor displays plain text, so its
appearance alone does not prove that rich clipboard formats were removed.

The macOS RTF exporter can include controls outside Winnel's conservative
allowlist. In the recorded macOS 27.0.1 trial, `expandedcolortbl`,
`pardirnatural` and `partightenfactor` caused the rich representation to be
discarded while accompanying plain text survived. This compatibility limitation
remains; the fixed fixture tests supported RTF without changing the admission
policy. Check actual stored type and output formats before attributing lost
formatting to Copy as Plain Text.

1. **Plain-text copy:** enable fixture capture explicitly, produce synthetic formatted text and select it. Invoke More → Copy as Plain Text, then read it through the fixture editor's named-board Paste. Repeat with Shift-Return, a long text item and a URL containing Unicode/percent escapes. Expect full text, no formatting, one palette dismissal and no queue advance. Ordinary Copy must still retain rich formats. Image/file and multiple selections must not enable plain-text copy. Start a delayed copy and change selection away/back, dismiss or lock; no stale write may appear.
2. **Typing and composition:** use search arrows/Return normally, then repeat while an input method has marked text. The editor must own composition arrows/Return, and Shift-Return must not execute Copy until composition has ended. Check ordinary Command-C/V/A/Z in search and other text fields.
3. **Display placement:** close the palette, move the pointer between each display, and reopen using Open. Expect centering inside that display's visible frame, without clipping behind the Dock/menu bar. Resize, close and reopen to check preferred size. Re-focus an already open palette and open while a sheet is active; its position and sheet selection must stay stable. Include a display left of/above the primary and unplug/reconnect where hardware is available.
4. **Shortcut recorder:** record distinct Open/Next combinations, Apply, test them and relaunch. Repeat with the existing Open key, swapping the two keys, Escape/Tab cancellation, closing Settings and app deactivation. Invalid typing/editing/navigation combinations and duplicates must explain rejection; a real registration conflict must retain the old working bindings. Reset selects defaults; Apply saves them. Test another keyboard layout and inspect labels. Do not infer comprehensive conflict detection from one successful registration.
5. **Queue lifecycle:** confirm Next is inactive before a queue, active while an item is ready, inactive at completion/cancel/expiry/lock, and active again after Back. On registration failure, the UI must show no active shortcut and the in-app/menu Next control must remain available. Ordinary Command-V must stay unchanged.
6. **Timed pause:** select 15 minutes, 1 hour and Until tomorrow in separate runs. Verify the displayed deadline; copies during the pause must never be imported after it ends. Make a fresh copy after resume and expect capture. Repeat around local midnight/time-zone changes. The automatic check runs on a 30-second timer; record actual resume delay.
7. **Accessibility:** run the above without a pointer, then with VoiceOver. Record focus order, announced recorder states/errors, control names and selection changes. Inspect minimum sizes and light/dark appearance on an actual window.

Package verification is reproducible with `bash scripts/package.sh` followed by `bash scripts/verify-package.sh`; English resource extraction is checked with `bash scripts/update-localizations.sh --check`.

Direct paste remains a separate release gate. Choose a small set of destination apps and record exact app/version/build/control trials using synthetic text, including changed focus/caret, held modifiers, secure fields and fallback. Observe destination consumption and wrong-target events; event-post success is insufficient. Follow the [compatibility acceptance criteria](compatibility.md) before adding any production rule. The current supported set is empty.
