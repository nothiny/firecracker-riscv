# Firecracker on RISC-V

基于 Linux KVM 的 RISC-V 轻量级虚拟机引擎移植与实现。

## 1. Background

### 1.1 Firecracker
Firecracker 是 AWS 使用 Rust 开发的一款轻量级虚拟机监控器（Virtual Machine Monitor，VMM），广泛应用于 Serverless Computing、安全容器及代码沙箱等场景。相比通用虚拟机监控器 QEMU，Firecracker 采用精简的设备模型和直接内核引导机制，减少虚拟机启动开销、内存占用和设备模拟的复杂度。

核心技术包括：
- 基于 Linux KVM 的硬件辅助虚拟化
- 基于 Virtio 的半虚拟化设备
- 基于 MMIO 的设备访问机制
- 基于 `eventfd`、`epoll` 的事件驱动架构
- 虚拟机快照与恢复机制
- 基于 `seccomp` 和 `jailer` 的安全隔离

### 1.2 RISC-V 虚拟化
随着 RISC-V H Extension（Hypervisor Extension）、SBI、AIA（APLIC + IMSIC）等技术的完善，Linux KVM 已经具备在 RISC-V 平台上运行虚拟机的基础能力。然而 Firecracker 官方主线主要支持 x86_64 和 AArch64，尚未正式支持 `riscv64`。

本项目基于上游 Firecracker 主线构建独立 Fork，参考社区工作（如 [VITAMIN-V](https://github.com/vitamin-v-software/firecracker) 与 [Firecracker PR #5227](https://github.com/firecracker-microvm/firecracker/pull/5227)），从零搭建无 root 依赖的 RISC-V KVM 实验环境、独立实现教学级 Rust MiniVMM，并逐模块移植与完善 Firecracker 的 RISC-V 架构支持。

## 2. Architecture

```mermaid
flowchart TD
    subgraph Host["RISC-V Host"]
        subgraph VMM["Firecracker VMM"]
            API["REST API"]
            Mgr["VM Manager"]
            Arch["RISC-V Architecture Backend"]
            Virtio["Virtio Device Model"]
        end
        KVM["Linux KVM RISC-V (H-Ext + AIA)"]
        HostK["Linux Host Kernel"]
        API --> Mgr
        Mgr --> Arch
        Mgr --> Virtio
        Arch --> KVM
        Virtio --> KVM
        KVM --> HostK
    end

    subgraph Guest["RISC-V MicroVM"]
        Apps["User Applications / BusyBox"]
        GuestK["RISC-V Linux Kernel"]
        Drivers["Virtio Drivers"]
        Apps --> GuestK
        GuestK --> Drivers
    end

    HW["RISC-V Hardware (or QEMU TCG H-Ext + AIA)"]
    HostK --> HW
    KVM <-->|"Virtual CPU Execution / SBI"| GuestK
    Virtio <-->|"Virtio-MMIO / IRQ"| Drivers
```

## 3. Repository Layout

```text
firecracker-riscv/
├── README.md           # 项目说明与架构设计
├── env.sh              # 统一环境脚本（PATH / CROSS_COMPILE / 工具链）
├── tools/              # 无 root 用户态编译的系统工具（QEMU / dtc / bison / libslirp / riscv64 工具链）
├── env/                # Phase 1: QEMU RISC-V KVM 宿主机环境与 KVM 验证程序
├── guest/              # Guest Linux Kernel 与 Rootfs 构建脚本及镜像
├── minivmm/            # Phase 2: 独立 Rust MiniVMM（直接引导 RISC-V Linux）
├── firecracker/        # Phase 3-7: Firecracker 上游主线 Fork（RISC-V 移植实现）
├── tests/              # Phase 1-8 自动化测试与性能评测脚本
└── docs/               # 分阶段技术文档与实验记录
```

## 4. Phased Milestones

| Phase | 实验内容 | 验收标准 |
|---|---|---|
| Phase 1 | RISC-V KVM 环境搭建 | 成功创建并运行 vCPU |
| Phase 2 | MiniVMM 原型实验 | 自研 Rust VMM 成功引导 RISC-V Linux 进入 Shell |
| Phase 3 | Firecracker 架构适配 | `riscv64` Firecracker 编译并在宿主机运行 |
| Phase 4 | Guest Linux 引导 | 通过 Firecracker API 启动 Guest 并进入 Shell |
| Phase 5 | 虚拟设备 | 支持 `virtio-blk` 磁盘读写与 `virtio-net` 网络通信 |
| Phase 6 | SMP 多核虚拟化 | 支持多核 RISC-V Linux Guest (`nproc > 1`) |
| Phase 7 | Snapshot 快照与恢复 | 虚拟机销毁后恢复原有运行状态 |
| Phase 8 | 测试与完善 | 自动化构建、回归测试、性能评测与技术文档 |
