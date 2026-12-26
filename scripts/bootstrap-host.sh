#!/usr/bin/env bash
# Check or install host OS prerequisites, Rust toolchain, and uv for Firecracker on RISC-V.
# Supports x86_64 Linux (QEMU nested KVM lab) and native riscv64 Linux hosts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../env.sh
source "$ROOT/env.sh"

MODE="check"
case "${1:-}" in
  ""|--check) MODE="check" ;;
  --install) MODE="install" ;;
  --print-commands) MODE="print" ;;
  -h|--help)
    cat <<'USAGE'
Usage: scripts/bootstrap-host.sh [--check | --install | --print-commands]

  --check           Inspect host prerequisites and print missing items (default)
  --print-commands  Print copy-paste install commands for the current distro
  --install         Install missing OS packages (via sudo/root if available),
                    uv (on x86_64), and Rust toolchain + riscv64 target
USAGE
    exit 0
    ;;
  *)
    echo "Usage: $0 [--check | --install | --print-commands]" >&2
    exit 2
    ;;
esac

OS="$(uname -s)"
ARCH="$(uname -m)"

if [[ "$OS" != "Linux" ]]; then
  cat >&2 <<MSG
Host OS is $OS ($ARCH). Native builds require Linux (x86_64 or riscv64).
To develop from macOS or Windows, use the included x86_64 Linux container:
  docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
  docker run --rm -it --platform linux/amd64 -v "\$PWD:/workspace" fc-riscv-dev
MSG
  exit 1
fi

if [[ "$ARCH" != "x86_64" && "$ARCH" != "riscv64" ]]; then
  cat >&2 <<MSG
Host architecture is Linux $ARCH.
Direct scripts support Linux x86_64 (QEMU TCG nested KVM) and native Linux riscv64.
On ARM64 Linux (e.g. Apple Silicon Linux VM), use the included x86_64 container:
  docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
  docker run --rm -it --platform linux/amd64 -v "\$PWD:/workspace" fc-riscv-dev
MSG
  exit 1
fi

DISTRO="unknown"
if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) DISTRO="debian" ;;
    *fedora*|*rhel*|*centos*|*rocky*|*almalinux*) DISTRO="fedora" ;;
    *arch*|*manjaro*) DISTRO="arch" ;;
  esac
fi

os_install_cmd() {
  if [[ "$ARCH" == "x86_64" ]]; then
    case "$DISTRO" in
      debian)
        echo "sudo apt-get update && sudo apt-get install -y git curl build-essential m4 pkg-config flex bc perl file python3 tar xz-utils bzip2 gzip cpio e2fsprogs libglib2.0-dev zlib1g-dev libssl-dev libclang-dev"
        ;;
      fedora)
        echo "sudo dnf install -y git curl gcc gcc-c++ make m4 pkgconf-pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio e2fsprogs glib2-devel zlib-devel openssl-devel clang-devel"
        ;;
      arch)
        echo "sudo pacman -S --needed git curl base-devel m4 pkgconf flex bc perl file python tar xz bzip2 gzip cpio e2fsprogs glib2 zlib openssl clang"
        ;;
      *)
        echo "# Install: git curl gcc g++ make m4 pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio e2fsprogs + dev headers for glib-2.0, zlib, openssl, libclang"
        ;;
    esac
  else
    case "$DISTRO" in
      debian)
        echo "sudo apt-get update && sudo apt-get install -y git curl build-essential m4 pkg-config flex bc perl file python3 tar xz-utils bzip2 gzip cpio e2fsprogs cmake gperf libclang-dev musl-tools"
        ;;
      fedora)
        echo "sudo dnf install -y git curl gcc gcc-c++ make m4 pkgconf-pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio e2fsprogs cmake gperf clang-devel"
        ;;
      arch)
        echo "sudo pacman -S --needed git curl base-devel m4 pkgconf flex bc perl file python tar xz bzip2 gzip cpio e2fsprogs cmake gperf clang"
        ;;
      *)
        echo "# Install: git curl gcc g++ make m4 pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio e2fsprogs cmake gperf libclang (+ optional musl-tools)"
        ;;
    esac
  fi
}

if [[ "$MODE" == "print" ]]; then
  echo "=== Detected platform: Linux $ARCH (distro family: $DISTRO) ==="
  echo "# 1. OS packages:"
  os_install_cmd
  if [[ "$ARCH" == "x86_64" ]]; then
    echo "# 2. uv (non-root Python env manager for QEMU meson/ninja):"
    echo "curl -LsSf https://astral.sh/uv/install.sh | sh"
  fi
  echo "# 3. Rust toolchain (non-root):"
  echo "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
  echo "rustup target add ${FC_RUST_TARGET}"
  echo "rustup component add rustfmt clippy"
  exit 0
fi

missing_os=0
missing_uv=0
missing_rust=0
missing_target=0

check_all() {
  missing_os=0
  missing_uv=0
  missing_rust=0
  missing_target=0

  local cmds=(bash git curl gcc g++ make m4 pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio sha256sum)
  if [[ "$ARCH" == "riscv64" ]]; then
    cmds+=(cmake)
  fi
  for cmd in "${cmds[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "Missing command: $cmd"
      missing_os=1
    fi
  done
  if ! fc_rv_mke2fs >/dev/null 2>&1; then
    echo "Missing command: mke2fs (install e2fsprogs)"
    missing_os=1
  fi
  if [[ "$ARCH" == "x86_64" ]]; then
    if ! pkg-config --exists glib-2.0 zlib openssl; then
      echo "Missing dev headers: glib-2.0, zlib, and/or openssl"
      missing_os=1
    fi
  fi
  if [[ -z "${LIBCLANG_PATH:-}" ]] &&
     ! compgen -G "/usr/lib/*/libclang-[0-9]*.so*" >/dev/null 2>&1 &&
     ! compgen -G "/usr/lib*/libclang.so*" >/dev/null 2>&1 &&
     ! compgen -G "/usr/lib/*/libclang.so*" >/dev/null 2>&1 &&
     ! compgen -G "/usr/lib/llvm-*/lib/libclang*.so*" >/dev/null 2>&1; then
    echo "Missing library: libclang (for bindgen, or set LIBCLANG_PATH)"
    missing_os=1
  fi
  if [[ "$ARCH" == "x86_64" ]] && [[ ! -x "$FC_RV_PYVENV/bin/meson" || ! -x "$FC_RV_PYVENV/bin/ninja" ]] && ! command -v uv >/dev/null 2>&1; then
    echo "Missing user tool: uv"
    missing_uv=1
  fi
  if ! command -v cargo >/dev/null 2>&1 || ! command -v rustc >/dev/null 2>&1; then
    echo "Missing user tool: cargo / rustc"
    missing_rust=1
  else
    local libdir
    if ! libdir=$(rustc --print target-libdir --target "$FC_RUST_TARGET" 2>/dev/null) ||
       ! compgen -G "$libdir/libstd-*.rlib" >/dev/null 2>&1; then
      echo "Missing Rust target stdlib: $FC_RUST_TARGET"
      missing_target=1
    fi
  fi
  if [[ "$ARCH" == "riscv64" && ! -e /dev/kvm ]]; then
    echo "Note: /dev/kvm is not present on this RISC-V host (builds work, but running VMs requires KVM)."
  fi
}

echo "=== Host Bootstrap Check (Linux $ARCH, distro=$DISTRO, target=$FC_RUST_TARGET) ==="
check_all

if [[ "$MODE" == "check" ]]; then
  if (( missing_os || missing_uv || missing_rust || missing_target )); then
    echo ""
    echo "To install missing prerequisites, run:"
    if (( missing_os )); then
      echo "  $(os_install_cmd)"
    fi
    if (( missing_uv )); then
      echo "  curl -LsSf https://astral.sh/uv/install.sh | sh"
    fi
    if (( missing_rust )); then
      echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y"
    fi
    if (( missing_rust || missing_target )); then
      echo "  rustup target add $FC_RUST_TARGET"
    fi
    echo "Or run: ./scripts/bootstrap-host.sh --install"
    exit 1
  fi
  echo "OK: All host prerequisites for Linux $ARCH ($FC_RUST_TARGET) are satisfied."
  exit 0
fi

# --install mode
if (( missing_os )); then
  cmd="$(os_install_cmd)"
  if [[ "$DISTRO" == "unknown" ]]; then
    echo "Unsupported distro for automatic OS package install. Please install manually:" >&2
    echo "  $cmd" >&2
    exit 1
  fi
  if [[ "$(id -u)" == 0 ]]; then
    bash -c "${cmd//sudo /}"
  elif command -v sudo >/dev/null 2>&1; then
    bash -c "$cmd"
  else
    echo "sudo is not available to install OS packages. Ask an admin to run:" >&2
    echo "  ${cmd//sudo /}" >&2
    exit 1
  fi
fi

if (( missing_uv )); then
  curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="$HOME/.local/bin:$PATH"
fi

if (( missing_rust )); then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
  export PATH="$HOME/.cargo/bin:$PATH"
  missing_target=1
fi

if (( missing_target )); then
  if command -v rustup >/dev/null 2>&1; then
    rustup target add "$FC_RUST_TARGET"
    rustup component add rustfmt clippy || true
  else
    echo "rustup not found; please install Rust target $FC_RUST_TARGET manually." >&2
    exit 1
  fi
fi

# Re-source env.sh in case musl-gcc / libclang / cargo were just installed
# shellcheck source=../env.sh
source "$ROOT/env.sh"
echo "=== Re-checking host prerequisites ==="
check_all
if (( missing_os || missing_uv || missing_rust || missing_target )); then
  echo "Some prerequisites are still missing. See messages above." >&2
  exit 1
fi
echo "OK: Host bootstrap complete. Next step: ./scripts/build-all.sh"
