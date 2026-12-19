# Security Policy

Winnel is an encrypted, local-first clipboard history and saved-stacks app for macOS. Security and honest failure handling are core product invariants.

## Supported versions

Security fixes are released on the latest signed release line (`main` / latest `v0.x` tag).

## Reporting a vulnerability

**Do not open a public GitHub issue for security vulnerabilities.**

Please report vulnerabilities privately through [GitHub Security Advisories](https://github.com/madeordinary/winnel/security/advisories/new) on `madeordinary/winnel`.

Include:
- Affected Winnel version/build and macOS version
- Clear reproduction steps using **synthetic** data only (never attach real clipboard contents or `.sealed` vault files)
- Potential impact (e.g., plaintext disclosure, Keychain bypass, exclusion/marker bypass, wrong-target paste, update-feed integrity)

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.

## Verifying signed releases

Official releases are published only at <https://github.com/madeordinary/winnel/releases> and are signed with Made Ordinary's Apple Developer ID, notarized by Apple, and accompanied by `SHA256SUMS` and an EdDSA-signed Sparkle `appcast.xml`.

Verify a downloaded DMG locally:

```sh
shasum -a 256 -c SHA256SUMS
xcrun stapler validate Winnel-x.y.z.dmg
spctl --assess --type open --context context:primary-signature --verbose=2 Winnel-x.y.z.dmg
```

After mounting `Winnel-x.y.z.dmg`:

```sh
codesign --verify --deep --strict --verbose=2 /Volumes/Winnel/Winnel.app
spctl --assess --type execute --verbose=2 /Volumes/Winnel/Winnel.app
```

## Threat model and boundaries

See [docs/network-and-privacy.md](docs/network-and-privacy.md) and [docs/decisions/001-native-encrypted-vault.md](docs/decisions/001-native-encrypted-vault.md) for Winnel's exact encryption model, OS clipboard limitations, and optional Sparkle update traffic.
