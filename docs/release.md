# Release preparation

The source repository is public. Publishing a signed application is a separate, explicit step taken by the owner; release operators select their signing identity, notarization credentials and destination.

## Local development package

```sh
bash scripts/test-offline.sh
bash scripts/package.sh
bash scripts/verify-package.sh
```

The package script records the source revision, working-tree status, actual signature and archive checksum in `build/distribution`. The separate fixture executable, Serel files and test bundles are not included in Winnel.app. The app binary includes explicitly invoked synthetic diagnostics modes; none run during normal startup. The MIT license and the Sparkle license are included in bundle Resources.

## Signed release

The version lives in `scripts/version.env`. Raise `WINNEL_BUILD` for every release, because Sparkle compares it.

```sh
WINNEL_SIGNING_IDENTITY="Developer ID Application: …" \
WINNEL_NOTARY_KEY=/path/to/AuthKey.p8 WINNEL_NOTARY_KEY_ID=… WINNEL_NOTARY_ISSUER=… \
bash scripts/release.sh
```

The signing identity and the App Store Connect API key are the operator's and are never stored in the repository; the key is passed by path and never read by the scripts.

From a clean working tree, the script:

1. builds an optimized app, copies it to `build/release/v<version>` and refuses to continue if any file in it records a local path (release builds carry no debug info, and resources are found without SwiftPM's generated accessor, which embeds the build path);
2. signs Sparkle's helpers, the framework and the app inside-out with the Developer ID identity and the hardened runtime;
3. submits a ZIP of the app for notarization with an App Store Connect API key passed by path, waits for the result, staples the ticket and checks Gatekeeper;
4. runs `scripts/release-dmg.sh`, which checks the app's identity, version, update key and signing team, lays out `Winnel-<version>.dmg` (the stapled app, an Applications link and a Read Me over a background from `scripts/make-dmg-background.swift`, arranged by `scripts/make-dmg.sh`), signs the image, notarizes and staples it, checks that the app inside has the stapled app's signed code (the same code directory hash and a strict deep verification) and is accepted, then writes `SHA256SUMS` and runs `scripts/make-appcast.py`, which checks that the Keychain update key matches the app's `SUPublicEDKey`, signs the disk image and the feed with Sparkle's EdDSA tools, and verifies both. The three outputs replace the previous ones together, only after all of this succeeds.

The disk image is both the download and Sparkle's update archive. Laying out its window drives Finder, so it needs a logged-in session, and macOS asks once whether the terminal may control Finder. Sparkle's `sign_update` also asks once for access to the update key in the Keychain; left unanswered, it fails. `release-dmg.sh <release folder>` can be run alone, including the feed step, to repackage an app that is already stapled; it needs this checkout's Sparkle tools (run `scripts/build.sh` once) and replaces the folder's outputs only after every check passes. One release operation per output folder runs at a time. `release.sh` itself starts a version's folder afresh.

The script does not publish anything. Publishing attaches `Winnel-<version>.dmg`, `SHA256SUMS` and `appcast.xml` to a GitHub release tagged `v<version>`. Sparkle's feed URL resolves to the latest release's `appcast.xml`, so the release must be the latest one, not a draft or pre-release.

## Homebrew Tap Cask

A maintained Homebrew Cask template lives at `packaging/homebrew/winnel.rb` (`auto_updates true`, `depends_on macos: ">= :sonoma"`, `depends_on arch: :arm64`, `uninstall quit: "org.madeordinary.winnel"`, Sparkle `livecheck` pointing at `appcast.xml`, and a safe `zap` stanza that intentionally preserves both the user's encrypted vault and Keychain item). After publishing a signed GitHub release:

1. Read the DMG checksum from `build/release/v<version>/SHA256SUMS`.
2. Update `version` and `sha256` in `packaging/homebrew/winnel.rb` (and copy to the `madeordinary/homebrew-tap` `Casks/winnel.rb` repository).
3. Verify the formula locally with `brew audit --cask --strict` and `brew style` before pushing to the tap.

## Gates that stay open

- Native acceptance (keyboard, VoiceOver, real clipboard consent, lock/sleep, supported-app paste) and reference-device performance; see [verification](verification.md).
- A clean-Mac install of the downloaded, stapled disk image, and an end-to-end Sparkle update between two signed releases.
- The two-week beta and naming checks described in the PRD.
