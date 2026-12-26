# Firecracker on RISC-V

**基于 Linux KVM 的 RISC-V 轻量级虚拟机引擎移植、验证与快速实验平台**

本项目采用单仓库（Monorepo）组织，将 **Firecracker `riscv64` 移植源码**（基于上游提交 `4c4355622379786165d92128ee3c452cc8362fd1`）、**独立 Rust `MiniVMM` 原型**、**非 root 可复现 QEMU RISC-V KVM（H-Extension + AIA）实验环境**、**最小化 Guest 内核/根盘构建脚本**以及**端到端自动化验收与评测套件**整合在同一仓库中，支持在新的 x86_64 Linux、原生 RISC-V 64 硬件或 Docker 容器中快速拉起开发与验证环境。

---

## 核心架构

```mermaid
flowchart LR
    subgraph Host["RISC-V Linux 6.12 Host (KVM + AIA)"]
        API["REST API (Unix Socket)"] --> VMM["Firecracker VMM (riscv64-port)"]
        VMM --> ARCH["RISC-V Backend<br/>FDT / AIA / ONE_REG / CoW / Seccomp"]
        VMM --> VIRTIO["Virtio-MMIO<br/>blk / net / NS16550A"]
        ARCH -- "KVM ioctl / KVM_RUN" --> KVM["Linux KVM RISC-V"]
        VIRTIO -- "KVM_IOEVENTFD / KVM_IRQ_LINE" --> KVM
    end
    subgraph MicroVM["RISC-V MicroVM Guest (1-4 vCPUs)"]
        KVM --> GK["RISC-V Linux 6.12 Guest (5.1 MiB)"]
        GK --> APP["BusyBox / ext4 / Network / Apps"]
    end
```

---

## 阶段与加固总览

| 阶段 | 实验内容 | 验收标准 | 自动化测试 | 状态 |
|---|---|---|---|---|
| **Phase 1** | RISC-V KVM 环境搭建（QEMU 10.2.4 + Host Linux 6.12 + AIA） | `/dev/kvm` 可用，成功创建并运行首个 RV64 vCPU | `tests/test-phase1.sh` | ✅ PASS |
| **Phase 2** | 独立 Rust MiniVMM 原型（648 KiB，零外部依赖） | 自研 VMM 引导最小化 RISC-V Linux 至 Shell 并关机 | `tests/test-phase2.sh` | ✅ PASS |
| **Phase 3** | Firecracker `riscv64` 架构移植与严格 seccomp | 原生 `riscv64` Firecracker 启动 REST API，四类线程启用严格 BPF | `tests/test-phase3.sh` / `tests/seccomp/test-default.sh` | ✅ PASS |
| **Phase 4** | Guest Linux 引导与双实例复用 | Firecracker API 启动 Guest 至交互 Shell，连续两轮干净关机 | `tests/test-phase4.sh` | ✅ PASS |
| **Phase 5** | Virtio 虚拟设备（`virtio-blk` + `virtio-net`） | 无 initrd ext4 根盘启动、多盘持久化、TAP 双向 ICMP & TCP 校验 | `tests/test-phase5.sh` | ✅ PASS |
| **Phase 6** | SMP 多核虚拟化（SBI HSM + AIA IMSIC IPI） | 4 核与 3 核 SMP 启动、拓扑识别、并行负载、跨核 IPI 与干净关机 | `tests/test-phase6.sh` | ✅ PASS |
| **Phase 7** | 虚拟机快照与 `MAP_PRIVATE` CoW 恢复 | 销毁源进程后恢复内存态/磁盘/网络/延迟时钟及 4 核 SMP，CoW 零污染 | `tests/test-phase7.sh` | ✅ PASS |
| **Phase 8–9** | 自动化构建、Rust 单测、故障注入、稳定性测试与文档 | 74 项 Rust 测试、5 项故障注入、8 轮持续 I/O soak、统一口径基准 | `tests/run-all.sh` / `tests/test-rust.sh` / `tests/test-failures.sh` / `tests/soak.sh` | ✅ PASS |

---

## 仓库目录结构

```text
firecracker-riscv/
├── env.sh                        # 跨平台非 root 工具链与交叉/原生编译环境变量
├── docker/
│   └── Dockerfile                # 可复现 Ubuntu 24.04 (x86_64) 容器开发环境
├── firecracker/                  # Firecracker riscv64 移植完整源码（基于上游 4c43556）
├── minivmm/                      # Phase 2: 独立 Rust MiniVMM 原型（零外部依赖）
├── env/                          # Phase 1: QEMU / Host 内核 / Host Rootfs / kvm-check
│   ├── build-tools.sh            # meson, ninja, bison, dtc, libslirp, QEMU 10.2.4
│   ├── build-host-kernel.sh      # RISC-V Host Linux 6.12.123 (KVM + AIA + TUN)
│   ├── build-busybox.sh          # 静态 riscv64 BusyBox 1.36.1
│   ├── build-curl.sh             # 静态 riscv64 curl 8.11.1 (Unix Socket)
│   ├── build-host-rootfs.sh      # mke2fs -d 打包宿主机 ext4（无需 sudo）
│   ├── run-host.sh               # 启动交互式 QEMU RISC-V KVM 宿主机
│   └── kvm-check/                # 零依赖 Rust KVM + AIA 验证程序
├── guest/                        # Phase 2-8 通用 Guest 内核与根文件系统
│   ├── build-guest-kernel.sh     # allnoconfig 白名单裁剪（5.1 MiB，一次编译全阶段复用）
│   └── build-guest-rootfs.sh     # BusyBox + /hello + lsblk（initramfs + 64 MiB ext4）
├── scripts/                      # 跨平台初始化、依赖准备、一键构建与体验启动脚本
│   ├── bootstrap-host.sh         # 检查或安装宿主机系统包、uv 与 Rust 工具链
│   ├── prepare-deps.sh           # 非 root 准备工具链、libseccomp 与 SHA-256 源码归档
│   ├── prepare-firecracker.sh    # 校验库内 firecracker/ 并按需配置离线 Cargo vendor
│   ├── build-all.sh              # 一键串行构建（支持 --vmm-only 增量编译与原生 riscv64）
│   ├── launch-microvm.sh         # RISC-V KVM 宿主机内一键拉起 MicroVM（QEMU/真机通用）
│   └── run-demo.sh               # 打包临时 /work 盘并进入交互式 QEMU RISC-V 宿主机
├── tests/                        # 自动化验收、Rust 单测、seccomp 探针、故障注入、soak 与基准
│   ├── run_in_host.py            # 非交互式 QEMU RISC-V KVM 宿主机执行框架
│   ├── test-phase{1..7}.sh       # 分阶段独立验收脚本
│   ├── run-all.sh                # Phase 1-7 全量顺序回归测试套件
│   ├── test-rust.sh              # 格式/Clippy/单测 + RISC-V KVM VMM 单测与集成测试（74 项）
│   ├── seccomp/test-default.sh   # 四类线程内嵌 BPF 策略校验与 SIGSYS 负例测试
│   ├── test-failures.sh          # 5 项故障注入测试（验证断言无误报）
│   ├── soak.sh                   # 多轮连续启动/快照/恢复稳定性测试（支持 SNAPSHOT_IO=1）
│   └── bench-riscv.sh            # 统一口径冷启动 / RSS / Block / Net / Snapshot 基准测试
└── docs/                         # 技术文档、构建指南、安全策略与评测报告
    ├── architecture.md           # RISC-V 虚拟化与 Firecracker 移植架构详解
    ├── build.md                  # 多平台新机器快速搭建、原生 RISC-V 与离线缓存指南
    ├── seccomp.md                # RISC-V 四线程默认 seccomp 策略设计与验证
    ├── kernel-quirks-and-fixes.md# Linux 6.12 RISC-V KVM 与 ACPI 低端内存问题修复实录
    └── benchmarks.md             # 统一口径性能评测方法与实测数据报告
```

---

## 新机器快速上手

### 方式 A：x86_64 Linux / WSL2（完整 QEMU RISC-V KVM 实验环境）

```bash
# 1. 检查或自动安装宿主机基础包、uv 与 Rust riscv64 目标（无 sudo 时仅运行 --check 查看命令）
./scripts/bootstrap-host.sh --install

# 2. 非 root 串行构建工具链、QEMU、主客内核/根盘与 Firecracker（默认 -j16）
./scripts/build-all.sh

# 日常只修改 firecracker/ 或 minivmm/ Rust 代码时，可快速增量重编：
./scripts/build-all.sh --vmm-only
```

### 方式 B：原生 RISC-V 64 Linux 宿主机（真实 `/dev/kvm` 硬件）

```bash
# 自动跳过 QEMU 与 Host 镜像，仅准备 libseccomp、Guest 镜像并原生构建 Firecracker
./scripts/bootstrap-host.sh --install
./scripts/build-all.sh

# 直接在当前 RISC-V 宿主机启动 4 核 256 MiB MicroVM
./scripts/launch-microvm.sh 4 256
```

### 方式 C：Docker 容器（macOS / ARM64 / 其他发行版）

```bash
docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
docker run --rm -it --platform linux/amd64 -v "$PWD:/workspace" fc-riscv-dev
# 进入容器后直接执行 ./scripts/build-all.sh && ./tests/run-all.sh
```

更多环境细节、离线源码/Cargo vendor 镜像配置见 [`docs/build.md`](docs/build.md)。

---

## 自动化验证与交互体验

### 1. 运行自动化验证套件（x86_64 QEMU 实验环境）

```bash
./tests/run-all.sh                           # Phase 1-7 全量回归（约 3-4 分钟）
./tests/test-rust.sh                         # 74 项 Rust 格式/Clippy/单测 + KVM 集成测试
./tests/seccomp/test-default.sh              # 四类线程严格 seccomp BPF 与 SIGSYS 负例测试
./tests/test-failures.sh                     # 5 项故障注入验证
python3 -m unittest discover -s tests        # 基准解析器单元测试
SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh  # 8 轮持续写盘四核快照稳定性测试
./tests/bench-riscv.sh                       # 统一口径性能评测（输出 tests/bench-summary.json）
```

### 2. 在 RISC-V 宿主机内手动体验 Firecracker

在 x86_64 开发机执行 `./scripts/run-demo.sh`（自动挂载一次性 `/work` 磁盘并进入 QEMU RISC-V KVM 宿主机），退出 QEMU 后临时写入自动丢弃：

```sh
# RISC-V Host
uname -m                        # riscv64
/work/launch-microvm.sh 4 256

# 进入 RISC-V MicroVM Guest 后：
uname -m                        # riscv64
nproc                           # 4
lsblk                           # vda 254:0 0 64M disk /
/hello                          # Hello from RISC-V MicroVM!
poweroff
```

---

## 核心技术文档

- **[架构设计详解 (`docs/architecture.md`)](docs/architecture.md)**：H-Extension、SBI v2.0、AIA（APLIC+IMSIC）、Guest 内存布局、FDT 动态生成、Virtio-MMIO 与快照恢复机制。
- **[多平台快速构建指南 (`docs/build.md`)](docs/build.md)**：x86_64 QEMU、原生 RISC-V 64、Docker 容器以及离线归档/Cargo vendor 配置。
- **[RISC-V Seccomp 安全策略 (`docs/seccomp.md`)](docs/seccomp.md)**：四类线程（`vmm`/`api`/`vcpu`/`blk_worker`）默认白名单设计与内核态 `SIGSYS` 验证。
- **[底层问题与修复实录 (`docs/kernel-quirks-and-fixes.md`)](docs/kernel-quirks-and-fixes.md)**：深入剖析 `KVM_IRQFD` 卡死、QEMU TCG AIA `MODE_AUTO` SMP IPI 丢失死锁、`vcpu_timer.c` 快照恢复陷阱、ACPI 低端内存踩踏修复及块队列校验。
- **[性能评测报告 (`docs/benchmarks.md`)](docs/benchmarks.md)**：统一口径冷启动/恢复加速比（`2.95×`）、VMM RSS（低至 `7.94 MiB`）与 Virtio 磁盘/网络实测数据。

---

## 开源协议

本项目基于 [Apache License 2.0](LICENSE) 开源，与上游 AWS Firecracker 保持一致。完整的版权与第三方组件声明见 [NOTICE](NOTICE) 及 [`firecracker/THIRD-PARTY`](firecracker/THIRD-PARTY)。
