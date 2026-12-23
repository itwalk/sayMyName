# Releasing SayMyName

This checklist separates source releases from installable macOS binaries.

## Before making a repository public

- Check author and committer identities, all branches, tags, CI logs, artifacts,
  issues and pull requests. Publishing source alone can use a clean snapshot
  in a separate repository with a verified GitHub no-reply address. Preserve
  the original private history and all applicable notices and contributor credits.
- Scan all reachable commits (including merge diffs) and the extracted release
  tree with Gitleaks. Run `gitleaks git --redact --log-opts="--all -m" .`
  and `gitleaks dir --redact PATH_TO_EXTRACTED_SOURCE`. Inspect each finding.
  The public tokens.txt SHA-256 can trigger the generic API key heuristic.
- Enable private vulnerability reporting when available. Check Actions and
  repository access before inviting public contributions.

## Source release

1. Update `CHANGELOG.md` and remove the `-alpha` wording when appropriate.
2. Set `MARKETING_VERSION` and increment `CURRENT_PROJECT_VERSION` in the Xcode
   target.
3. Confirm `Package.resolved` contains the intended dependency versions.
4. Run tests and a clean unsigned build:

   ```sh
   xcodebuild -scheme SayMyName -destination 'platform=macOS' \
     -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO test
   ```

   ```sh
   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
   xcodebuild -project SayMyName.xcodeproj \
     -scheme SayMyName \
     -configuration Release \
     -destination 'platform=macOS' \
     -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO clean build
   ```

5. Run `git diff --check` and review `git status --ignored`.
6. Verify that no `.onnx`, model archives, `.app`, `.dmg`, `.zip`, credentials,
   Xcode user state, or build output is tracked.
7. Tag the reviewed commit, for example `v0.1.0-alpha.1`, and publish release
   notes derived from the changelog.

## Local testing

Use `scripts/build-local-dmg.sh /absolute/path/to/Release/SayMyName.app`
with a local Release build. This signs a temporary copy ad hoc, creates a
compressed image under dist, verifies it and writes a SHA-256 sidecar.
Keep this artifact private. It does not have a Developer ID or notarization.

## Community Alpha for Apple Silicon

1. Run the tests above. Use an Apple Silicon Mac with Xcode, the pinned Swift packages and internet access. Run `scripts/build-alpha.sh` from the project root. The optional first argument is an absolute DerivedData directory. The default is `.build/alpha`.
2. The first build stages dependencies. The script checks the SwiftPM revisions and header downloads, compiles the upstream C entry point with TTS disabled, and links that object before the archive. Only the final build passes through the link-map checks, license bundle, local signature and image verification. See [binary review](BINARY-REVIEW.md).
3. Use only `dist/SayMyName-0.1.0-alpha-arm64.dmg` and its matching sidecar. Never upload the intermediate app, an old DMG, Apple Development builds, or local test images. Disclose ad hoc signing and lack of notarization in the release. The OS may block launch.
4. Mount read-only. Verify the Applications shortcut, offline guide, `codesign --verify --deep --strict`, and the manifest inside Contents/Resources/licenses. Check `spctl --assess --type execute` separately. Rejection is expected for this identity. Keep model weights outside the image.
5. Stage the reviewed source ZIP and its own SHA-256 file. Verify all checksums from the assets directory, then use [the bilingual release text](RELEASE-v0.1.0-alpha.md). Keep the public tag in sync with the source. Do not use private review reports as assets.
6. A clean-Mac first run is deferred. Retain that caveat until someone has downloaded the quarantined DMG on a second device, checked launch and onboarding, installed the model, granted microphone and other permissions, dictated and pasted offline, and tested an update.

## Future notarized releases

For a signed distribution, keep the same dependency screening and license files, then sign the embedded frameworks and app with Developer ID Application, hardened runtime and a secure timestamp. Sign and notarize the finished image, staple and validate the ticket, repeat Gatekeeper checks, then regenerate all checksums and remove the ad hoc notice only after verification.
