#!/usr/bin/env bash
# Build the pinned, Parakeet-operator-reduced ONNX Runtime used by jarvis-voice.
set -euo pipefail
trap 'status=$?; printf "[windows-ort] FAILED (exit %s): %s\\n" "$status" "$BASH_COMMAND" >&2; exit "$status"' ERR

stage() { printf '\n[windows-ort] %s\n' "$*"; }
to_windows_path() { cygpath -m "$1"; }
to_unix_path() { cygpath -u "$1"; }

: "${ORT_SOURCE:?prepare-windows-ort.sh must set ORT_SOURCE}"
: "${ORT_CONFIG:?prepare-windows-ort.sh must set ORT_CONFIG}"
: "${VOICE_MODEL_DIR:?prepare-windows-ort.sh must set VOICE_MODEL_DIR}"

# GitHub Actions supplies Windows paths to Bash on Windows. Normalize them before
# using Bash file operations, then export separate Windows paths for PowerShell.
ORT_SOURCE=$(to_unix_path "$ORT_SOURCE")
ORT_CONFIG=$(to_unix_path "$ORT_CONFIG")
VOICE_MODEL_DIR=$(to_unix_path "$VOICE_MODEL_DIR")
RUNNER_TEMP=$(to_unix_path "$RUNNER_TEMP")
ORT_BUILD_ROOT="$ORT_SOURCE/build"
ARTIFACT_DIR="$RUNNER_TEMP/jarvis-windows-ort-artifact"
BUILD_STARTED=$SECONDS

# Keep build.py and its optional util.parse_config import on the same setup-python interpreter.
stage "Install and verify ONNX Runtime Python prerequisites"
python -m pip install --disable-pip-version-check --no-warn-script-location -r .github/requirements-ort-config.txt
python - "$ORT_SOURCE/tools/python" <<'PY'
import sys
from importlib.metadata import version

sys.path.insert(0, sys.argv[1])
import flatbuffers
from util import parse_config

assert callable(parse_config), "ONNX Runtime util.parse_config is unavailable"
print(f"ONNX Runtime Python prerequisites verified (flatbuffers {version('flatbuffers')}; util.parse_config available)")
PY

stage "Compile ONNX Runtime (AVX=ON, AVX2=OFF, AVX512=OFF, shared=ON)"
python "$ORT_SOURCE/tools/ci_build/build.py" \
  --config Release \
  --build_dir "$ORT_SOURCE/build" \
  --parallel \
  --skip_tests \
  --build_shared_lib \
  --include_ops_by_config "$ORT_CONFIG" \
  --cmake_extra_defines \
    onnxruntime_USE_AVX=ON \
    onnxruntime_USE_AVX2=OFF \
    onnxruntime_USE_AVX512=OFF

stage "Verify reduced CPU contrib registrations keep both Parakeet quantization kernels"
REGISTRATION_OK=false
while IFS= read -r registration_file; do
  if grep -Fq 'kCpuExecutionProvider, kMSDomain, 1, int8_t, MatMulIntegerToFloat' "$registration_file" && \
     grep -Fq 'kCpuExecutionProvider, kMSDomain, 1, uint8_t, MatMulIntegerToFloat' "$registration_file" && \
     grep -Fq 'kCpuExecutionProvider, kMSDomain, 1, float, DynamicQuantizeMatMul' "$registration_file"; then
    echo "Verified int8 and uint8 MatMulIntegerToFloat plus float DynamicQuantizeMatMul CPU registrations in $registration_file"
    REGISTRATION_OK=true
    break
  fi
done < <(find "$ORT_BUILD_ROOT" -type f -name 'cpu_contrib_kernels.cc' -print)
if [[ "$REGISTRATION_OK" != true ]]; then
  echo "Reduced ONNX Runtime CPU contrib registration is missing a Parakeet MatMulIntegerToFloat or DynamicQuantizeMatMul kernel" >&2
  find "$ORT_BUILD_ROOT" -type f -name 'cpu_contrib_kernels.cc' -print >&2 || true
  exit 1
fi

stage "Locate and verify generated Windows shared-library outputs under $ORT_BUILD_ROOT"
ORT_DLL=''
ORT_LIB=''
ORT_CMAKE_CACHE=''
while IFS= read -r candidate; do
  candidate_dir=$(dirname "$candidate")
  candidate_lib="$candidate_dir/onnxruntime.lib"
  candidate_cache="$(dirname "$candidate_dir")/CMakeCache.txt"
  if [[ "$(basename "$candidate_dir")" == Release && -f "$candidate_lib" && -f "$candidate_cache" ]]; then
    ORT_DLL="$candidate"
    ORT_LIB="$candidate_lib"
    ORT_CMAKE_CACHE="$candidate_cache"
    break
  fi
done < <(find "$ORT_BUILD_ROOT" -type d -name _deps -prune -o -type f -iname 'onnxruntime.dll' -print)

if [[ -z "$ORT_DLL" || -z "$ORT_LIB" || -z "$ORT_CMAKE_CACHE" ]]; then
  echo "Missing onnxruntime.dll, matching onnxruntime.lib, or CMakeCache.txt under $ORT_BUILD_ROOT" >&2
  echo "Nearby ONNX Runtime outputs:" >&2
  find "$ORT_BUILD_ROOT" -type d -name _deps -prune -o -type f \( -iname 'onnxruntime.dll' -o -iname 'onnxruntime.lib' -o -name 'CMakeCache.txt' \) -print >&2 || true
  exit 1
fi
for output in "$ORT_DLL" "$ORT_LIB" "$ORT_CMAKE_CACHE"; do
  if [[ ! -f "$output" ]]; then
    printf '[windows-ort] FAILED (exit 1): test -f "%s"\n' "$output" >&2
    exit 1
  fi
  ls -l "$output"
done
ORT_BUILD=$(dirname "$ORT_DLL")
stage "Create verified runtime artifact and manifest"
BUILD_SECONDS=$((SECONDS - BUILD_STARTED))
PREP_SECONDS="${ORT_PREP_SECONDS:-0}"
TOTAL_SECONDS=$((PREP_SECONDS + BUILD_SECONDS))
ORT_VERSION=$(tr -d '\r\n' < .github/ort-runtime-version.txt)
ORT_RUNTIME_TAG="${ORT_RUNTIME_TAG:?resolve-windows-ort-runtime.ps1 must set ORT_RUNTIME_TAG}"
DLL_HASH=$(sha256sum "$ORT_DLL" | awk '{print $1}')
LIB_HASH=$(sha256sum "$ORT_LIB" | awk '{print $1}')
CONFIG_HASH=$(sha256sum "$ORT_CONFIG" | awk '{print $1}')
ORT_COMMIT=$(git -C "$ORT_SOURCE" rev-parse HEAD)
if [[ -n "${ORT_EXPECTED_COMMIT:-}" ]] && [[ "$ORT_COMMIT" != "$ORT_EXPECTED_COMMIT" ]]; then
  echo "Expected ONNX Runtime commit $ORT_EXPECTED_COMMIT, found $ORT_COMMIT" >&2
  exit 1
fi
ENCODER_HASH=$(sha256sum "$VOICE_MODEL_DIR/encoder-model.int8.onnx" | awk '{print $1}')
DECODER_HASH=$(sha256sum "$VOICE_MODEL_DIR/decoder_joint-model.int8.onnx" | awk '{print $1}')

mkdir -p "$ARTIFACT_DIR"
cp "$ORT_DLL" "$ARTIFACT_DIR/onnxruntime.dll"
cp "$ORT_LIB" "$ARTIFACT_DIR/onnxruntime.lib"
cp "$ORT_CONFIG" "$ARTIFACT_DIR/required_operators.config"
{
  echo "runtime_tag=$ORT_RUNTIME_TAG"
  echo "onnxruntime_version=$ORT_VERSION"
  echo "onnxruntime_commit=$ORT_COMMIT"
  echo "runtime_input_hash=${ORT_RUNTIME_INPUT_HASH:-unknown}"
  echo "toolchain_id=${ORT_TOOLCHAIN_ID:-unknown}"
  echo "operator_config_sha256=$CONFIG_HASH"
  echo "encoder_model_sha256=$ENCODER_HASH"
  echo "decoder_model_sha256=$DECODER_HASH"
  echo "onnxruntime_dll_sha256=$DLL_HASH"
  echo "onnxruntime_lib_sha256=$LIB_HASH"
  echo "cmake_generator=Visual Studio 17 2022"
  echo "onnxruntime_USE_AVX=ON"
  echo "onnxruntime_USE_AVX2=OFF"
  echo "onnxruntime_USE_AVX512=OFF"
  echo "onnxruntime_BUILD_SHARED_LIB=ON"
  echo "build_cache_state=${ORT_BUILD_CACHE_STATE:-miss}"
  echo "prepare_seconds=$PREP_SECONDS"
  echo "build_seconds=$BUILD_SECONDS"
  echo "prepare_and_build_seconds=$TOTAL_SECONDS"
} > "$ARTIFACT_DIR/build-manifest.txt"

echo "ORT_STRATEGY=system" >> "$GITHUB_ENV"
echo "ORT_LIB_LOCATION=$(to_windows_path "$ORT_BUILD")" >> "$GITHUB_ENV"
echo "ORT_PREFER_DYNAMIC_LINK=1" >> "$GITHUB_ENV"
echo "JARVIS_ORT_DLL=$(to_windows_path "$ORT_DLL")" >> "$GITHUB_ENV"
echo "ORT_DLL_WINDOWS=$(to_windows_path "$ORT_DLL")" >> "$GITHUB_ENV"
echo "ORT_LIB_WINDOWS=$(to_windows_path "$ORT_LIB")" >> "$GITHUB_ENV"
echo "ORT_CMAKE_CACHE_WINDOWS=$(to_windows_path "$ORT_CMAKE_CACHE")" >> "$GITHUB_ENV"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo '### Windows ONNX Runtime'
    echo "- ORT commit: \`$ORT_COMMIT\`"
    echo "- Required operator config SHA-256: \`$CONFIG_HASH\`"
    echo "- Build cache state: \`${ORT_BUILD_CACHE_STATE:-miss}\`"
    echo "- Preparation elapsed (model verification, config generation and any source fetch): ${PREP_SECONDS}s"
    echo "- ORT build elapsed: ${BUILD_SECONDS}s"
    echo "- Preparation + build elapsed: ${TOTAL_SECONDS}s"
    echo '- Smoke test loads and runs both pinned Parakeet ONNX models before this DLL is uploaded for Release.'
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "Built AVX-only ONNX Runtime in ${BUILD_SECONDS}s (preparation ${PREP_SECONDS}s, total ${TOTAL_SECONDS}s, cache state: ${ORT_BUILD_CACHE_STATE:-miss})"
