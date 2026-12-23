# Architecture

SayMyName is a macOS 14+ agent application built with Swift 6, SwiftUI, AppKit,
AVFoundation, Quartz, and Swift Package Manager dependencies.

## Runtime flow

1. `DictationHotKeyManager` reports key edges from a `CGEventTap`
   (`flagsChanged | keyDown`) for modifier shortcuts (Right Option, Right Command, Fn),
   and from `RegisterEventHotKey` for combos like `Option + Space` or standalone
   function keys such as F5 — the latter without Input Monitoring permission.
2. `DictationTriggerStateMachine` is a pure, unit-tested decision core: it maps
   press/release/chord/escape edges and wall-clock deadlines to effects
   (start capture, show overlay after 130 ms, lock hands-free, finish, cancel
   silently). Chord Guard cancels whenever a foreign key is pressed while a
   modifier shortcut is held, and a 320 ms window decides double-tap locks.
3. `DictationCoordinator` remembers the foreground application and applies the
   trigger effects. Session IDs invalidate pending permission requests, timers,
   and processing callbacks on cancellation.
4. `AudioRecorder` captures microphone samples with `AVAudioEngine`, using a
   preallocated ring per session. A serial worker converts to mono 16 kHz
   float PCM and drains the converter before recognition.
5. The selected `SpeechRecognizing` implementation performs local ASR:
   - `SenseVoiceASREngine` uses sherpa-onnx and ONNX Runtime in-process.
   - `WhisperKitASREngine` uses WhisperKit/Core ML.
6. `SmartRefinementPolicy` removes selected filler words, normalizes whitespace,
   converts Chinese output to Simplified Chinese, and decides whether the LLM
   should be called. In Smart mode, self-correction signal words ("不对", "说错了",
   "wait", "I mean"…) and consecutive duplicate phrases bypass the length
   threshold. The LLM path sends the whitespace-collapsed RAW transcript so the
   model judges slips of the tongue on full context. `OpenAICompatibleLLMClient`
   raises the request timeout with text length (capped at 30 s).
7. `PersonalDictionaryStore` (Application Support `dictionary.json`, 0600)
   contributes a terminology hint to the LLM system prompt and runs
   deterministic misspelling replacements on the final output of every route:
   longest source first, single pass over the original text, no cascading.
8. `TranscriptHistoryStore` remembers every produced transcript BEFORE
   injection (latest 20, memory only by default; optional 0600 JSON persistence
   with retention). Injection outcomes update the record status
   (pending/dispatched/failed/cancelled) and the menu bar offers copy, re-paste,
   and "fix a word" per record.
9. `OpenAICompatibleLLMClient` optionally sends text to a non-streaming
   `${baseURL}/chat/completions` endpoint. Failures fall back to the local text.
10. The coordinator retains a result before injection. `TextInjector` checks
   the original foreground app, dispatches Command-V, and restores the previous
   pasteboard only while it still owns the change count, including on cancellation.
11. `AppProfileStore` (Application Support `app-profiles.json`, 0600) binds the
   four built-in templates (General, Code & Terminal, Instant Messaging,
   Documents & Mail) to bundle IDs. The coordinator applies the bound prompt
   and refinement-mode override, and chat profiles strip the trailing period.
12. Long recordings: `DictationLimits` derives the ceiling (300 s when
   WhisperKit is active or Silero VAD is installed; otherwise 60 s for
   SenseVoice). `SpeechSegmenter` uses VAD pauses to split the entire recording into ≤25 s chunks with a
   0.3 s overlap on forced splits, `TranscriptJoiner` collapses the duplicated
   boundary text, and `SileroVAD` wraps sherpa-onnx's voice activity detector.
   Both engines report decode progress shown in the overlay timer.
13. `LLMTaskKind` separates the three LLM jobs: dictation refinement keeps the
   language guardrail and Simplified-Chinese normalization; selection rewriting
   (`rewriteSelection(instruction:)`) and whole-dictation translation
   (`translate(targetLanguage:)`) may cross languages and skip both. The
   menu-bar Translate picker and the per-profile mode decide the path.
14. `SelectionReader` captures the focused element's selected text via
   Accessibility (clipboard round-trips are never used) into a
   `SelectionSnapshot`. Before dispatch, the snapshot is re-captured and
   compared (process, app, window, range length, text); on mismatch the
   rewrite is copied to the clipboard instead of pasting. The rewrite
   shortcut is a second, independent hot-key manager, and results always
   land in the transcript history first.
15. `DictationOverlayWindowController` displays transient status near the bottom
   of the active screen with a live `MM:SS / MM:SS` recording timer that turns
   red for the final 15 seconds. Hands-free recordings keep the buttons
   clickable while the rest of the panel passes clicks through to the app
   underneath.

## State machine

```text
idle → recording → transcribing → refining? → injecting → idle
  └──────────────────── failure ────────────────────────┘
```

The local ASR model is retained for five minutes after a successful
transcription. A new dictation cancels the unload task; inactivity releases the
recognizer to reduce resident memory.

## Storage boundaries

- `UserDefaults`: engine, LLM endpoint/model/timeout, mode, and system prompt.
- Keychain: one LLM API key.
- Application Support: user-installed models, dictionary, profiles and opt-in JSON history.
- Memory: active audio buffer and up to 20 recent transcripts.
- Unified Logging: state and hot-key diagnostics, not transcript content.

## Permissions

The app is not sandboxed because global input monitoring and cross-application
text injection are core functionality. Hardened Runtime is enabled. It requests
Microphone, Input Monitoring, and Accessibility access. `LSUIElement` hides the
Dock icon and keeps the app in the menu bar.

## Dependency boundary

Model weights are deliberately excluded from the source repository and app
bundle. This keeps the binary small and preserves the separation between the
project's MIT license and third-party model terms.
