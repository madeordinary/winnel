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

1. builds an optimized app and copies it to `build/release/v<version>`;
2. signs Sparkle's helpers, the framework and the app inside-out with the Developer ID identity and the hardened runtime;
3. submits a ZIP for notarization with an App Store Connect API key passed by path, waits for the result, staples the ticket and checks Gatekeeper;
4. creates `Winnel-<version>.zip` and `SHA256SUMS`;
5. runs `scripts/make-appcast.py`, which checks that the Keychain update key matches the app's `SUPublicEDKey`, signs the archive and the feed with Sparkle's EdDSA tools, and verifies both.

The script does not publish anything. Publishing attaches `Winnel-<version>.zip`, `SHA256SUMS` and `appcast.xml` to a GitHub release tagged `v<version>`; Sparkle's feed URL resolves to the latest release's `appcast.xml`.

## Gates that stay open

- Native acceptance (keyboard, VoiceOver, real clipboard consent, lock/sleep, supported-app paste) and reference-device performance; see [verification](verification.md).
- A clean-Mac install of the downloaded, stapled archive, and an end-to-end Sparkle update between two signed releases.
- The two-week beta and naming checks described in the PRD.
