# Releasing WhisperJot

The public [WhisperJot releases](https://github.com/cyanxxy/whisperjot/releases)
start with tag `0.1.0` (Mac build 11). The earlier `v0.1.0` tag refers to
build 10 and has no published release.

The direct download and the [Homebrew cask](../Casks/whisperjot.rb) use the
same signed and notarized app. Homebrew consumes the ZIP. Direct downloads
use a signed macOS Installer package inside a signed disk image.

`.github/workflows/release.yml` runs on `v*` tags and by hand. A bare tag
such as `0.2.0` does not trigger it. See “CI releases” for signing secrets.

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

## Signing the installer and disk image

Xcode can sign the app during export with a cloud-managed certificate.
The private key stays with Apple, so `codesign` cannot use it to sign the
disk image. For a public DMG, follow [Apple’s packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)
and use two local identities for the same team. **Developer ID Application**
signs the app and disk image. **Developer ID Installer** signs the package.

To get a certificate with a local private key (once, ~2 minutes):

1. **Keychain Access → Certificate Assistant → Request a Certificate From a
   Certificate Authority…** — enter your Apple ID email, choose *Saved to disk*,
   and save the `.certSigningRequest`. This creates the private key locally.
2. **[developer.apple.com/account/resources/certificates](https://developer.apple.com/account/resources/certificates)
   → + → Developer ID Application**, upload the CSR, download the `.cer`.
3. **Double-click the `.cer`** to install it.
4. Repeat with a separate request for **Developer ID Installer**. Use
   `security find-identity -v` to confirm both are present. Filtering by
   `-p codesigning` hides the installer identity.

The Account Holder can issue both certificates. With cloud signing alone
the release script produces a verified ZIP only.

## One-time setup (personal Apple Developer Program account)

**The team this project signs with is `WB8643V34A` (Mansour Damanpak)** — the
one hardcoded in `macos/project.yml` and used as the export team by
`macos/scripts/release.sh`. If Apple ever answers a certificate request with

> PLA Update available: You currently don't have access to this membership
> resource. To resolve this issue, agree to the latest Program License Agreement
> in your developer account.

then step 0 is: sign in at [developer.apple.com/account](https://developer.apple.com/account)
and accept the agreement. Nothing below can be issued until that is done.


1. For GitHub Actions, export the two Developer ID identities separately
   with their private keys in password-protected `.p12` files. Use the same
   strong, randomly generated passphrase for this pair only. Never commit
   these files or send them in chat.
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

From the repository root, include both pinned native decoders. TinyASR
uses Rust 1.96.0 and exports only its C interface to avoid symbol conflicts
with FluidAudio. No speech models are packaged. The Mac release job builds
it before loading signing credentials.

```bash
rustup toolchain install 1.96.0 --profile minimal
./macos/scripts/build-tinyasr.sh
./macos/scripts/build-transcribe.sh
./macos/scripts/release.sh
```

Look in `macos/build/release/` for the current version. The script keeps
earlier downloads. Use the filenames and SHA-256 values printed by this run.

- `WhisperJot-<version>-macOS-arm64.zip` contains the stapled app. The script
  extracts a fresh copy, validates its ticket and checks Gatekeeper.
- `WhisperJot-<version>.pkg` is a script-free installer for /Applications.
  Its component uses the upgrade action, strict bundle ID matching, version
  checks and no relocation. Installer asks the running app to quit.
- `WhisperJot-<version>.dmg` contains that same package. Run
  `./macos/scripts/verify-dmg.sh path/to/image.dmg path/to/installer.pkg`
  to check signatures, notarization, the embedded package, upgrade rules
  and extracted app without modifying Applications.
- Keep everything under `work-<version>/` private. When the notary profile
  is unavailable, `JOT_ALLOW_UNNOTARIZED=1` permits a local test package
  only. Never distribute a file marked `-LOCAL-ONLY`.

Test on a clean Mac and one with the previous release running. Finish any
dictation, run the package, accept the prompt to quit and reopen the app.
Check the menu, microphone, shortcut, typing into an allowed app and existing
History. Repeat with limited app access on macOS 27.3. Test a denied
permission, the ordinary Settings action and the separate reset action.

## Homebrew

This repository doubles as a [third-party tap](https://docs.brew.sh/Taps).
The explicit URL lets us use the existing repository name. Homebrew installs
the app from the ZIP and manages upgrades independently of Sparkle.

1. The release workflow checks all requested builds before publishing.
   For a manual release, upload the signed package, DMG, ZIP and checksums to
   the draft. Check the files before making it public.
2. After publication the workflow runs `./macos/scripts/update-cask.sh TAG`.
   For a local release, run it from the project root with the actual tag.
   It verifies the public ZIP against the local build and sets the version,
   tag prefix and SHA-256 in the cask. Commit the cask and check the README
   links. If a tap push fails, rerun just this step with the original ZIP.
3. On a clean Apple silicon Mac running macOS 26 or later, review the cask
   and test the tap. Homebrew 7 requires [trust](https://docs.brew.sh/Manpage)
   for third-party casks. Scope approval to WhisperJot.

```bash
brew tap cyanxxy/whisperjot https://github.com/cyanxxy/whisperjot.git
brew trust --cask cyanxxy/whisperjot/whisperjot
brew install --cask cyanxxy/whisperjot/whisperjot
spctl -a -t exec -vv /Applications/WhisperJot.app
```

For the next release, run `brew update` and
`brew upgrade --cask cyanxxy/whisperjot/whisperjot`. Check first launch and
dictation on a clean account and after an upgrade.

## CI releases (GitHub)

Use the existing **Release** workflow on `main` for a Mac-only release.
The tag must match the project version, optionally with a leading `v`.
Leave the tag field empty for artifacts only. Pushing a `v*` tag requests
both platforms. A Windows-only run does not access the Mac environment.

```bash
gh workflow run release.yml --ref main -f platforms=macos -f tag_name=0.3.0
```

**Before approving**, review the exact ref, commit, scripts and workflow
in the run. Only approve builds you trust. GitHub decrypts the credentials
for the approved job, and any code running in that job could access them.
Keep the `macos-release` environment limited to `main` and `v*` tags,
with a required owner review and administrator bypass disabled. The sole
maintainer can review their own runs. Do not copy these secrets into the
repository-wide secret store.

| macos-release environment secret | Value |
|---|---|
| `SIGNING_CERT_P12` | Base64 Developer ID Application identity |
| `INSTALLER_CERT_P12` | Base64 Developer ID Installer identity |
| `SIGNING_CERT_PASSWORD` | Passphrase protecting the two exports |
| `NOTARY_API_KEY` | App Store Connect key in PEM format |
| `NOTARY_API_KEY_ID` | Key ID |
| `NOTARY_API_ISSUER` | Issuer UUID for the team key |

The Mac job runs the Swift tests on GitHub’s `xcode-27` runner, then
imports each identity for its signing tool into a temporary Keychain.
It verifies the app, package and disk image and removes the Keychain
even if a step fails. Missing credentials fail the job. No release is
published if a requested build fails or approval is rejected.

Only the publish job has write access. It checks the downloads, writes
`SHA256SUMS.txt`, uploads to a draft, publishes it and updates the tap on
`main`. It refuses to overwrite a public release. Use the next version if
an already published installer needs to change.

The Windows job uses optional repository secrets `WIN_SIGNING_CERT_PFX`
and `WIN_SIGNING_CERT_PASSWORD` for Authenticode. Without them the
installers are unsigned and Windows may show a SmartScreen warning.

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
4. Test the DMG and Homebrew install on a clean account through first dictation.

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
