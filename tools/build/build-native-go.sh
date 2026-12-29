#!/usr/bin/env bash
# Autonomous Go native build for phpurs = mu + pbo + phpurs.
# ZERO Node.js, ZERO external purs, ZERO spago CLI.
# Requires only gopurs (native binary) and Go.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HTDOCS="$(cd "$ROOT/../.." && pwd)"
GOPURS_BIN="${GOPURS_BIN:-$HTDOCS/gopurs/gopurs/bin/gopurs}"
PBO_DIR="${PHPURS_PBO_DIR:-$HTDOCS/purescript-backend-optimizer}"
MU_DIR="${PHPURS_MU_DIR:-$HTDOCS/mu}"
PURLOG_GIT="https://github.com/0x000000000000000000001/purlog.git"
PURLOG_REF="ab8023cc7a832726b90942d65002c73085f0842d"
PURLOG_DIR="${PHPURS_PURLOG_DIR:-}"
LIB_ROOT="${GOPURS_LIBRARY_ROOT:-$HTDOCS/gopurs}"
SPAGO_CACHE="${PHPURS_SPAGO_CACHE:-$ROOT/.spago}"
WORK="${PHPURS_NATIVE_WORK:-/tmp/phpurs-native-build}"
OUT_BIN="${PHPURS_NATIVE_OUTPUT:-$ROOT/bin/phpurs-native}"
TARGET="${PHPURS_NATIVE_TARGET:-}"
PROFILE_FLAG=""
KEEP_WORKSPACE=0
tmp_bin=""
work_created=0

cleanup() {
  if [[ -n "$tmp_bin" ]]; then
    rm -f "$tmp_bin"
  fi
  if [[ "$work_created" == "1" && "$KEEP_WORKSPACE" != "1" ]]; then
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev) PROFILE_FLAG="--dev"; shift ;;
    --keep-workspace) KEEP_WORKSPACE=1; shift ;;
    --target)
      [[ $# -ge 2 ]] || { echo "Error: --target requires a value (e.g. linux-amd64)" >&2; exit 1; }
      TARGET="$2"; shift 2 ;;
    --output)
      [[ $# -ge 2 ]] || { echo "Error: --output requires a path" >&2; exit 1; }
      OUT_BIN="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: build-native.sh [--dev] [--keep-workspace] [--target <os>-<arch>] [--output <path>]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ ! -x "$GOPURS_BIN" ]]; then
  echo "Error: gopurs executable not found: $GOPURS_BIN" >&2
  exit 1
fi

registry="$(awk '/^[[:space:]]*registry:[[:space:]]*/ { print $2; exit }' "$ROOT/spago.yaml")"
if [[ -z "$registry" ]]; then
  echo "Error: could not read workspace.packageSet.registry from $ROOT/spago.yaml" >&2
  exit 1
fi

rm -rf "$WORK"
work_created=1
mkdir -p "$WORK/output"
ln -s "$ROOT/src" "$WORK/src"
ln -s "$SPAGO_CACHE" "$WORK/.spago"
cp "$ROOT/spago.lock" "$WORK/spago.lock"

{
  awk '
    /^package:/ { in_pkg = 1 }
    /^workspace:/ { in_pkg = 0 }
    in_pkg {
      if (/^  test:/) { skip_test = 1; next }
      if (/^  [^ ]/) { skip_test = 0 }
      if (!skip_test) print
    }
  ' "$ROOT/spago.yaml"
  echo "workspace:"
  echo "  packageSet:"
  echo "    registry: $registry"
  echo "  extraPackages:"
  echo "    backend-optimizer:"
  echo "      path: \"$PBO_DIR\""
  echo "    mu:"
  echo "      path: \"$MU_DIR\""
  echo "    purlog:"
  if [[ -n "$PURLOG_DIR" ]]; then
    echo "      path: \"$PURLOG_DIR\""
  else
    echo "      git: \"$PURLOG_GIT\""
    echo "      ref: \"$PURLOG_REF\""
  fi
  for d in "$LIB_ROOT"/gopurs-*; do
    if [[ -d "$d" && -f "$d/spago.yaml" ]]; then
      base="$(basename "$d")"
      pkg="${base#gopurs-}"
      echo "    $pkg:"
      echo "      path: \"$d\""
    fi
  done
} > "$WORK/spago.yaml"

cat > "$WORK/output/go.mod" <<'GOMOD'
module gopurs/output

go 1.24.0

require github.com/dlclark/regexp2 v1.11.5
GOMOD
if [[ -f "$LIB_ROOT/gopurs-strings/go.sum" ]]; then
  cp "$LIB_ROOT/gopurs-strings/go.sum" "$WORK/output/go.sum"
else
  cat > "$WORK/output/go.sum" <<'GOSUM'
github.com/dlclark/regexp2 v1.11.5 h1:Q/sSnsKerHeCkc/jSTNq1oCm7KiVgUMZRDUoRu0JQZQ=
github.com/dlclark/regexp2 v1.11.5/go.mod h1:DHkYz0B9wPfa6wondMfaivmHpzrQ3v9q8cnmRbL6yW8=
GOSUM
fi

echo "=== Building phpurs-native (mu + pbo + phpurs -> Go) ==="
flags=(--spago --main Main)
if [[ -n "$PROFILE_FLAG" ]]; then
  flags=("$PROFILE_FLAG" "${flags[@]}")
fi

(
  cd "$WORK"
  GOPURS_DAEMON=0 \
  GOPURS_GO_PACKAGES=1 \
  GOPURS_GO_PACKAGE_OVERLAY=1 \
  GOPURS_BUILD_MANIFEST=1 \
  "$GOPURS_BIN" "${flags[@]}"
)

cf_count="$(find "$WORK/output" -name 'corefn.json' | wc -l | tr -d ' ')"
if [[ "$cf_count" -ne 0 ]]; then
  echo "FAIL: expected 0 corefn.json files in pure in-memory build (found $cf_count)" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT_BIN")"
OUT_BIN="$(cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"
tmp_bin="$(mktemp "$(dirname "$OUT_BIN")/.phpurs-native.XXXXXX")"
build_env=(CGO_ENABLED=0 GOWORK=off GOPROXY="${PHPURS_GOPROXY:-off}" GOTOOLCHAIN=local)
if [[ -n "$TARGET" ]]; then
  target_os="${TARGET%-*}"
  target_arch="${TARGET#*-}"
  case "$TARGET" in
    linux-amd64|linux-arm64|darwin-arm64|darwin-amd64)
      build_env+=(GOOS="$target_os" GOARCH="$target_arch")
      ;;
    *)
      echo "Error: unsupported --target '$TARGET' (expected linux-amd64, linux-arm64, darwin-arm64, darwin-amd64)" >&2
      exit 1
      ;;
  esac
fi
(
  cd "$WORK/output"
  env "${build_env[@]}" go build -trimpath -ldflags="-s -w" -o "$tmp_bin" ./main
)
chmod 0755 "$tmp_bin"
mv -f "$tmp_bin" "$OUT_BIN"
tmp_bin=""
echo "=== Built $OUT_BIN ($(du -h "$OUT_BIN" | awk '{print $1}')) ==="
