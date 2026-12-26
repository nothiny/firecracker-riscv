#!/usr/bin/env bash
# Shared by the phase and benchmark wrappers.
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! "$root" -ef "${FC_RV_ROOT:-$root}" ]]; then
  echo "FC_RV_ROOT refers to another checkout. Unset it before running tests." >&2
  exit 2
fi
source "$root/env.sh"
FC_LOG_DIR="${FC_LOG_DIR:-$root/tests}"
mkdir -p "$FC_LOG_DIR"

# Cargo checks timestamps and dependency changes. A soak run builds once at entry.
test_binary() {
  local crate="$1" name="${1##*/}" target=riscv64gc-unknown-linux-musl
  BIN="$root/$crate/target/$target/release/$name"
  if [[ "${FC_USE_PREBUILT:-0}" != 1 ]]; then
    (cd "$root/$crate" && cargo build --quiet --locked --release --target-dir target \
      --target "$target" -p "$name" -j "${JOBS:-16}")
  fi
  [[ -x "$BIN" ]] || { echo "Missing executable: $BIN" >&2; return 2; }
}
