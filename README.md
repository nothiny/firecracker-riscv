# Firecracker on RISC-V

**基于 Linux KVM 的 RISC-V 轻量级虚拟机引擎移植与实现**

本项目是一个面向操作系统与虚拟化方向的完整系统软件工程实验：从零构建非 root 可复现的 QEMU RISC-V KVM（H-Extension + AIA）实验环境，先独立实现极简 Rust `MiniVMM` 深入理解 KVM 底层原理，再基于 AWS Firecracker 上游主线（`v1.20.0-dev`）完成 `riscv64` 架构移植，端到端打通直接内核引导、APLIC/IMSIC 中断控制器、严格四线程 seccomp 过滤、Virtio-MMIO 磁盘与网络、多核 SMP 以及 `MAP_PRIVATE` CoW 虚拟机快照恢复。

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
| **Phase 8–9** | 自动化构建、Rust 单测、故障注入、稳定性测试与文档 | 可重建补丁、74 项 Rust 测试、5 项故障注入、8 轮持续 I/O soak、统一基准 | `tests/run-all.sh` / `tests/test-rust.sh` / `tests/test-failures.sh` / `tests/soak.sh` | ✅ PASS |

---

## 仓库目录结构

```text
firecracker-riscv/
├── env.sh                        # 统一非 root 交叉编译与工具链环境变量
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
├── minivmm/                      # Phase 2: 独立 Rust MiniVMM 原型（648 KiB 静态二进制）
├── patches/                      # 基于 Firecracker 上游 4c43556 的可重建补丁序列
│   ├── 0001-riscv64-port.patch   # Phase 3-7 RISC-V 后端移植补丁
│   └── 0002-safety-and-tests.patch # 严格 seccomp、块队列校验、ACPI 低端内存修复与单测
├── firecracker/                  # 由 scripts/prepare-firecracker.sh 准备的独立工作树（Git 忽略）
├── scripts/                      # 依赖准备、可复现构建与交互式演示脚本
│   ├── prepare-deps.sh           # 校验并准备工具链与源码归档（支持 --check）
│   ├── prepare-firecracker.sh    # 从固定上游提交应用 patches/ 构建 firecracker/
│   ├── build-all.sh              # 串行可复现构建入口（默认 -j16）
│   ├── run-demo.sh               # 一键打包临时工作盘并启动交互式 RISC-V 宿主机
│   └── launch-microvm.sh         # RISC-V 宿主机内 Firecracker MicroVM 一键启动脚本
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
    ├── build.md                  # 从新克隆完整构建与离线缓存指南
    ├── seccomp.md                # RISC-V 四线程默认 seccomp 策略设计与验证
    ├── kernel-quirks-and-fixes.md# Linux 6.12 RISC-V KVM 与 ACPI 低端内存问题修复实录
    └── benchmarks.md             # 统一口径性能评测方法与实测数据报告
```

---

## 快速上手

### 1. 构建全套组件（非 root，串行编译）

```bash
./scripts/build-all.sh          # 自动准备依赖与补丁，默认 -j16；FORCE=1 强制重编内核/根盘
```

详细的新机器构建说明见 [`docs/build.md`](docs/build.md)。

### 2. 运行自动化验证套件

```bash
./tests/run-all.sh                       # Phase 1-7 全量回归（约 3-4 分钟）
./tests/test-rust.sh                     # 74 项 Rust 格式/Clippy/单测 + KVM 集成测试
./tests/seccomp/test-default.sh          # 四类线程严格 seccomp BPF 与 SIGSYS 负例测试
./tests/test-failures.sh                 # 5 项故障注入验证
python3 -m unittest discover -s tests    # 基准解析器单元测试
SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh  # 8 轮持续写盘四核快照稳定性测试
./tests/bench-riscv.sh                   # 统一口径性能评测（输出 tests/bench-summary.json）
```

### 3. 在 RISC-V 宿主机内手动体验 Firecracker

构建完成后，在开发机的仓库根目录执行 `./scripts/run-demo.sh`。脚本将 Firecracker、启动脚本和 Guest 镜像打包到临时工作盘，挂载到 RISC-V 宿主机的 `/work`。退出 QEMU 后，本次写入会丢弃。

在 RISC-V 宿主机的 Shell 中启动 MicroVM。使用完毕后，先在 Guest 中关机，再在宿主机中关机。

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
- **[从新克隆构建指南 (`docs/build.md`)](docs/build.md)**：主机依赖、离线归档校验、补丁应用与可复现构建流程。
- **[RISC-V Seccomp 安全策略 (`docs/seccomp.md`)](docs/seccomp.md)**：四类线程（`vmm`/`api`/`vcpu`/`blk_worker`）默认白名单设计与内核态 `SIGSYS` 验证。
- **[底层问题与修复实录 (`docs/kernel-quirks-and-fixes.md`)](docs/kernel-quirks-and-fixes.md)**：深入剖析 `KVM_IRQFD` 卡死、QEMU TCG AIA `MODE_AUTO` SMP IPI 丢失死锁、`vcpu_timer.c` 快照恢复陷阱、ACPI 低端内存踩踏修复及块队列校验。
- **[性能评测报告 (`docs/benchmarks.md`)](docs/benchmarks.md)**：统一口径冷启动/恢复加速比（`2.95×`）、VMM RSS（低至 `7.94 MiB`）与 Virtio 磁盘/网络实测数据。
