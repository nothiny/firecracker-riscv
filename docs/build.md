# 多平台构建与环境配置指南

本仓库采用 **Monorepo（单仓库）** 结构：`firecracker/` 直接包含基于上游提交 `4c4355622379786165d92128ee3c452cc8362fd1` 的 RISC-V 移植源码、严格 seccomp 策略与 Rust 测试，无需手动应用补丁。所有依赖工具和编译产物均存放在本地被 `.gitignore` 忽略的目录（`tools/`、`src-deps/`、`env/images/`、`guest/images/`、`*/target/`）中，整个构建与验证过程无需 `sudo`。

---

## 支持的开发平台

| 平台 | 运行模式 | 说明 |
|---|---|---|
| **x86_64 Linux / WSL2** | QEMU TCG 嵌套 RISC-V KVM | 完整支持端到端回归测试、78 项 Rust/KVM 测试、seccomp 负例探针、长稳 soak 与基准测试 |
| **原生 RISC-V 64 Linux** | 直接使用宿主机 `/dev/kvm` | 自动跳过 QEMU 和 Host 镜像，直接构建 `libseccomp`、Guest 镜像和原生 `firecracker` |
| **macOS / ARM64 / 其他发行版** | `docker/Dockerfile`（`linux/amd64`） | 预装全部构建依赖、Rust 目标与 `uv`，挂载仓库即可开箱构建与测试 |

---

## 1. 宿主机前置依赖检查与安装

在仓库根目录执行：

```bash
# 查看当前平台缺失的依赖与对应发行版（Ubuntu/Debian、Fedora/RHEL、Arch）的安装命令
./scripts/bootstrap-host.sh --check

# 或直接打印完整安装命令（不执行系统修改）
./scripts/bootstrap-host.sh --print-commands

# 拥有 sudo/root 权限时一键安装系统包 + uv + Rust + riscv64 目标
./scripts/bootstrap-host.sh --install
```

若宿主机没有 `sudo` 权限，请确认系统已具备基础编译工具与开发头文件（`git curl gcc g++ make m4 pkg-config flex bc perl file python3 tar xz bzip2 gzip cpio e2fsprogs`，以及 x86_64 上所需的 `glib-2.0`、`zlib`、`openssl`、`libclang` 开发文件），然后以普通用户身份安装 `uv` 与 Rust `riscv64gc-unknown-linux-musl` 目标。非标准路径的 `libclang` 会由 `env.sh` 在 `/usr/lib/llvm-*/lib` 自动探测，也可手动导出 `LIBCLANG_PATH`。

---

## 2. 一键构建与日常增量开发

```bash
# 完整串行构建（默认 JOBS=16）
./scripts/build-all.sh

# 运行全量端到端回归、Rust/KVM 测试与 seccomp 负例校验（x86_64 QEMU 实验环境）
./tests/run-all.sh
./tests/test-rust.sh
./tests/seccomp/test-default.sh
```

常用参数与快捷用法：

- `./scripts/build-all.sh --vmm-only`：仅增量重编 `kvm-check`、`minivmm` 和 `firecracker`（修改 Rust 代码后的最快迭代方式）。
- `JOBS=8 ./scripts/build-all.sh`：限制单步并发编译线程数（默认 `16`，所有重型构建均串行执行）。
- `FORCE=1 ./scripts/build-all.sh`：在修改内核或根盘配方后强制重建镜像。
- `./scripts/prepare-deps.sh --check` 与 `./scripts/prepare-firecracker.sh --check`：不触发下载，仅检查宿主机工具、本地源码缓存与 `firecracker/` 状态。
- 切换到另一份克隆目录时，先执行 `unset FC_RV_ROOT`，以免沿用旧工作区的环境变量。

---

## 3. 原生 RISC-V 64 Linux 宿主机

在具备 RISC-V H-Extension 与 AIA `/dev/kvm` 的物理服务器或虚拟机上：

```bash
./scripts/bootstrap-host.sh --install
./scripts/build-all.sh
./scripts/launch-microvm.sh 4 256
```

说明：
- `env.sh` 检测到 `uname -m == riscv64` 且无 Bootlin 交叉工具链时，自动切换为原生编译模式（安装了 `musl-tools` 时优先构建 `riscv64gc-unknown-linux-musl` 静态二进制，否则构建 `riscv64gc-unknown-linux-gnu`）。
- `prepare-deps.sh` 与 `build-all.sh` 会自动跳过 QEMU 10.2.4、Bootlin x86_64 SDK、Host 内核与 Host 根盘，仅编译 `libseccomp 2.6.0`、Guest 内核/根盘及 Rust VMM 二进制。
- `scripts/launch-microvm.sh` 在没有 `/work/firecracker` 时会自动定位仓库内的 `firecracker`、`guest/images/guest-Image` 和 `guest/images/guest-rootfs.ext4`。

---

## 4. Docker 容器开发（macOS / ARM64 / 任意 Linux）

```bash
docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
docker run --rm -it --platform linux/amd64 -v "$PWD:/workspace" fc-riscv-dev

# 容器内直接构建与测试
./scripts/build-all.sh
./tests/run-all.sh
```

---

## 5. 离线环境与本地缓存（源码归档 + Cargo Vendor）

### 源码归档缓存（`src-deps/`）

所有外部源码压缩包的固定版本、上游 URL 与 SHA-256 校验值记录在 [`scripts/source-archives.sha256`](../scripts/source-archives.sha256)。在网络受限机器上，可提前将压缩包按文件名放入 `src-deps/` 目录，脚本会直接校验并复用而不访问外网；校验不匹配时立即拒绝并保留原文件。

### Cargo 离线 Vendor（不污染 Git 状态）

仓库中的 `firecracker/.cargo/config.toml` 默认保持**在线模式**，新克隆环境直接从 crates.io 与 GitHub 拉取依赖。

若需要在离线或代理受限服务器上构建，可在有网机器先执行一次 `cd firecracker && cargo vendor vendor`，将生成的 `vendor/` 目录拷贝到目标机器，然后任选以下一种方式：

1. 直接放置到 `firecracker/vendor/`（已被 `.gitignore` 忽略）；
2. 放在任意目录并通过环境变量指定：`FC_VENDOR_DIR=/path/to/vendor ./scripts/build-all.sh`。

`scripts/prepare-firecracker.sh` 会自动在仓库根目录生成被 `.gitignore` 忽略的 `.cargo/config.toml` 指向该 vendor 目录，既保证离线编译零报错，又保持 `git status` 完全干净。如需临时忽略本地 `firecracker/vendor/` 改走在线模式，可设置 `FC_ONLINE=1`。
