# Firecracker on RISC-V

**基于 Linux KVM 的 RISC-V 轻量级虚拟机引擎移植与实现**

本项目是一个面向操作系统与虚拟化方向的完整系统软件工程实验：从零构建非 root 可复现的 QEMU RISC-V KVM（H-Extension + AIA）实验环境，先独立实现极简 Rust `MiniVMM` 深入理解 KVM 底层原理，再基于 AWS Firecracker 上游主线（`v1.20.0-dev`）完成 `riscv64` 架构移植，端到端打通直接内核引导、APLIC/IMSIC 中断控制器、Virtio-MMIO 磁盘与网络、多核 SMP 以及 `MAP_PRIVATE` CoW 虚拟机快照恢复。

---

## 核心架构

```mermaid
flowchart LR
    subgraph Host["RISC-V Linux 6.12 Host (KVM + AIA)"]
        API["REST API (Unix Socket)"] --> VMM["Firecracker VMM (riscv64-port)"]
        VMM --> ARCH["RISC-V Backend<br/>FDT / AIA / ONE_REG / CoW"]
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

## 8 阶段完成总览

| 阶段 | 实验内容 | 验收标准 | 自动化测试 | 状态 |
|---|---|---|---|---|
| **Phase 1** | RISC-V KVM 环境搭建（QEMU 10.2.4 + Host Linux 6.12 + AIA） | `/dev/kvm` 可用，成功创建并运行首个 RV64 vCPU | `tests/test-phase1.sh` | ✅ PASS |
| **Phase 2** | 独立 Rust MiniVMM 原型（648 KiB，零外部依赖） | 自研 VMM 引导最小化 RISC-V Linux 至 Shell 并关机 | `tests/test-phase2.sh` | ✅ PASS |
| **Phase 3** | Firecracker `riscv64` 架构移植与静态交叉编译 | 原生 `riscv64` Firecracker + seccompiler 编译并响应 REST API | `tests/test-phase3.sh` | ✅ PASS |
| **Phase 4** | Guest Linux 引导与双实例复用 | Firecracker API 启动 Guest 至交互 Shell，连续两轮干净关机 | `tests/test-phase4.sh` | ✅ PASS |
| **Phase 5** | Virtio 虚拟设备（`virtio-blk` + `virtio-net`） | 无 initrd ext4 根盘启动、多盘持久化、TAP 双向 ICMP & TCP 校验 | `tests/test-phase5.sh` | ✅ PASS |
| **Phase 6** | SMP 多核虚拟化（SBI HSM + AIA IMSIC IPI） | 4 核与 3 核 SMP 启动、拓扑识别、并行负载、跨核 IPI 与干净关机 | `tests/test-phase6.sh` | ✅ PASS |
| **Phase 7** | 虚拟机快照与 `MAP_PRIVATE` CoW 恢复 | 销毁源进程后恢复内存态/磁盘/网络/延迟时钟及 4 核 SMP，CoW 零污染 | `tests/test-phase7.sh` | ✅ PASS |
| **Phase 8** | 自动化构建、全量回归、性能评测与技术文档 | 一键构建、全阶段回归测试通过、完整评测数据与深度技术文档 | `tests/run-all.sh` / `tests/bench-riscv.sh` | ✅ PASS |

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
├── firecracker/                  # Phase 3-7: Firecracker riscv64-port 分支（37 文件, +2075 行）
├── scripts/                      # 自动化构建与宿主机内一键启动脚本
│   ├── build-all.sh              # 串行可复现构建入口（-j16）
│   └── launch-microvm.sh         # RISC-V 宿主机内 Firecracker MicroVM 一键启动脚本
├── tests/                        # Phase 1-7 自动化验收、全量回归与性能评测
│   ├── run_in_host.py            # 非交互式 QEMU RISC-V KVM 宿主机执行框架
│   ├── test-phase{1..7}.sh       # 分阶段独立验收脚本
│   ├── run-all.sh                # 全阶段顺序回归测试套件
│   └── bench-riscv.sh            # 冷启动 / RSS / Block / Net / Snapshot 性能评测
└── docs/                         # 技术文档与评测报告
    ├── architecture.md           # RISC-V 虚拟化与 Firecracker 移植架构详解
    ├── kernel-quirks-and-fixes.md# Linux 6.12 RISC-V KVM 底层问题与修复实录
    └── benchmarks.md             # 性能评测方法与实测数据报告
```

---

## 快速上手

### 1. 构建全套组件（非 root，串行编译）

```bash
source env.sh
./scripts/build-all.sh          # 默认 -j16，已构建的组件自动跳过；FORCE=1 强制重编
```

### 2. 一键运行全阶段回归测试（Phase 1–7）

```bash
./tests/run-all.sh
```

### 3. 运行性能评测套件

```bash
./tests/bench-riscv.sh
```

### 4. 在 RISC-V 宿主机内手动体验 Firecracker

启动交互式 QEMU RISC-V KVM 宿主机（`./env/run-host.sh`），在宿主机内运行：

```sh
# RISC-V Host
uname -m                        # riscv64
./launch-microvm.sh 4 256 /work/guest-Image /work/guest-rootfs.ext4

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
- **[Linux 6.12 RISC-V KVM 问题与修复实录 (`docs/kernel-quirks-and-fixes.md`)](docs/kernel-quirks-and-fixes.md)**：深入剖析 `KVM_IRQFD` 卡死、QEMU TCG AIA `MODE_AUTO` SMP IPI 丢失死锁、`vcpu_timer.c` 快照恢复陷阱及 IMSIC 64 位属性语义。
- **[性能评测报告 (`docs/benchmarks.md`)](docs/benchmarks.md)**：冷启动延时、VMM RSS（低至 10.8–14.7 MiB）、Virtio 磁盘/网络吞吐延时以及 `MAP_PRIVATE` CoW 快照加速比实测数据。
