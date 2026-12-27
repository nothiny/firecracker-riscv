# Firecracker on RISC-V 架构设计

本文档介绍 **Firecracker on RISC-V** 的整体架构，涵盖 RISC-V 硬件虚拟化扩展（H-Extension 与 AIA）、Linux 6.12 KVM 内核子系统、Guest 物理内存与中断布局、启动与动态 FDT 生成、事件驱动 I/O、虚拟机快照恢复，以及 `MiniVMM` 原型与 `Firecracker riscv64-port` 的定位差异。

---

## 1. 端到端系统分层

项目支持两种部署形态：在支持 **H-Extension + AIA** 的原生 RISC-V 物理服务器上直接运行；在 x86_64 开发机上则通过零 `sudo` 的 QEMU 10.2.4 TCG 嵌套实验栈提供完整一致的 RISC-V KVM 环境：

```mermaid
flowchart TB
    subgraph DevHost["开发宿主机 (x86_64 Linux, 非 root)"]
        subgraph QEMU["QEMU 10.2.4 TCG (qemu-system-riscv64)"]
            HW["虚拟 RISC-V 硬件<br/>rv64imafdch + Sstc + Sscofpmf + AIA (APLIC + IMSIC)"]
            subgraph RVHost["RISC-V Linux 6.12.123 Host (4 vCPUs, 4 GiB RAM)"]
                KVM["Linux KVM RISC-V (/dev/kvm)<br/>G-stage 页表 / SBI v2.0 模拟 / KVM AIA / ioeventfd"]
                VMM["Firecracker VMM (riscv64 静态 musl, 5.8 MiB)<br/>REST API / FDT 生成 / NS16550A / Virtio-MMIO / Snapshot"]
                subgraph Guest["RISC-V MicroVM Guest (1-4 vCPUs, 128-256 MiB RAM)"]
                    GK["RISC-V Linux 6.12.123 Guest (allnoconfig 5.1 MiB)"]
                    GUS["BusyBox / ext4 / Virtio Drivers / User Apps"]
                end
            end
        end
    end
    VMM -- "KVM ioctl / KVM_RUN / KVM_IRQ_LINE" --> KVM
    KVM -- "HS-mode <-> VS-mode 切换" --> HW
    GK -- "MMIO / SBI ecall / ioeventfd" --> KVM
    GUS --> GK
```

迁移到原生 RISC-V 物理服务器时，只需去掉外层 QEMU，直接运行同一份静态编译的 `firecracker`（`riscv64gc-unknown-linux-musl`）与 `guest-Image`。

---

## 2. RISC-V 硬件虚拟化核心机制

### 2.1 特权级与两级地址翻译（H-Extension）
- **HS-mode（Hypervisor-extended Supervisor）**：运行宿主机 Linux KVM 内核，通过 `hgatp` 寄存器控制 **G-stage**（Guest Physical Address → Host Physical Address）页表翻译。
- **VS-mode（Virtual Supervisor）与 VU-mode（Virtual User）**：运行 Guest Linux 内核与用户态进程。Guest 内核通过 `vsatp` 控制 **VS-stage**（Guest Virtual Address → Guest Physical Address）翻译。
- 宿主机 KVM 在执行 `KVM_RUN` 时通过 `sret` 切入 VS-mode；当 Guest 访问未映射 MMIO、触发 `ecall`（SBI 调用）或外部中断到达时，硬件自动陷入 HS-mode 交由 KVM 处理或返回用户态 VMM。

### 2.2 SBI v2.0 固件接口虚拟化
与 x86 依赖 BIOS/ACPI 不同，RISC-V 虚拟机通过 **SBI（Supervisor Binary Interface）** 与 Hypervisor 交互。Linux 6.12 KVM 在内核态直接模拟核心 SBI v2.0 扩展，无需在用户态额外加载 OpenSBI：
- **TIME（`0x54494D45`）与 `Sstc`**：结合硬件 `vstimecmp` 为每个 vCPU 提供独立的 10 MHz 时钟中断。
- **HSM（`0x48534D`）**：负责多核拉起。`vcpu[0]` 初始处于 `KVM_MP_STATE_RUNNABLE`，`vcpu[1..N-1]` 处于 `KVM_MP_STATE_STOPPED`；Guest 启动时由 `vcpu[0]` 调用 `sbi_hart_start(hartid, start_addr, opaque)`，KVM 在内核态复位目标 vCPU 上下文并唤醒其运行线程。
- **IPI（`0x735049`）与 RFENCE（`0x52464E43`）**：核间中断与跨核 TLB / 指令缓存刷新。
- **SRST（`0x53525354`）**：Guest 执行 `poweroff` 时发出 `SBI_SRST_RESET_TYPE_SHUTDOWN`，KVM 转换为 `KVM_EXIT_SYSTEM_EVENT (KVM_SYSTEM_EVENT_SHUTDOWN)` 返回 Firecracker，VMM 干净回收全部 vCPU 线程并以退出码 `0` 退出。

### 2.3 中断架构：AIA（APLIC + IMSIC）
RISC-V 高级中断架构（AIA）将有线中断路由与每核 MSI 投递解耦：
- **APLIC（Advanced Platform-Level Interrupt Controller）**：接收外部设备（NS16550A 串口与 Virtio-MMIO 设备）的有线中断源（配置 `96` 路有线源，GSI `1..96`），以 **MSI 转发模式** 将中断路由至目标 hart 的 IMSIC 页。
- **IMSIC（Incoming MSI Controller）**：每个 hart 拥有独立的 4 KiB 中断文件页（`IMSIC_BASE + hart_id * 0x1000`），提供每核 `127` 个中断 ID（满足 KVM 约束 `nr_ids >= nr_sources` 且 `(nr_ids & 63) == 63`），统一承接 APLIC 转发的设备中断与跨核 IPI。

---

## 3. Guest 物理地址空间布局

`firecracker/src/vmm/src/arch/riscv64/layout.rs` 定义了无冲突的 64 位 Guest 物理地址映射：

| 物理地址范围 | 大小 | 用途 |
|---|---|---|
| `0x0c00_0000 – 0x0c00_3fff` | 16 KiB | **APLIC**（MSI 转发模式，96 路中断源，GSI `1..96`） |
| `0x2800_0000 – 0x2800_0fff + (2^hart_bits - 1) * 0x1000` | `4 KiB × 2^hart_bits` | **IMSIC**（每 hart 独立 4 KiB MSI 中断文件） |
| `0x4000_0000 – 0x4000_0fff` | 4 KiB | BootTimer 伪设备 MMIO |
| `0x4000_1000 – 0x4000_1fff` | 4 KiB | **NS16550A** 串口控制台（`ttyS0` / `earlycon`） |
| `0x4000_2000 – 0x7fff_ffff` | ~1 GiB | **Virtio-MMIO** 设备槽位（每设备 4 KiB，`virtio-blk`、`virtio-net` 等） |
| `0x8000_0000 – 0x801f_ffff` | 2 MiB | `DRAM_MEM_START` 低端区域（暴露于 FDT `/memory` 作为普通 Guest RAM，不写入 ACPI 结构） |
| `0x8020_0000 + text_offset`（`0x8040_0000`） | ~5.1 MiB | **Guest Linux `Image`**（由 `linux-loader` PE 加载器加载） |
| `DRAM_TOP - 2 MiB` | 最大 2 MiB | **动态生成的 FDT（Device Tree Blob）** |
| `FDT_ADDR - align_up(initrd_size)` | 按需 | 可选 `initramfs` 加载区（默认可直接从 Virtio 块设备 `vda` 引导） |

---

## 4. 启动链路、边界校验与动态 FDT 生成

1. **vCPU 创建与 AIA 初始化顺序**：
   - `KvmVm::create_vcpus(vcpu_count)` 先创建全部 `vcpu_count` 个 vCPU（hart `0..N-1`），再经由 `arch_post_create_vcpus` 创建并初始化内核态 `KVM_DEV_TYPE_RISCV_AIA`（设置 `MODE`、`IDS=127`、`SRCS=96`、`HART_BITS=ceil(log2(N))`、APLIC 地址与全部 `N` 个 IMSIC 地址，最后触发 `CTRL_INIT`）。
2. **寄存器探测与 FDT 动态生成（`arch/riscv64/fdt.rs`）**：
   - 从 `vcpu[0]` 动态读取 `REG_TIMER_FREQ`、`REG_CONFIG_ISA`、`REG_CONFIG_SATP_MODE`、`ISA_EXT_*` 及缓存块大小（`zicbom`/`zicboz`）；若 `satp_mode` 探测失败或未知，保守回退至 `"riscv,sv39"`。
   - 生成包含 `/chosen`（`bootargs`、`stdout-path`、`rng-seed`、可选 `initrd`）、`/memory`、`/cpus`（`cpu@0..N-1` + `cpu-intc` + `/cpus/cpu-map/cluster0/core0..N-1`）、`/soc/imsics@28000000`（显式写入 `riscv,hart-index-bits`）、`/soc/aplic@c000000`、`/soc/serial@40001000` 以及按地址排序的 `/soc/virtio_mmio@*` 节点的完整 FDT，写入 DRAM 顶端。
3. **加载边界与传输层校验**：
   - 启动配置前强制校验最小 DRAM 空间、`fdt_bytes.len() <= FDT_MAX_SIZE`，以及可选 `initrd` 不与已加载内核映像重叠。
   - `riscv64` FDT 当前仅提供 Virtio-MMIO 传输，若显式开启 `--enable-pci`，VMM 会直接拒绝并返回明确错误而非静默丢失设备。
4. **直接内核引导寄存器约定**：
   - `vcpu[0]`：`pc = kernel_entry`，`a0 = 0`（boot hart ID），`a1 = fdt_addr`，`mp_state = RUNNABLE`。
   - `vcpu[1..N-1]`：`mp_state = STOPPED`（由 Guest 内核通过 SBI HSM 唤醒）。

---

## 5. 设备模型与事件驱动 I/O

- **NS16550A 串口**：复用 `vm-superio` 与 Firecracker `EventManager`（`epoll` 监听宿主机 `stdin`/FIFO 可读事件与 `buffer_ready_event_fd`）。
- **Virtio-MMIO 设备（`virtio-blk`、`virtio-net` 等）**：
  - **Guest → Host 通知路径**：注册 `KVM_IOEVENTFD` 监听 `MMIO_BASE + 0x50`（`QueueNotify`），Guest 写寄存器时内核 KVM `vcpu_insn.c` 直接唤醒宿主机 `eventfd`（避免用户态 `KVM_EXIT_MMIO` 往返），由 `epoll` 事件循环异步驱动独立块设备线程（`blk_worker`）与 TAP 网卡队列。
  - **Host → Guest 中断路径**：为规避 Linux 6.12 RISC-V KVM `irqfd` 边沿状态卡死问题（详见 [kernel-quirks-and-fixes.md](kernel-quirks-and-fixes.md)），`arch/riscv64/vm.rs` 通过 `RiscvIrqLine` 为每个 GSI 维护独立互斥锁，在串口 `EventFdTrigger` 与 Virtio-MMIO `IrqTrigger` 中原子化执行 `KVM_IRQ_LINE (1 → 0)` 电平脉冲，经 APLIC MSI 投递至目标 vCPU 的 IMSIC。
- **ACPI 低端内存隔离**：`riscv64` 仅通过 FDT 向 Guest 暴露设备，不激活或重放 `VMGenID` / `VMClock` 对 `0x8000_0000..0x8020_0000` 的内存写入，确保 Guest 低端活动页缓存和队列环不被覆写。

---

## 6. 虚拟机快照与 `MAP_PRIVATE` CoW 恢复

Firecracker `riscv64-port` 支持完整的全量快照与按需写时复制（CoW）恢复：

1. **暂停与保存（`PATCH /vm Paused` → `PUT /snapshot/create`）**：
   - 暂停全部 vCPU 线程，排空并校验 Virtio 块队列状态，保存串口与 Virtio 设备元数据，随后导出每个 vCPU 的 `mp_state` 与全量 `KVM_GET_REG_LIST` / `ONE_REG` 寄存器，最后导出 AIA 状态（APLIC `SOURCECFG`/`TARGET`/`SETIE`/`SETIP`/`GENMSI`/`DOMAINCFG` 与每核 64 位 IMSIC `EIDELIVERY`/`EITHRESHOLD`/`EIE`/`EIP`）。
   - 将 Guest 物理内存写入 `mem_file_path`，元数据写入 `snapshot_path`（1-vCPU 约 `4.4 KiB`，4-vCPU 约 `11.9 KiB`）。
2. **有序恢复与 CoW 映射（`PUT /snapshot/load`）**：
   - 使用 `mmap(MAP_PRIVATE)` 映射 `mem_file_path` 作为新 MicroVM 的 Guest 内存，实现零拷贝只读共享与写时复制隔离（backing 内存文件哈希保持 100% 不变）。
   - 创建全部 vCPU 与 AIA 后，按严格顺序恢复状态：
     1. vCPU `ONE_REG`（`CONFIG/ISA_EXT/SBI_EXT` → `CORE/CSR/FP/SBI_STATE` → `TIMER(FREQ → TIME → STATE → COMPARE)`）→ `mp_state`；
     2. AIA（每核 64 位偶索引 IMSIC → APLIC 路由与全局使能）；
     3. 设备与中断重建（串口、Virtio-MMIO、`KVM_IOEVENTFD`、`RiscvIrqLine` 绑定，并校验块队列 `used_ring` / `avail_ring` 一致性）。
   - 若以 `resume_vm=false` 加载，将 `REG_TIMER_TIME` 暂存于 `deferred_counters`，在后续 `PATCH /vm Resumed` 前重新写入，避免暂停期间虚拟时钟跳变导致 Guest RCU stall。

---

## 7. `MiniVMM` 原型与 `Firecracker riscv64-port` 对比

仓库同时保留了轻量教学原型 `MiniVMM` 与生产级移植 `Firecracker riscv64-port`，两者分工如下：

| 维度 | `MiniVMM`（轻量原型） | `Firecracker riscv64-port`（完整 VMM） |
|---|---|---|
| 代码定位 | ~650 行纯 Rust、零外部 crate 依赖，便于阅读最小 KVM 启动链路 | 基于上游 Firecracker `v1.20.0-dev` 的完整 RISC-V 后端移植 |
| 静态二进制体积 | `648 KiB` | `5.8 MiB` |
| 设备模型 | NS16550A 串口（单线程轮询） | NS16550A + Virtio-MMIO（`blk`/`net`/通用设备框架）+ `epoll` 事件驱动 |
| 多核 SMP | 单核 | 完整 SMP（1–N vCPU，已覆盖 3 核与 4 核回归） |
| 管理与安全隔离 | CLI 参数直接启动 | Unix Domain Socket REST API + 四线程默认严格 `seccompiler` BPF |
| 快照与恢复 | 不支持 | 完整 vCPU / AIA / 设备序列化 + `MAP_PRIVATE` CoW + 延迟时钟恢复 |
