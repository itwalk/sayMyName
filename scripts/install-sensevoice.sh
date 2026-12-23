#!/bin/zsh

set -euo pipefail

MODEL_NAME="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/${MODEL_NAME}.tar.bz2"
MODEL_SHA256="c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"
TOKENS_SHA256="f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
SILERO_NAME="silero_vad.onnx"
SILERO_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"
SILERO_SHA256="9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"
DESTINATION="${HOME}/Library/Application Support/SayMyName/Models/sensevoice-small-int8"

if [[ "${1:-}" != "--accept-model-license" ]]; then
    echo "SenseVoice model weights are third-party assets and are not covered by SayMyName's MIT license."
    echo "SenseVoiceSmall by Alibaba Group (FunASR), int8 conversion by sherpa-onnx."
    echo "Also installs Silero VAD by Silero Team (MIT). Review both sources:"
    echo "  https://github.com/snakers4/silero-vad/blob/master/LICENSE"
    echo "  https://huggingface.co/FunAudioLLM/SenseVoiceSmall"
    echo "  https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE"
    echo "  https://k2-fsa.github.io/sherpa/onnx/sense-voice/pretrained.html"
    echo
    echo "If you accept those terms, run:"
    echo "  scripts/install-sensevoice.sh --accept-model-license"
    exit 2
fi

for tool in curl tar shasum; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "Required tool not found: ${tool}" >&2
        exit 1
    fi
done

WORK_DIRECTORY="$(mktemp -d /private/tmp/saymyname-model.XXXXXX)"
trap '/bin/rm -rf "${WORK_DIRECTORY}"' EXIT
ARCHIVE="${WORK_DIRECTORY}/${MODEL_NAME}.tar.bz2"

echo "Downloading SenseVoice Small int8 from the sherpa-onnx release..."
/usr/bin/curl --disable --proto '=https' --proto-redir '=https' --fail --location --retry 3 --output "${ARCHIVE}" "${MODEL_URL}"


SOURCE_DIRECTORY="${WORK_DIRECTORY}/${MODEL_NAME}"
MODEL_FILE="${SOURCE_DIRECTORY}/model.int8.onnx"
TOKENS_FILE="${SOURCE_DIRECTORY}/tokens.txt"

# Stream only the expected members into our own files. Never extract archive paths.
/bin/mkdir "${SOURCE_DIRECTORY}"
/usr/bin/tar -xjOf "${ARCHIVE}" "${MODEL_NAME}/model.int8.onnx" > "${MODEL_FILE}"
/usr/bin/tar -xjOf "${ARCHIVE}" "${MODEL_NAME}/tokens.txt" > "${TOKENS_FILE}"
if [[ ! -s "${MODEL_FILE}" || ! -s "${TOKENS_FILE}" ]]; then
    echo "The downloaded archive does not contain the expected model files." >&2
    exit 1
fi

ACTUAL_MODEL_SHA256="$(/usr/bin/shasum -a 256 "${MODEL_FILE}" | /usr/bin/awk '{print $1}')"
ACTUAL_TOKENS_SHA256="$(/usr/bin/shasum -a 256 "${TOKENS_FILE}" | /usr/bin/awk '{print $1}')"

if [[ "${ACTUAL_MODEL_SHA256}" != "${MODEL_SHA256}" ]]; then
    echo "SenseVoice model checksum mismatch; installation stopped." >&2
    exit 1
fi

if [[ "${ACTUAL_TOKENS_SHA256}" != "${TOKENS_SHA256}" ]]; then
    echo "SenseVoice tokens checksum mismatch; installation stopped." >&2
    exit 1
fi

# Silero VAD enables segmented decoding of long (up to 5-minute) recordings.
echo "Downloading Silero VAD..."
SILERO_FILE="${WORK_DIRECTORY}/${SILERO_NAME}"
/usr/bin/curl --disable --proto '=https' --proto-redir '=https' --fail --location --retry 3 --output "${SILERO_FILE}" "${SILERO_URL}"
ACTUAL_SILERO_SHA256="$(/usr/bin/shasum -a 256 "${SILERO_FILE}" | /usr/bin/awk '{print $1}')"
if [[ "${ACTUAL_SILERO_SHA256}" != "${SILERO_SHA256}" ]]; then
    echo "Silero VAD checksum mismatch; installation stopped." >&2
    exit 1
fi
/bin/mkdir -p "${DESTINATION}"
/usr/bin/install -m 0644 "${MODEL_FILE}" "${DESTINATION}/model.int8.onnx"
/usr/bin/install -m 0644 "${TOKENS_FILE}" "${DESTINATION}/tokens.txt"

if /usr/bin/tar -xjOf "${ARCHIVE}" "${MODEL_NAME}/LICENSE" > "${SOURCE_DIRECTORY}/LICENSE"; then
    /usr/bin/install -m 0644 "${SOURCE_DIRECTORY}/LICENSE" "${DESTINATION}/MODEL_LICENSE_REFERENCE.txt"
fi

/usr/bin/install -m 0644 "${SILERO_FILE}" "${DESTINATION}/silero_vad.onnx"

echo "SenseVoice installed successfully:"
echo "  ${DESTINATION}"
echo "  (includes silero_vad.onnx for long recordings)"
