#!/usr/bin/env bash
set -euo pipefail

# 실제 Installer의 Homebrew 선택 함수를 JavaScriptCore에서 확인합니다.
# SDK 설치 경로로 설치를 차단하지 않습니다.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DISTRIBUTION="${1:-$ROOT/Installer/Distribution.xml}"

if [[ ! -s "$DISTRIBUTION" ]]; then
  echo "[verify-distribution-script] ERROR: distribution file is missing: $DISTRIBUTION" >&2
  exit 1
fi

WORK="$(mktemp -d /tmp/negaflow-distribution-script.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

SCRIPT_JS="$WORK/distribution.js"
awk '/<script>/{flag=1; next} /<\/script>/{flag=0} flag' "$DISTRIBUTION" \
  | sed -e 's/&amp;/\&/g' -e 's/&lt;/</g' -e 's/&gt;/>/g' >"$SCRIPT_JS"

if [[ ! -s "$SCRIPT_JS" ]]; then
  echo "[verify-distribution-script] ERROR: distribution script block is empty." >&2
  exit 1
fi

# 이름, CPU, 존재하는 경로들, Homebrew 구성요소 선택 여부.
run_case() {
  local name="$1"
  local architecture="$2"
  local files="$3"
  local expected_result="$4"

  local harness="$WORK/case.js"
  {
    printf 'var STUB_ARCH = %s;\n' "$architecture"
    printf 'var STUB_FILES = [%s];\n' "$files"
    cat <<'PRELUDE'
var system = {
    files: {
        fileExistsAtPath: function (path) {
            return STUB_FILES.indexOf(path) !== -1;
        }
    },
    sysctl: function () { return STUB_ARCH; }
};
PRELUDE
    cat "$SCRIPT_JS"
    # 결과는 한 줄로 낸다. 파서를 붙이면 러너에 무엇이 깔려 있는지에 검증이 매인다.
    cat <<'EPILOGUE'
String(homebrew_required());
EPILOGUE
  } >"$harness"

  local output
  if ! output="$(osascript -l JavaScript "$harness" 2>&1)"; then
    echo "[verify-distribution-script] ERROR: $name: script raised an error:" >&2
    echo "$output" >&2
    exit 1
  fi

  local actual_result="$output"
  if [[ "$actual_result" != "$expected_result" ]]; then
    echo "[verify-distribution-script] ERROR: $name: expected $expected_result, got '$actual_result'" >&2
    echo "$output" >&2
    exit 1
  fi

  echo "[verify-distribution-script] ok: $name"
}

run_case "Apple Silicon without Homebrew or developer tools" '"1"' "" true
run_case "Apple Silicon with Homebrew and no SDK path" '"1"' '"/opt/homebrew/bin/brew"' false
run_case "Intel without Homebrew" '"0"' "" true
run_case "Intel with Homebrew and no SDK path" '"0"' '"/usr/local/bin/brew"' false
run_case "Apple Silicon with only Intel Homebrew" '"1"' '"/usr/local/bin/brew"' true

echo "[verify-distribution-script] valid: $DISTRIBUTION"
