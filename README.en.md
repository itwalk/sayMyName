# SayMyName

English | [简体中文](README.md)

An offline-first, privacy-friendly native macOS menu-bar voice input tool.

> **v0.1.0-alpha · Apple Silicon · macOS 14 or later**

> The community build is ad hoc signed without a Developer ID or Apple notarization. macOS may block first launch.

## Download and install

From [GitHub Releases](https://github.com/itwalk/sayMyName/releases), get **SayMyName-0.1.0-alpha-arm64.dmg** and its matching `.dmg.sha256` file. If the DMG is unavailable, [build from source](#run-from-source). The source ZIP requires compilation.

![Installation diagram showing Applications, Privacy and Security, and the first-run guide](docs/install/en.svg)

1. **Verify the download.** Confirm you trust the repository and release. Save both files to Downloads with their original names. Run the commands below in Terminal and look for `OK`. A checksum detects changed bytes but cannot authenticate the publisher.
2. **Copy the app.** Open the DMG, drag SayMyName to Applications, eject the disk image and launch from Applications. The DMG includes an offline guide in `START-HERE.html`.
3. **Check security prompts.** If the warning is only about an unidentified developer and you trust the download, open System Settings → Privacy & Security within an hour of attempting launch. Find SayMyName, click Open Anyway and authenticate. Managed devices may prohibit exceptions. Consult your administrator or [Apple guidance](https://support.apple.com/102445).
4. **Start speaking.** Look for the waveform in the menu bar and follow [First launch](#first-launch). Download one model and grant permissions. Right Option needs Input Monitoring. Option + Space skips that permission. Local dictation requires no account or API key.

```sh
cd ~/Downloads
shasum -a 256 -c SayMyName-0.1.0-alpha-arm64.dmg.sha256
```

**Stop if verification fails or macOS reports damage or malware.** Keep Gatekeeper and quarantine protections enabled. Quit the old version before upgrading. Check permissions again if shortcuts or pasting stop working.

## Features

- The default shortcut is **Right Option**: hold to talk, release to paste, double-tap to lock hands-free. Pick a preset in Trigger settings (`Option + Space` needs no Input Monitoring permission, plus Right Command, F5, Fn) or record a custom shortcut, and choose a trigger mode (hold / double-tap lock, tap toggle, hold only, double-tap only).
- Local mixed Chinese/English recognition with SenseVoice Small int8.
- WhisperKit supports automatic language detection or fixed Chinese or English.
- Local filler-word cleanup and Simplified Chinese normalization.
- Smart refinement: detects spoken self-corrections ("three, no wait, four") and stuttered phrases, triggering the LLM regardless of length; the LLM sees the full raw transcript, never a stripped draft.
- Personal dictionary: terms are suggested to the LLM; misspelling rules run deterministically on-device (longest-first, single pass, no cascading) and work in Local-only mode too. JSON import/export supported.
- Transcript history: the latest 20 entries stay in memory by default; the menu bar offers copy / re-paste / fix-a-word. Optional local persistence with 0600 permissions, a retention policy, and one-click erase.
- Per-app profiles: four built-in templates (General / Code & Terminal / Instant Messaging / Documents & Mail) switch prompt and refinement mode with the foreground app; chat apps can drop the trailing period.
- 5-minute recordings: SenseVoice segments via Silero VAD at natural pauses (25 s forced split with 0.3 s overlap dedup), WhisperKit uses its 30 s sliding window; the overlay shows a live timer that turns red in the last 15 seconds. Without the VAD model the ceiling falls back to 60 s.
- LLM timeout protection: configurable 2–30 s plus a length-aware budget (`max(configured, min(30, 3 + chars/40))`) so long refinements no longer fall back prematurely.
- Dictate-and-translate: switch the target language (EN/JA/ZH/DE) from the menu bar; the whole dictation is translated by the LLM and pasted without being forced back to Simplified Chinese. Disabled automatically in Local-only mode.
- Voice rewrite of selected text (experimental): an independent hold-to-talk shortcut records an instruction ("make this more formal") and rewrites the current selection. Only the Accessibility selected text is read (never the clipboard); focus and selection are re-verified before dispatch, and a failed verification falls back to copying the result. Requires explicit opt-in in Settings; unavailable in Local-only mode.
- Works with DeepSeek, Ollama, and other compatible services.
- Local-only, smart, and always-refine modes with automatic local fallback.
- API keys are stored in macOS Keychain; recordings stay in memory. By default, history is temporary. The last 20 transcripts are available in memory until quit.
- If the original app loses focus or quits, use Copy recent transcript in
  the menu bar to retrieve the result.
- Native Swift 6, SwiftUI, and AppKit; no Electron runtime.

## Pipeline

```text
Recording shortcut → AVAudioEngine → SenseVoice/WhisperKit → local text cleanup
                                                ↓ optional
                                      OpenAI-compatible LLM
                                                ↓
                                    pasteboard + Command-V
```

SenseVoice runs directly inside the app through sherpa-onnx and ONNX Runtime.
It does not require Ollama. Ollama is needed only when selected as the optional
text-refinement endpoint.

See [Architecture](docs/ARCHITECTURE.md) for implementation details.

## Requirements

- macOS 14 or newer
- Apple Silicon Mac
- A Swift 6-capable Xcode for source builds
- About 228 MB of disk space for the SenseVoice model

## Run from source

1. Open `SayMyName.xcodeproj` in Xcode.
2. Wait for Swift Package Manager to resolve dependencies.
3. Select your own development team under Target → Signing & Capabilities and,
   if needed, choose a unique bundle identifier.
4. Run the SayMyName scheme and follow the setup assistant.

## First launch

1. Select SenseVoice Small or WhisperKit. Review and accept the model terms, then click Download and install. Allow additional space for temporary files.
2. Grant Microphone and Accessibility. Right Option also requires Input Monitoring. Choose Option + Space to start and stop by tapping without Input Monitoring.
3. Try speaking with the shortcut or recording button. The local test skips history, paste and LLM requests.
4. Click Finish to stay in Local only mode. In a text editor, hold Right Option, speak and release to paste.
5. Optionally choose DeepSeek, OpenAI, Ollama or a custom provider, select Smart or Always, enter the model and key and test the connection. Ollama requires a running server with an installed model.

Upgrades keep existing settings. Reopen Setup from the menu bar anytime. Settings supports retry, reinstall and moving app-managed models to Trash. Prior shared WhisperKit caches are read-only. Choose Tiny, Base, Small, Medium or Large v3 Turbo. Tokenizer files may download on first use. Larger models have not been benchmarked here.

The optional terminal alternative is `scripts/install-sensevoice.sh --accept-model-license` after reviewing and accepting the model terms.

SayMyName is an agent-style menu-bar app, so it has no Dock icon. Look for the
waveform icon on the right side of the menu bar. While recording, an overlay appears
near the bottom of the screen. It waits ~130 ms before showing, so accidental taps
never flash. Pressing another key (e.g. `Opt + ←`) silently cancels the take; during
hands-free recording, Esc or the overlay buttons cancel it.

## SenseVoice model

The installer downloads
`sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17` from the official
sherpa-onnx release and verifies the model, tokens and Silero VAD. Review the [model terms and credits](THIRD_PARTY_NOTICES.md) before installing.

Installation directory:

```text
~/Library/Application Support/SayMyName/Models/sensevoice-small-int8/
├── model.int8.onnx
├── tokens.txt
├── silero_vad.onnx
└── MODEL_LICENSE_REFERENCE.txt (if supplied)
```

See the upstream
[SenseVoice model documentation](https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html)
before downloading.

## LLM refinement

Use a direct HTTPS or loopback HTTP URL without credentials, query or fragment.
Redirects are blocked. Save a key again after changing the endpoint.

SayMyName sends a non-streaming OpenAI Chat Completions request to
`${Base URL}/chat/completions` with Bearer authentication.

| Provider | Base URL | Example model | API key |
| --- | --- | --- | --- |
| DeepSeek | `https://api.deepseek.com` | `deepseek-flash` | DeepSeek API key |
| Ollama | `http://127.0.0.1:11434/v1` | Exact name from `ollama list` | Any non-empty value, such as `ollama` |
| Zhipu standard API | `https://open.bigmodel.cn/api/paas/v4` | A GLM model enabled for the account | Standard API key |

Remote endpoints must use HTTPS. HTTP is allowed only for loopback hosts.
For a cold local model, increase the timeout to 10 seconds. Use **Always
refine** for the first connectivity test, then switch back to **Smart LLM**.

## Privacy

- Audio is processed in memory and is not written to an audio file.
- Optional persistent history is an unencrypted local JSON file.
- When LLM refinement is used, the draft and system prompt are sent to the
  configured endpoint. LLM tasks also include dictionary hints. Translation sends dictated text, and rewrite sends the selection and spoken instruction. The connection probe uses fixed text only.
- Select **Local only** to avoid sending text to any LLM endpoint.

Read the complete [Privacy document](PRIVACY.md).

## Command-line build

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project SayMyName.xcodeproj \
  -scheme SayMyName \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build
```

Use the [release guide](docs/RELEASING.md) for the community package. It excludes speech synthesis code and includes dependency notices. Use ordinary Xcode builds only for development.

## Known limitations

- Only one LLM endpoint profile is stored.
- SenseVoice currently uses the ONNX Runtime CPU provider, not the ANE.
- There is no automatic updater or notarized installer.
- macOS permissions are tied to code identity and may need to be granted again
  after changing signing or bundle identifiers.

## Contributing and license

Read [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) before contributing or
redistributing builds.

SayMyName source code is available under the [MIT License](LICENSE). Third-party
dependencies and model weights remain under their own terms.
