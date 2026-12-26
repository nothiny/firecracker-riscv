#!/usr/bin/env bash
# Apply the local port to an immutable upstream baseline. Never reset an existing checkout.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
base=4c4355622379786165d92128ee3c452cc8362fd1
dest="$root/firecracker"
remote="${FC_UPSTREAM:-https://github.com/firecracker-microvm/firecracker.git}"
if [[ -e "$dest" || -L "$dest" ]]; then
  if [[ ! -f "$dest/src/vmm/src/arch/riscv64/mod.rs" || ! -f "$dest/resources/seccomp/riscv64gc-unknown-linux-musl.json" ]]; then
    echo "Existing $dest is missing the RISC-V port or policy. Preserving it. See docs/build.md." >&2
    exit 1
  fi
  echo "Keeping existing Firecracker checkout in $dest"
  exit 0
fi

tmp="$(mktemp -d "$root/.firecracker-setup.XXXXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
git -C "$tmp" init -q
git -C "$tmp" remote add origin "$remote"
git -C "$tmp" fetch --no-tags --depth=1 origin "$base"
git -C "$tmp" switch -q -c riscv64-port "$base"
for patch in "$root"/patches/000*.patch; do
  git -C "$tmp" apply --index "$patch"
done
test -s "$tmp/resources/seccomp/riscv64gc-unknown-linux-musl.json"
# Use the workspace Rust toolchain, not upstream's x86/AArch64 toolchain pin.
mv "$tmp/rust-toolchain.toml" "$tmp/rust-toolchain.toml.upstream"
if [[ -n "${FC_VENDOR_DIR:-}" ]]; then
  vendor="$(cd "$FC_VENDOR_DIR" && pwd)"
  test -f "$vendor/micro_http/.cargo-checksum.json"
  ln -s "$vendor" "$tmp/vendor"
  cat > "$tmp/.cargo/config.toml" <<'TOML'
[source.crates-io]
replace-with = "vendored-sources"
[source."git+https://github.com/firecracker-microvm/micro-http"]
git = "https://github.com/firecracker-microvm/micro-http"
replace-with = "vendored-sources"
[source.vendored-sources]
directory = "vendor"
[net]
offline = true
TOML
fi
mv -T --no-clobber "$tmp" "$dest"
[[ ! -e "$tmp" ]] || { echo "Another checkout appeared at $dest" >&2; exit 1; }
echo "RISC-V port prepared at $dest (upstream $base)"
