# Repository Guidelines

## Project Structure

- `env/` builds the QEMU RISC-V host. Its Rust utility in `env/kvm-check/` verifies KVM and AIA support.
- `guest/` builds the Linux guest kernel and BusyBox filesystems. Keep generated files in `env/images/` and `guest/images/` out of Git.
- `minivmm/src/` contains the standalone Rust VMM, including KVM, memory, device tree, and UART modules.
- `patches/` holds the reproducible patch series (`0001-riscv64-port.patch`, `0002-safety-and-tests.patch`) applied on top of upstream Firecracker commit `4c4355622379786165d92128ee3c452cc8362fd1`. Keep `patches/` synchronized whenever modifying `firecracker/`.
- `firecracker/` holds the separately maintained RISC-V port working tree (Git-ignored by the outer repository). Prepared via `scripts/prepare-firecracker.sh`.
- `scripts/` handles dependency setup, builds, and interactive VM launches. `tests/` contains acceptance, Rust, seccomp, fault-injection, soak, and benchmark suites. `docs/` explains the architecture, build steps, seccomp policy, kernel/ACPI fixes, and benchmark results.

## Build and Run

Run commands from the repository root in Bash, without sudo. See `docs/build.md` for full prerequisites.

```bash
./scripts/prepare-deps.sh --check
./scripts/build-all.sh
```

`scripts/build-all.sh` invokes `prepare-deps.sh` and `prepare-firecracker.sh`, builds missing tools/images serially (`JOBS=16` default), and cross-compiles all Rust binaries. Use `FORCE=1 ./scripts/build-all.sh` after changing image recipes. Run `./scripts/run-demo.sh` for a disposable interactive RISC-V host with `/work` pre-staged.

## Coding Style

Use four spaces for Rust 2021 and Python, and two for shell scripts. Use `snake_case` for functions, `UpperCamelCase` for Rust types, and uppercase names for constants. Check Rust formatting and lints via `./tests/test-rust.sh` (`cargo fmt --check`, `cargo clippy -- -D warnings`). Use Bash for host wrappers and BusyBox-compatible `/bin/sh` for scripts running inside QEMU.

## Testing

Test wrappers source `tests/common.sh` and rebuild the target binary automatically unless `FC_USE_PREBUILT=1` is set. Pair each `tests/test-phaseN.sh` wrapper with `tests/phaseN-autorun.sh`. The Python harness `tests/run_in_host.py` stages files under `/work` and writes logs to `FC_LOG_DIR` (defaults to `tests/`).

- `./tests/run-all.sh` runs phases 1–7 and stops at the first failure.
- `./tests/test-rust.sh` runs fmt, clippy, local unit tests, and 67 RISC-V KVM VMM unit/integration tests.
- `./tests/seccomp/test-default.sh` verifies embedded BPF policies and `SIGSYS` enforcement across all 4 thread types.
- `./tests/test-failures.sh` runs 5 fault-injection cases to verify acceptance checks do not false-pass.
- `SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh` runs repeated active-I/O boot/snapshot/restore stability cycles.
- `./tests/bench-riscv.sh` runs the unified benchmark suite and writes `tests/bench-summary.json`.

## Commits and Pull Requests

Follow the Git history’s `Phase N: <summary>` format (for example `Phase 9: Harden RISC-V seccomp, snapshot safety, and test suite`). Whenever changing `firecracker/`, commit in `firecracker/` and regenerate `patches/0002-safety-and-tests.patch` so fresh checkouts stay zero-drift.
