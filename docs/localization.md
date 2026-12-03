# Localization

Winnel ships English UI strings in the app target's `Resources/en.lproj`. UI literals use Foundation localization with an explicit bundle; user clipboard content, persisted identifiers, system symbols and export formats remain unchanged. Reusable views receive already localized UI strings. Enum display labels are separate from stored raw values. Item counts use a plural rule in `Localizable.stringsdict`.

After changing UI text, run:

```sh
bash scripts/update-localizations.sh
bash scripts/update-localizations.sh --check
```

The Swift compiler emits the keys and typed interpolation placeholders. The script generates the English `Localizable.strings` table from those outputs; it does not extract runtime user content. Keep complete sentences as keys and interpolate values rather than making user content a key or format string. Add plural rules for count-dependent grammar. Future translations belong in their own language directories; English generation does not overwrite them.

`L10n.bundle` loads the resource bundle from a packaged app's `Contents/Resources`. Tests and command-line SwiftPM builds find `Winnel_WinnelApp.bundle` beside the built products. Winnel never references SwiftPM's generated `Bundle.module`, because its accessor compiles the absolute build directory into the binary. The build script copies the resources before ad-hoc signing and sets the development language to English.

After packaging, `bash scripts/verify-package.sh` extracts the ZIP into temporary storage, verifies its signature and bytes, compares the localization resources, and runs the resource check while denying access to the build tree. A key whose English value differs from its name detects silent fallback. Unit tests cover resource lookup, 0/1/2 item counts, numeric placeholders and percent signs in interpolated content.

These checks establish resource wiring and English formatting. They do not establish translation quality, right-to-left layout or VoiceOver acceptance in another language.
