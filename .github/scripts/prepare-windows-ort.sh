#!/usr/bin/env bash
set -euo pipefail
trap 'status=$?; printf "[windows-ort-prepare] FAILED (exit %s): %s\\n" "$status" "$BASH_COMMAND" >&2; exit "$status"' ERR

stage() { printf '\n[windows-ort-prepare] %s\n' "$*"; }
to_windows_path() { cygpath -m "$1"; }

ORT_VERSION="${ORT_VERSION:-$(tr -d '\r\n' < .github/ort-runtime-version.txt)}"
ORT_SOURCE="$RUNNER_TEMP/onnxruntime"
MODEL_DIR="$RUNNER_TEMP/jarvis-parakeet"
ORT_CONFIG="$RUNNER_TEMP/jarvis-parakeet-required-operators.config"
PREP_STARTED=$SECONDS

if [[ -d "$ORT_SOURCE/.git" ]] && [[ "$(git -C "$ORT_SOURCE" describe --tags --exact-match 2>/dev/null || true)" == "$ORT_VERSION" ]]; then
  stage "Reuse cached ONNX Runtime source/build tree for $ORT_VERSION"
  echo "reusing cached ONNX Runtime source/build tree for $ORT_VERSION"
else
  stage "Fetch pinned ONNX Runtime source $ORT_VERSION"
  if [[ -e "$ORT_SOURCE" ]]; then rm -rf "$ORT_SOURCE"; fi
  git clone --depth 1 --single-branch --branch "$ORT_VERSION" https://github.com/microsoft/onnxruntime.git "$ORT_SOURCE"
fi
stage "Fetch and verify pinned Parakeet model files"
node .github/scripts/fetch-parakeet-model.mjs "$MODEL_DIR"
stage "Install ONNX Runtime operator-config Python prerequisites"
python -m pip install --disable-pip-version-check --no-warn-script-location -r .github/requirements-ort-config.txt

# ORT's supported generator reads every ONNX graph under this directory, so encoder and decoder kernels are
# included together. This is operator reduction, not --minimal_build; ONNX loading and runtime graph optimization stay on.
python "$ORT_SOURCE/tools/python/create_reduced_build_config.py" "$MODEL_DIR" "$ORT_CONFIG"
test -s "$ORT_CONFIG"

# Runtime graph optimization fuses quantized MatMul nodes into this contrib op;
# it may not occur in the source ONNX graphs used by the config generator.
# No reduced type support is enabled, so both int8 and uint8 CPU registrations
# remain available when this op is included.
python - "$ORT_CONFIG" <<'PY'
import sys
from pathlib import Path

config = Path(sys.argv[1])
lines = config.read_text(encoding="utf-8").splitlines()
required_ops = ("MatMulIntegerToFloat", "DynamicQuantizeMatMul")
for index, line in enumerate(lines):
    fields = line.split(";")
    if len(fields) >= 3 and fields[0] == "com.microsoft" and fields[1] == "1":
        operators = fields[2].split(",")
        missing = [operator for operator in required_ops if operator not in operators]
        if missing:
            fields[2] = ",".join([*operators, *missing])
            lines[index] = ";".join(fields)
        break
else:
    lines.append("com.microsoft;1;" + ",".join(required_ops))

config.write_text("\n".join(lines) + "\n", encoding="utf-8")
if not any(
    len(fields := line.split(";")) >= 3
    and fields[0] == "com.microsoft"
    and fields[1] == "1"
    and all(operator in fields[2].split(",") for operator in required_ops)
    for line in lines
):
    raise SystemExit("required com.microsoft opset 1 Parakeet operators are missing")
PY

ORT_COMMIT=$(git -C "$ORT_SOURCE" rev-parse HEAD)
if [[ -n "${ORT_EXPECTED_COMMIT:-}" ]] && [[ "$ORT_COMMIT" != "$ORT_EXPECTED_COMMIT" ]]; then
  echo "Expected ONNX Runtime commit $ORT_EXPECTED_COMMIT, found $ORT_COMMIT" >&2
  exit 1
fi
CONFIG_HASH=$(sha256sum "$ORT_CONFIG" | awk '{print $1}')
OP_GROUPS=$(awk -F';' '!/^#/ && NF >= 3 { n++ } END { print n + 0 }' "$ORT_CONFIG")
PREP_SECONDS=$((SECONDS - PREP_STARTED))

# Keep Bash paths for later Bash steps and export explicit Windows paths for PowerShell.
echo "ORT_SOURCE=$ORT_SOURCE" >> "$GITHUB_ENV"
echo "ORT_SOURCE_WINDOWS=$(to_windows_path "$ORT_SOURCE")" >> "$GITHUB_ENV"
echo "ORT_CONFIG=$ORT_CONFIG" >> "$GITHUB_ENV"
echo "VOICE_MODEL_DIR=$MODEL_DIR" >> "$GITHUB_ENV"
echo "VOICE_MODEL_DIR_WINDOWS=$(to_windows_path "$MODEL_DIR")" >> "$GITHUB_ENV"
echo "ORT_PREP_SECONDS=$PREP_SECONDS" >> "$GITHUB_ENV"
echo "ort_commit=$ORT_COMMIT" >> "$GITHUB_OUTPUT"
echo "config_hash=$CONFIG_HASH" >> "$GITHUB_OUTPUT"
echo "operator_groups=$OP_GROUPS" >> "$GITHUB_OUTPUT"
echo "prepare_seconds=$PREP_SECONDS" >> "$GITHUB_OUTPUT"
echo "ONNX Runtime $ORT_VERSION ($ORT_COMMIT): generated $OP_GROUPS domain/opset groups from the shipped Parakeet ONNX models"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo '### Parakeet operator configuration'
    echo "- Source models: encoder and decoder from the pinned Jarvis Parakeet manifest."
    echo "- ORT operator domain/opset groups: ${OP_GROUPS}"
    echo "- Config SHA-256: \`${CONFIG_HASH}\`"
    echo "- Preparation elapsed: ${PREP_SECONDS}s"
  } >> "$GITHUB_STEP_SUMMARY"
fi
