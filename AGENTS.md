# Repository Guidelines

## Project Structure

- `firecracker/` contains the in-tree RISC-V port of AWS Firecracker (branched from upstream commit `4c4355622379786165d92128ee3c452cc8362fd1`), tracked directly in this Monorepo. Keep `firecracker/target/`, `firecracker/vendor/`, and `firecracker/build/` out of Git.
- `env/` builds the QEMU RISC-V host. Its Rust utility in `env/kvm-check/` verifies KVM and AIA support.
- `guest/` builds the Linux guest kernel and BusyBox filesystems. Keep generated files in `env/images/` and `guest/images/` out of Git.
- `minivmm/src/` contains the standalone Rust VMM, including KVM, memory, device tree, and UART modules.
- `docker/` contains a reproducible `linux/amd64` Ubuntu 24.04 development container definition.
- `scripts/` handles host bootstrap (`bootstrap-host.sh`), dependency preparation (`prepare-deps.sh`), Firecracker/vendor wiring (`prepare-firecracker.sh`), builds (`build-all.sh`), and VM launches (`launch-microvm.sh`, `run-demo.sh`).
- `tests/` contains acceptance, Rust, seccomp, fault-injection, soak, and benchmark suites. `docs/` explains the architecture, multi-platform build steps, seccomp policy, kernel/ACPI fixes, and benchmark results.

## Build and Run

Run commands from the repository root in Bash, without sudo (unless using `bootstrap-host.sh --install` for OS packages). See `docs/build.md` for full prerequisites.

```bash
./scripts/bootstrap-host.sh --check
./scripts/prepare-deps.sh --check
./scripts/build-all.sh
```

`scripts/build-all.sh` invokes `prepare-deps.sh` and `prepare-firecracker.sh`, builds missing tools/images serially (`JOBS=16` default), and builds all Rust binaries (skipping QEMU/Host steps automatically on native `riscv64` Linux). Use `./scripts/build-all.sh --vmm-only` for fast Rust-only iteration, or `FORCE=1 ./scripts/build-all.sh` after changing image recipes.

For offline/air-gapped builds, place Cargo crates under `firecracker/vendor/` or set `FC_VENDOR_DIR`; `scripts/prepare-firecracker.sh` generates a gitignored root `.cargo/config.toml` so `firecracker/.cargo/config.toml` remains clean and online-ready in Git.

## Coding Style

Use four spaces for Rust 2021 and Python, and two for shell scripts. Use `snake_case` for functions, `UpperCamelCase` for Rust types, and uppercase names for constants. Check Rust formatting and lints via `./tests/test-rust.sh` (`cargo fmt --check`, `cargo clippy -- -D warnings`). Use Bash for host wrappers and BusyBox-compatible `/bin/sh` for scripts running inside QEMU (`scripts/launch-microvm.sh`, `tests/*-autorun.sh`).

## Testing

Test wrappers source `tests/common.sh` and rebuild the target binary automatically unless `FC_USE_PREBUILT=1` is set. Pair each `tests/test-phaseN.sh` wrapper with `tests/phaseN-autorun.sh`. The Python harness `tests/run_in_host.py` stages files under `/work` and writes logs to `FC_LOG_DIR` (defaults to `tests/`).

- `./tests/run-all.sh` runs phases 1–7 and stops at the first failure.
- `./tests/test-rust.sh` runs fmt, clippy, local unit tests, and 67 RISC-V KVM VMM unit/integration tests.
- `./tests/seccomp/test-default.sh` verifies embedded BPF policies and `SIGSYS` enforcement across all 4 thread types.
- `./tests/test-failures.sh` runs 5 fault-injection cases to verify acceptance checks do not false-pass.
- `SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh` runs repeated active-I/O boot/snapshot/restore stability cycles.
- `./tests/bench-riscv.sh` runs the unified benchmark suite and writes `tests/bench-summary.json`.

## Commits and Pull Requests

Commit changes to `firecracker/`, scripts, tests, and docs directly in this repository using clear, scoped commit messages (following the existing `Phase N: <summary>` or concise imperative style). Keep `git status` free of generated artifacts, logs, and local `.cargo/config.toml` overrides.
