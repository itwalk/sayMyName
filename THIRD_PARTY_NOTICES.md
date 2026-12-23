# Third-party notices

SayMyName depends on third-party software and optional model weights. Those
components remain subject to their own license terms.

## Runtime dependencies

| Component | Version | License | Project |
| --- | --- | --- | --- |
| Argmax OSS / WhisperKit | 1.1.0 | MIT | <https://github.com/argmaxinc/argmax-oss-swift> |
| sherpa-onnx | 1.13.6 | Apache-2.0 | <https://github.com/k2-fsa/sherpa-onnx> |
| ONNX Runtime | 1.27.1 | MIT | <https://github.com/microsoft/onnxruntime> |
| swift-argument-parser | 1.8.2 | Apache-2.0 with Swift runtime library exception | <https://github.com/apple/swift-argument-parser> |

The exact resolved revisions are recorded in
`SayMyName.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

## Community DMG · 0.1.0-alpha · Apple Silicon

The source ZIP references package dependencies. The community disk image
contains compiled code and includes the license texts and upstream notices
in SayMyName.app/Contents/Resources/licenses. The source tree has the same
files in `licenses/`, with a SHA-256 manifest. SayMyName's MIT license applies
to its own code. See the component terms when redistributing a binary.

- Argmax OSS 1.1.0 includes adapted swift-transformers code. Keep
  Argmax-MIT.txt and Argmax-NOTICES.txt together.
- The Swift package [onnxruntime-libs v1.27.1](https://github.com/csukuangfj/onnxruntime-libs/tree/1fbef5f2a1b5c2691fe9411243f3a8afe9a0b169)
  wraps the [Microsoft ONNX Runtime v1.27.1](https://github.com/microsoft/onnxruntime/tree/v1.27.1)
  static macOS framework. Its [build workflow](https://github.com/csukuangfj/onnxruntime-libs/blob/1fbef5f2a1b5c2691fe9411243f3a8afe9a0b169/.github/workflows/macos-xcframework.yaml)
  checks out Microsoft sources by version. The wrapper has no top-level license.
  We include Microsoft's MIT license and ThirdPartyNotices.txt for that version.
  No wrapper repository scripts are redistributed in the app.
- [sherpa-onnx v1.13.6](https://github.com/k2-fsa/sherpa-onnx/tree/v1.13.6)
  is Apache-2.0. For this image its unmodified C interface is compiled with
  TTS and speaker diarization disabled. The link map is checked to exclude
  the original all-feature C entry point and eSpeak NG / Piper implementations.
  The default Xcode build and local-test DMGs do not have this exclusion.
  Do not redistribute them under this inventory.
- The speech stack includes kaldi-native-fbank 1.22.3, kaldi-decoder 0.3.0,
  kaldifst 1.8.0, OpenFst 1.8.5-2026-07-09 and simple-sentencepiece 0.7
  (Apache-2.0, see individual notices and sherpa-onnx.txt for the full terms),
  KissFFT (BSD-3-Clause, Mark Borgerding), nlohmann/json 3.12.0 (MIT) and
  Eigen headers (primarily MPL-2.0). Unmodified [Eigen 5.0.1 source](https://gitlab.com/libeigen/eigen/-/archive/5.0.1/eigen-5.0.1.tar.gz)
  is available under the terms reproduced in Eigen.txt. Additional upstream
  notices are provided for completeness and do not imply every optional
  feature is present.

## Model weights

No ASR model weights are included in this repository.

### SenseVoiceSmall and Silero VAD

SenseVoiceSmall by Alibaba Group (FunASR), converted to int8 by
[sherpa-onnx](https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html).
The installer requests the 2024-07-17 zh-en-ja-ko-yue int8 archive.
The archive license reference points to FunASR. Review the
[official model card](https://huggingface.co/FunAudioLLM/SenseVoiceSmall),
[model agreement, including attribution in §2.2](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)
and [upstream clarification](https://github.com/QwenAudio/SenseVoice#license).
Keep the model name, author and source with any permitted use. Check the
specific conversion terms separately before any redistribution.

The installer also fetches silero_vad.onnx via sherpa-onnx for speech
segmentation. [Silero VAD by Silero Team](https://github.com/snakers4/silero-vad)
publishes [MIT terms](https://github.com/snakers4/silero-vad/blob/master/LICENSE).
The script pins the model, tokens and VAD by SHA-256.

### WhisperKit

WhisperKit can download [Core ML conversions](https://huggingface.co/argmaxinc/whisperkit-coreml)
of [OpenAI Whisper](https://github.com/openai/whisper#license). Both upstream
pages list MIT terms. Verify the selected model and any tokenizer assets
before distribution. No model download is required for building the source.
