# Releasing CleanerEdit

These are the steps that need a person: the Sparkle key, Apple notarization, publishing, and a clean machine.
Everything that can run without credentials is already scripted and tested:

- `scripts/release/dry-run.sh` builds a DMG from the ad-hoc Release app, signs an appcast for it with a throwaway
  EdDSA key, and checks the signature. It last passed in Phase 9 (docs/phases/phase-9.md).

The `scripts/release/*.sh` scripts stop with an error when a credential they need is missing. They never fall back
to ad-hoc signing.

## One-time setup

The Developer ID certificate and the notarization profile are shared with CleanerShot and already in the login
keychain. `scripts/release/env.sh` holds the release settings (team, signing identity, notary profile, feed URL,
Sparkle key account); it contains no secrets.

1. **Check the certificate and the notary profile.**
   ```
   security find-identity -v -p codesigning | grep "Developer ID Application"
   xcrun notarytool history --keychain-profile cshot-notary
   ```
2. **Sparkle EdDSA key** (PLAN 4). Create it once and keep it forever: an installed app only accepts updates signed
   with the key it shipped with. CleanerEdit has its own key, keychain account `cleaneredit`, separate from
   CleanerShot's.
   1. Run `scripts/build.sh` once so SwiftPM fetches Sparkle's tools.
   2. Generate the key. The private half goes into the login keychain, and the command prints the public half:
      ```
      build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account cleaneredit
      ```
   3. Put the public key in `CE_SPARKLE_PUBLIC_ED_KEY` in `scripts/release/env.sh` and commit it.
   4. Back up the private key outside the repository, for example in a password manager:
      ```
      build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account cleaneredit -x ~/Documents/cleaneredit-sparkle.key
      ```
   - `project.yml` uses the Phase 0 test key (`SPARKLE_PUBLIC_ED_KEY`) only for ad-hoc builds. The Distribution
     configuration takes `CE_SPARKLE_PUBLIC_ED_KEY`.
3. **Update feed.** Every release attaches its `appcast.xml`, so the app reads
   `https://github.com/crusell/cleaneredit/releases/latest/download/appcast.xml` (`CE_FEED_URL`). No GitHub Pages
   is needed. This URL is built into every shipped app; moving it later needs a release that still reads the old
   feed.

## Each release

Choose `VERSION`, for example `1.0.0`, and `BUILD`, an integer that is larger than the previous release's.
Sparkle compares `BUILD`. Load the release settings in the shell first:
```
source scripts/release/env.sh
```

1. **Release gate.** Run everything on the reference machine (PLAN 7: base Apple-silicon MacBook Air), signed in,
   with the screen unlocked. A locked screen makes the frame measurements fall back to offscreen rendering. A
   missed budget blocks the release (PLAN 3.12).
   ```
   scripts/test.sh
   scripts/perf-gate.sh                 # writes docs/perf-results.md; must say "Gate: PASS"
   scripts/hotexit-harness.sh 100 1     # PLAN 8 Phase 2: 100 runs, 0 failures
   scripts/soak.sh 28800                # 8 hours; must end with "flat": true
   ```
   Commit the updated `docs/perf-results.md`.
2. **Build and sign.**
   ```
   scripts/release/build-release.sh VERSION BUILD
   ```
   This builds the Distribution configuration and re-signs Sparkle's helpers and the app with the Developer ID
   identity (hardened runtime, secure timestamp, PLAN 4 entitlements without the ad-hoc
   `disable-library-validation`). It then checks the signature, the sandbox, and that `SUPublicEDKey` matches.
3. **DMG.**
   ```
   mkdir -p build/release/updates
   scripts/release/make-dmg.sh build/release/CleanerEdit.app build/release/updates/CleanerEdit-VERSION.dmg
   ```
   `make-dmg.sh` signs the DMG because `CE_SIGN_IDENTITY` is set.
4. **Notarize and staple.**
   ```
   scripts/release/notarize.sh build/release/updates/CleanerEdit-VERSION.dmg
   ```
   This waits for Apple, staples the ticket, and checks the app inside with `spctl`. If notarization fails, run
   `xcrun notarytool log <submission-id> --keychain-profile cshot-notary` to see why.
5. **Release notes.** Write `build/release/updates/CleanerEdit-VERSION.md`. Sparkle shows it in the update dialog.
6. **Appcast.** It lists only this release; older releases keep their own appcast.
   ```
   CE_DOWNLOAD_URL_PREFIX=https://github.com/crusell/cleaneredit/releases/download/vVERSION/ \
     scripts/release/make-appcast.sh build/release/updates
   ```
   - `generate_appcast` signs the DMG with the `cleaneredit` key from the keychain.
   - It refuses to sign if the app's `SUPublicEDKey` does not match that key.
7. **Publish.** Tag the release and attach the DMG, its release notes, a copy named `CleanerEdit.dmg` and the appcast. The copy keeps
   `https://github.com/crusell/cleaneredit/releases/latest/download/CleanerEdit.dmg` pointing at the newest release.
   ```
   cp build/release/updates/CleanerEdit-VERSION.dmg build/release/CleanerEdit.dmg
   git tag vVERSION && git push origin vVERSION
   gh release create vVERSION --latest --notes-file build/release/updates/CleanerEdit-VERSION.md \
     build/release/updates/CleanerEdit-VERSION.dmg build/release/updates/CleanerEdit-VERSION.md \
     build/release/CleanerEdit.dmg build/release/updates/appcast.xml
   ```
   Installed apps see the update as soon as the release is published as latest.
8. **Check on a clean machine** (PLAN 8 Phase 9 exit criterion). Use a fresh macOS 26 install or VM that never had
   CleanerEdit or Xcode.
   1. Download the DMG from the release page in Safari, open it, and drag CleanerEdit to Applications.
   2. Launch it. Gatekeeper must not warn, beyond the usual "downloaded from the internet" prompt.
   3. Check the app:
      ```
      spctl --assess --type execute -vv /Applications/CleanerEdit.app
      ```
      It must report `source=Notarized Developer ID`.
   4. Open a file, a folder and a Markdown preview. Quit with unsaved text, relaunch, and check that the text is
      back.
   5. The app runs with the space-efficient allocator from `LSEnvironment` (docs/phases/phase-9.md):
      ```
      ps -wwE -p "$(pgrep -x CleanerEdit)" | tr ' ' '\n' | grep MallocSpaceEfficient
      ```
      It must print `MallocSpaceEfficient=1`. Check it again after the update below (7.3).
   6. Second launch: Sparkle asks whether to check for updates automatically (opt-in).
   7. Update from N to N+1:
      1. With version N installed, publish N+1 (steps 1–7).
      2. Choose CleanerEdit › Check for Updates…. The update downloads, installs through Sparkle's sandboxed
         installer, and relaunches.
      3. CleanerEdit › About shows N+1. The session is restored.

## Human checks that are not part of any script

Record the results in the release notes or the phase notes.

- **VoiceOver** (PLAN 3.6, PLAN 8 Phase 9):
  - It reads the current line and moves by character, word and line.
  - It announces selection changes, and typing works with VoiceOver on.
  - Tabs are read as "tab", with "edited" for unsaved ones. VO-Space selects a tab; the Actions rotor offers
    "Close Tab".
  - Settings panes can be navigated.
  - In a large file, moving far (⌘↓, then VO keys) keeps reading the text around the caret. The accessibility
    value is a window of about 8 KB around the caret, not the whole file.
- **Japanese IME** (Kotoeri romaji): marked text, the candidate window under the caret, commit, reconversion.
- **Emoji & Symbols** (⌃⌘Space), press-and-hold accents, dictation.
- **Increase Contrast, Reduce Transparency, Reduce Motion** (System Settings › Accessibility › Display). The tab bar
  and sidebar use system materials and must follow these settings.
- **Full Keyboard Access:** the Settings window and the command palette can be used from the keyboard. Switch tabs
  with ⌘⇧] and ⌘⇧[ (the tab bar itself takes no keyboard focus; see docs/phases/phase-9.md).
