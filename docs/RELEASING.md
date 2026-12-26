# Releasing WhisperJot

The public [WhisperJot releases](https://github.com/cyanxxy/whisperjot/releases)
start with tag `0.1.0` (Mac build 11). The earlier `v0.1.0` tag refers to
build 10 and has no published release.

Use `macos/scripts/release.sh` to build locally. When only cloud signing
is available, distribute the signed, notarized and stapled app in a ZIP
created with `ditto -c -k --keepParent`. Verify the extracted app with
`xcrun stapler validate` and `spctl -a -t exec -vv` before publishing.

`.github/workflows/release.yml` runs on `v*` tags (and `workflow_dispatch`)
to build macOS `.dmg` and Windows x64/Arm64 `.exe` installers — see "CI releases"
below for the required GitHub secrets.

## Gates before anyone else gets a build

1. **Model availability** — the default service, Gemini, ships on `gemini-transcribe-1`. This is the
   product's model, not a default to tune: there is no automatic substitution
   anywhere in the pipeline. Before a release, dictate once and confirm a
   transcript lands. Preview model names get retired without warning (the
   `-preview` suffixed name died mid-session on 2026-08-18), so if this one ever
   404s, pick its successor deliberately and update `GeminiConfig`.


2. **Brand review** (public release only) — WhisperJot still uses Jot's
   four-color processing treatment (Google's brand colors) and the Google Sans
   fonts. Both are fine under their licenses for an open-source fork, but
   decide deliberately before a public release; the README credits Jot and
   says neither app is an official Google product.

## The DMG needs a LOCAL Developer ID certificate

Xcode's automatic signing gives you a **cloud-managed** Developer ID certificate:
it signs the .app during `xcodebuild -exportArchive`, but the private key stays
with Apple, so `codesign` cannot use it (`security find-identity` will not even
list it). That is fine for the app — and not enough for the DMG, which Gatekeeper
assesses *before* anything mounts. An unsigned DMG reports
`rejected: no usable signature` and warns the person opening it.

To get a certificate with a local private key (once, ~2 minutes):

1. **Keychain Access → Certificate Assistant → Request a Certificate From a
   Certificate Authority…** — enter your Apple ID email, choose *Saved to disk*,
   and save the `.certSigningRequest`. This creates the private key locally.
2. **[developer.apple.com/account/resources/certificates](https://developer.apple.com/account/resources/certificates)
   → + → Developer ID Application**, upload the CSR, download the `.cer`.
3. **Double-click the `.cer`** to install it.
4. Confirm: `security find-identity -v -p codesigning` now lists
   *Developer ID Application: Mansour Damanpak (WB8643V34A)*.

`macos/scripts/release.sh` finds it automatically and signs the DMG; without it the
script still builds and notarizes, but warns that the container is unsigned.

## One-time setup (personal Apple Developer Program account)

**The team this project signs with is `WB8643V34A` (Mansour Damanpak)** — the
one hardcoded in `macos/project.yml` and used as the export team by
`macos/scripts/release.sh`. If Apple ever answers a certificate request with

> PLA Update available: You currently don't have access to this membership
> resource. To resolve this issue, agree to the latest Program License Agreement
> in your developer account.

then step 0 is: sign in at [developer.apple.com/account](https://developer.apple.com/account)
and accept the agreement. Nothing below can be issued until that is done.


1. In [developer.apple.com](https://developer.apple.com/account) → Certificates:
   create a **Developer ID Application** certificate. Export from Keychain Access
   as `.p12` with a password.
2. In [App Store Connect](https://appstoreconnect.apple.com) → Users and Access →
   Integrations: create an **API key** (Developer role). Note key ID + issuer ID,
   download the `.p8` once.
3. Local notarization profile (enables `macos/scripts/release.sh` to notarize):
   ```bash
   xcrun notarytool store-credentials jot-notary \
     --key AuthKey_XXXX.p8 --key-id KEYID --issuer ISSUER-UUID
   ```
4. Already done in `macos/project.yml`: `DEVELOPMENT_TEAM` is `WB8643V34A` and
   `PRODUCT_BUNDLE_IDENTIFIER` is `io.github.cyanxxy.whisperjot`. ⚠️ Do not change either after
   shipping — TCC keys permissions to team + bundle id, so a change silently
   revokes accessibility and microphone access for every existing user, who then
   has to re-grant both.

## Local release build

```bash
./macos/scripts/release.sh
```

Produces `build/release/WhisperJot-<version>.dmg`, notarized + stapled when the
`jot-notary` profile exists. Verify with `spctl -a -t exec -vv` on the app.

No identity variable: signing is cloud-managed through the Apple account Xcode is
signed into, so `release.sh` archives and exports rather than calling `codesign`
with a local identity. Override the team with `JOT_TEAM_ID` if you need to.

For a build only you will ever run, skip notarization:

```bash
JOT_ALLOW_UNNOTARIZED=1 ./macos/scripts/release.sh
```

It marks the output `-UNNOTARIZED-DO-NOT-SHARE` so it cannot be mistaken for a
shippable artifact.

## CI releases (GitHub)

`.github/workflows/release.yml` runs automatically on every version tag push
(`git tag v0.1.0 && git push origin v0.1.0`), and can also be started by hand
(`gh workflow run Release`) to build one platform or architecture without tagging.

On a `v*` tag it runs in parallel:

- **macOS (`macos-latest`)**: builds/caches `TranscribeCpp.xcframework`, runs
  `macos/scripts/release.sh` using manual Developer ID signing from
  `SIGNING_CERT_P12`, notarizes and staples the `.app` and `.dmg`.
- **Windows (`windows-latest` x64 + `windows-11-arm` Arm64)**: builds/caches
  `transcribe.cpp`, publishes `WhisperJot.App` as unpackaged Native AOT with
  `WindowsAppSDKSelfContained=true`, and packages `WhisperJot-<version>-<arch>-setup.exe`
  with Inno Setup 6.
- **Publish (`ubuntu-latest`)**: downloads all built installers, writes
  `SHA256SUMS.txt`, and attaches everything to the GitHub Release.

Add these repository secrets for CI signing:

| Secret | Platform | Contents |
|---|---|---|
| `SIGNING_CERT_P12` | macOS (required) | base64 of a local-CSR Developer ID `.p12` (`base64 -i cert.p12`) |
| `SIGNING_CERT_PASSWORD` | macOS (required) | password for the `.p12` |
| `NOTARY_API_KEY` | macOS (required) | contents of the App Store Connect `.p8` |
| `NOTARY_API_KEY_ID` | macOS (required) | key ID |
| `NOTARY_API_ISSUER` | macOS (required) | issuer UUID |
| `WIN_SIGNING_CERT_PFX` | Windows (optional) | base64 of an Authenticode `.pfx` |
| `WIN_SIGNING_CERT_PASSWORD` | Windows (optional) | password for the `.pfx` |

Without all five required macOS secrets the macOS job builds nothing: its
first step says so in a warning on the run and the rest are skipped, in under
a minute, rather than emitting an unsigned/unnotarized DMG that hits a
Gatekeeper wall. The Windows job still finishes and publishes its `.exe`
installers (unsigned, with a SmartScreen warning, when `WIN_SIGNING_CERT_PFX`
is absent). The DMG is then built on the Mac and attached by hand:

```bash
./macos/scripts/build-transcribe.sh        # once per engine pin; release.sh ships what is in macos/build
./macos/scripts/release.sh
gh release upload v<version> macos/build/release/WhisperJot-<version>.dmg
```

`SHA256SUMS.txt` on the release was written before that upload, so add the
DMG's line to it (`shasum -a 256`) and upload it again with `--clobber`.

A tag's run can restore a cache only from `main`, and what it saves is scoped
to the tag, so no later release finds it. Each tag therefore rebuilds
transcribe.cpp unless a `gh workflow run Release` on `main` has saved it
within the last seven days. (docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache,
read 2026-12-04.)

## At public launch (not before)

- **Updates**: the updater is in the app and switched off by being given
  nowhere to look. See "Updates" below; it needs a public URL first.
- Onboarding key screen: revisit copy for whichever public model ships.
- Run the cleanup eval against the live model (`shared/eval/`, CONTRIBUTING §4)
  and pin its table for the shipped prompt version in the release notes.

## Updates

The app links [Sparkle](https://sparkle-project.org) 2.10.1, and a release has
an updater only when it is built with both a feed URL and the public half of
the key its updates are signed with. Until then nothing changes: no updater is
created, the menu has no "Check for Updates…", and Settings has no update
switch (`UpdateFeed` in JotCore decides, `AppUpdater` in the app obeys).

**None of this has been run against a real release yet.** The app builds with
and without a feed, and the appcast step was dry-run on a throwaway disk image
with a throwaway key, which checks the tool's flags and nothing about signing
or a real update.

One-time setup:

1. **Make the key.** Sparkle's tools come with the package; after any build
   they are under Xcode's DerivedData:
   ```bash
   find ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin/generate_keys'
   .../generate_keys          # once; prints the public key
   ```
   The private key goes into your login keychain and is the only thing that
   can sign an update users will accept. Back it up (`generate_keys -x file`,
   stored offline): losing it means every installed copy has to be replaced
   by hand. It never goes in the repo, in CI variables in plain text, or on
   the server that hosts the feed.
2. **Pick the feed URL**, HTTPS, and never change it after shipping: every
   installed copy asks that address forever. With a public repository,
   `https://github.com/cyanxxy/whisperjot/releases/latest/download/appcast.xml`
   needs no server of your own. Sparkle's documentation does not mention
   GitHub Releases either way, and that URL answers with a redirect, so test
   one real update before relying on it.

Each release:

```bash
JOT_UPDATE_FEED_URL=https://…/appcast.xml \
JOT_UPDATE_PUBLIC_KEY=<the public key> \
JOT_UPDATE_DOWNLOAD_PREFIX=https://github.com/cyanxxy/whisperjot/releases/download/v<version>/ \
  ./macos/scripts/release.sh
```

`JOT_UPDATE_DOWNLOAD_PREFIX` is where the DMG will be served from; leave it
out when the DMG sits next to the feed. The script writes `build/release/updates/`
with the DMG and the feed. Upload both.

- **Bump `CURRENT_PROJECT_VERSION` every release.** Sparkle compares build
  numbers, not version strings: a release with the same build number is not
  an update to anyone.
- Checking is off until the user switches it on (`SUEnableAutomaticChecks` is
  false in `macos/project.yml`), because of the no-phone-home promise in
  `docs/PRIVACY.md`. Making it on by default is one line there and a rewrite
  of that promise; removing the key instead makes Sparkle ask each user on
  their second launch.
- The first release with an updater still has to be installed by hand.
  Updates start with the one after it.
- `xcodebuild -exportArchive` re-signs Sparkle's helpers with the Developer
  ID, which is the flow Sparkle documents. Do not add `--deep` to any
  `codesign` call here: Sparkle's documentation names it as what breaks them.

## Every release

1. `./scripts/test.sh` green; magic checklist pass (docs/design/product-reliability.md §8).
2. Bump `MARKETING_VERSION` (and `CURRENT_PROJECT_VERSION`) in `macos/project.yml`, `<Version>` in `windows/Directory.Build.props`, `Identity/@Version` in `windows/src/WhisperJot.App/Package.appxmanifest`, and `AppVersion` in `windows/installer/WhisperJot.iss` (`AppIdentityTests` checks they match).
3. Tag + push, or run `macos/scripts/release.sh` locally for the macOS DMG.
4. Smoke the DMG on a clean account: onboarding → key → permissions → first dictation.

## Windows installer (`.exe` and `.msix`)

The WinUI 3 app compiles only on Windows (x64 or Arm64). `windows/scripts/release.ps1`
builds the pinned `transcribe.cpp` engine if needed, publishes `WhisperJot.App`
unpackaged as Native AOT with `WindowsAppSDKSelfContained=true` (so users need
no separate .NET or Windows App Runtime download), and wraps it into a per-user
Inno Setup 6 installer (`WhisperJot-<version>-<arch>-setup.exe`, no UAC prompt,
registers and cleans up `whisperjot://`).

### Local build on Windows

Install Inno Setup 6 once (`winget install --id JRSoftware.InnoSetup --exact`),
then from `windows/`:

```powershell
powershell -ExecutionPolicy Bypass -File ./scripts/release.ps1                # x64 .exe (or arm64 on Arm PCs)
powershell -ExecutionPolicy Bypass -File ./scripts/release.ps1 -Format All    # both .exe and .msix
```

Output lands in `windows/artifacts/release/WhisperJot-<version>-<arch>-setup.exe`.

### Code signing (Windows SmartScreen)

An unsigned `.exe` still installs and runs, but triggers Windows SmartScreen.
Pass either a `.pfx` certificate or a thumbprint from the local certificate store
to sign `WhisperJot.exe`, the uninstaller, and the setup `.exe`:

```powershell
powershell -ExecutionPolicy Bypass -File ./scripts/release.ps1 `
  -CertPath path\to\cert.pfx -CertPassword "..."
```

### Cloud build via GitHub Actions (from macOS)

Pushing a `v*` tag triggers `.github/workflows/release.yml` automatically and
attaches both `x64` and `arm64` `.exe` installers (plus the macOS `.dmg` when
Apple CI secrets are configured) to the GitHub Release. To build Windows alone
without tagging:

```bash
gh workflow run Release -f platforms=windows -f windows_arch=x64 -f windows_format=Exe
```

Optional repository secrets for signed Windows cloud builds:
`WIN_SIGNING_CERT_PFX` (base64-encoded `.pfx`) and `WIN_SIGNING_CERT_PASSWORD`.
Without them, the workflow still produces unsigned `.exe` installers.
