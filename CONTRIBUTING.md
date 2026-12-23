# Contributing

Thank you for helping improve SayMyName.

## Development setup

1. Use macOS 14 or newer on an Apple Silicon Mac.
2. Install a Swift 6-capable Xcode and accept its license.
3. Clone the repository and open `SayMyName.xcodeproj`.
4. Select your own development team and use a unique bundle identifier if
   Xcode requests signing configuration.
5. Install the optional SenseVoice model with
   `scripts/install-sensevoice.sh --accept-model-license`.
6. Build and run the `SayMyName` scheme.

Command-line compile check:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project SayMyName.xcodeproj \
  -scheme SayMyName \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build
```

## Pull requests

- Keep changes focused and explain user-visible behavior.
- Preserve Swift 6 strict-concurrency correctness.
- Do not commit model weights, build products, credentials, recordings, or
  transcripts.
- Run a clean build and `git diff --check` before opening a pull request.
- For hot-key, permission, or pasteboard changes, describe how the behavior was
  tested on macOS.
- Update README, privacy documentation, and third-party notices when behavior
  or dependencies change.

## Reporting bugs

Use the bug template and include macOS version, Mac model, selected ASR engine,
refinement mode, and reproducible steps. Redact all secrets and private text.
