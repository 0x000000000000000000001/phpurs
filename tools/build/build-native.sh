#!/usr/bin/env bash
# Autonomous Rust native build for phpurs = mu + pbo + phpurs.
# ZERO Node.js, ZERO external purs, ZERO spago CLI.
# Requires only purust (native binary) and cargo/rustc.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HTDOCS="$(cd "$ROOT/../.." && pwd)"
PURUST_BIN="${PURUST_BIN:-$HTDOCS/purust/purust/bin/purust}"
if [[ -z "${PHPURS_PBO_DIR:-}" && -d "$HTDOCS/purescript-backend-optimizer-phpurs" ]]; then
  PBO_DIR="$HTDOCS/purescript-backend-optimizer-phpurs"
else
  PBO_DIR="${PHPURS_PBO_DIR:-$HTDOCS/purescript-backend-optimizer}"
fi
if [[ -z "${PHPURS_MU_DIR:-}" && -d "$HTDOCS/mu-phpurs" ]]; then
  MU_DIR="$HTDOCS/mu-phpurs"
else
  MU_DIR="${PHPURS_MU_DIR:-$HTDOCS/mu}"
fi
PURLOG_GIT="https://github.com/0x000000000000000000001/purlog.git"
PURLOG_REF="ab8023cc7a832726b90942d65002c73085f0842d"
PURLOG_DIR="${PHPURS_PURLOG_DIR:-}"
LIB_ROOT="${PURUST_LIBRARY_ROOT:-$HTDOCS/purust}"
SPAGO_CACHE="${PHPURS_SPAGO_CACHE:-$ROOT/.spago}"
WORK="${PHPURS_NATIVE_WORK:-/tmp/phpurs-rust-native-build}"
OUT_BIN="${PHPURS_NATIVE_OUTPUT:-$ROOT/bin/phpurs-native}"
LTO_MODE="${PHPURS_NATIVE_LTO:-thin}"
TARGET="${PHPURS_NATIVE_TARGET:-}"
PROFILE_FLAG=""
KEEP_WORKSPACE=0
RUST_ONLY=0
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
    --rust-only) RUST_ONLY=1; KEEP_WORKSPACE=1; shift ;;
    --target)
      [[ $# -ge 2 ]] || { echo "Error: --target requires a value (platform name or Rust target triple)" >&2; exit 1; }
      TARGET="$2"; shift 2 ;;
    --output)
      [[ $# -ge 2 ]] || { echo "Error: --output requires a path" >&2; exit 1; }
      OUT_BIN="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: build-native.sh [--dev] [--keep-workspace] [--rust-only] [--target <platform|triple>] [--output <path>]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

# Accept release platform names (linux-amd64, linux-arm64, darwin-arm64) as well
# as explicit Rust triples. Omit cargo --target when building natively on the host.
case "$TARGET" in
  "") ;;
  linux-amd64)
    if [[ "$(uname -s)" == "Linux" && ("$(uname -m)" == "x86_64" || "$(uname -m)" == "amd64") ]]; then
      TARGET=""
    else
      TARGET="x86_64-unknown-linux-gnu"
    fi
    ;;
  linux-arm64)
    if [[ "$(uname -s)" == "Linux" && ("$(uname -m)" == "aarch64" || "$(uname -m)" == "arm64") ]]; then
      TARGET=""
    else
      TARGET="aarch64-unknown-linux-gnu"
    fi
    ;;
  darwin-arm64)
    if [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]]; then
      TARGET=""
    else
      TARGET="aarch64-apple-darwin"
    fi
    ;;
esac

if [[ ! -x "$PURUST_BIN" ]]; then
  echo "Error: purust executable not found: $PURUST_BIN" >&2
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
cp "$ROOT/Cargo.toml" "$WORK/Cargo.toml"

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
  for d in "$LIB_ROOT"/purust-*; do
    if [[ -d "$d" && -f "$d/spago.yaml" ]]; then
      base="$(basename "$d")"
      pkg="${base#purust-}"
      echo "    $pkg:"
      echo "      path: \"$d\""
    fi
  done
} > "$WORK/spago.yaml"

echo "=== Building phpurs-native (mu + pbo + phpurs -> Rust) ==="
flags=(--rust-only --output "$WORK/output" --main Main)
if [[ -n "$PROFILE_FLAG" ]]; then
  flags=("$PROFILE_FLAG" "${flags[@]}")
fi

(
  cd "$WORK"
  "$PURUST_BIN" "${flags[@]}"
)

cf_count="$(find "$WORK/output" -name 'corefn.json' | wc -l | tr -d ' ')"
if [[ "$cf_count" -ne 0 ]]; then
  echo "FAIL: expected 0 corefn.json files in pure in-memory build (found $cf_count)" >&2
  exit 1
fi

if [[ "$RUST_ONLY" == "1" ]]; then
  echo "=== Emitted Rust workspace at $WORK/output/purust_output ==="
  exit 0
fi

mkdir -p "$(dirname "$OUT_BIN")"
OUT_BIN="$(cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"
tmp_bin="$(mktemp "$(dirname "$OUT_BIN")/.phpurs-native.XXXXXX")"

CARGO_ARGS=(build --manifest-path "$WORK/output/purust_output/Cargo.toml" --bin purust_output)
BUILT_SUBDIR="release"
if [[ -n "$PROFILE_FLAG" ]]; then
  BUILT_SUBDIR="debug"
else
  CARGO_ARGS+=(--release)
fi
if [[ -n "$TARGET" ]]; then
  CARGO_ARGS+=(--target "$TARGET")
  BUILT_BIN="$WORK/output/purust_output/target/$TARGET/$BUILT_SUBDIR/purust_output"
else
  BUILT_BIN="$WORK/output/purust_output/target/$BUILT_SUBDIR/purust_output"
fi

CARGO_PROFILE_RELEASE_LTO="$LTO_MODE" cargo "${CARGO_ARGS[@]}"
cp "$BUILT_BIN" "$tmp_bin"
if [[ -z "$PROFILE_FLAG" ]] && command -v strip >/dev/null 2>&1; then
  strip "$tmp_bin" || true
fi
chmod 0755 "$tmp_bin"
mv -f "$tmp_bin" "$OUT_BIN"
tmp_bin=""
echo "=== Built $OUT_BIN ($(du -h "$OUT_BIN" | awk '{print $1}')) ==="
