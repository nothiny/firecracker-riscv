# Firecracker on RISC-V 技术架构文档

本文档系统阐述 **Firecracker on RISC-V** 从硬件虚拟化扩展（RISC-V H-Extension & AIA）、Linux 6.12 KVM 内核子系统，到用户态 VMM（`MiniVMM` 与 `Firecracker riscv64-port`）的完整技术栈与工程设计。

---

## 1. 端到端系统分层

在缺少原生 RISC-V H-Extension 物理服务器的情况下，项目构建了一套完全可复现、零 `sudo` 权限的双层实验栈：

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

当迁移至支持 **H-Extension + AIA** 的真实 RISC-V 物理服务器时，只需去掉最外层 QEMU，直接运行同一份静态编译的 `firecracker`（`riscv64gc-unknown-linux-musl`）与 `guest-Image` 即可。

---

## 2. RISC-V 硬件虚拟化核心机制

### 2.1 特权级与两阶段地址翻译（H-Extension）
- **HS-mode（Hypervisor-extended Supervisor）**：运行宿主机 Linux KVM 内核，通过 `hgatp` 寄存器控制 **G-stage**（Guest Physical Address → Host Physical Address）页表翻译。
- **VS-mode（Virtual Supervisor）与 VU-mode（Virtual User）**：运行 Guest Linux 内核与用户态进程。Guest 内核通过 `vsatp` 控制 **VS-stage**（Guest Virtual Address → Guest Physical Address）翻译。
- 宿主机 KVM 在执行 `KVM_RUN` 时通过 `sret` 切入 VS-mode；当 Guest 访问未映射的 MMIO 地址、触发 `ecall`（SBI 调用）或外部中断到达时，硬件自动陷入 HS-mode 交由 KVM 处理或返回用户态 VMM。

### 2.2 SBI v2.0 固件接口虚拟化
与 x86 依赖 BIOS/ACPI 不同，RISC-V 虚拟机通过 **SBI（Supervisor Binary Interface）** 与 Hypervisor 交互。Linux 6.12 KVM 在内核态直接模拟了核心 SBI v2.0 扩展，无需用户态加载 OpenSBI：
- **TIME（0x54494D45）& Sstc**：结合硬件 `vstimecmp`（`Sstc` 扩展）为每个 vCPU 提供独立的 10 MHz 时钟中断。
- **HSM（0x48534D）**：管理多核启动。`vcpu[0]` 初始处于 `KVM_MP_STATE_RUNNABLE`，`vcpu[1..N-1]` 处于 `KVM_MP_STATE_STOPPED`；Guest Linux 内核启动过程中在 `vcpu[0]` 上调用 `sbi_hart_start(hartid, start_addr, opaque)`，KVM 在内核态复位目标 vCPU 上下文并唤醒其等待线程。
- **IPI（0x735049）& RFENCE（0x52464E43）**：核间中断与跨核 TLB/指令缓存刷新。
- **SRST（0x53525354）**：Guest 执行 `poweroff` 时发出 `SBI_SRST_RESET_TYPE_SHUTDOWN`，KVM 转换为 `KVM_EXIT_SYSTEM_EVENT (KVM_SYSTEM_EVENT_SHUTDOWN)` 返回 Firecracker，VMM 干净回收全部 vCPU 线程并以退出码 `0` 退出。

### 2.3 中断架构：AIA（APLIC + IMSIC）
RISC-V 新一代高级中断架构（AIA）将有线中断路由与每核 MSI 投递解耦：
- **APLIC（Advanced Platform-Level Interrupt Controller）**：接收外部设备（UART 16550A、Virtio-MMIO）的有线中断源（本实现配置 `96` 路有线源，GSI `1..96`），以 **MSI 转发模式** 将中断路由至目标 hart 的 IMSIC 寄存器页。
- **IMSIC（Incoming MSI Controller）**：每个 hart 拥有独立的 4 KiB 中断文件页（`IMSIC_BASE + hart_id * 0x1000`），提供每核 `127` 个中断 ID（满足 KVM 约束 `nr_ids >= nr_sources` 且 `(nr_ids & 63) == 63`），统一承接 APLIC 转发的设备中断与核间中断（IPI）。

---

## 3. Guest 物理地址空间布局

Firecracker `arch/riscv64/layout.rs` 定义了简洁、无冲突的 64 位 Guest 物理地址映射：

| 物理地址范围 | 大小 | 用途 |
|---|---|---|
| `0x0c00_0000 – 0x0c00_3fff` | 16 KiB | **APLIC**（MSI 转发模式，96 路中断源） |
| `0x2800_0000 – 0x2800_0fff + (2^hart_bits - 1)*0x1000` | `4 KiB × 2^hart_bits` | **IMSIC**（每 hart 独立 4 KiB MSI 中断文件） |
| `0x4000_0000 – 0x4000_0fff` | 4 KiB | BootTimer 伪设备 MMIO |
| `0x4000_1000 – 0x4000_1fff` | 4 KiB | **NS16550A** 串口控制台（`ttyS0` / `earlycon`） |
| `0x4000_2000 – 0x7fff_ffff` | ~1 GiB | **Virtio-MMIO** 设备槽位（每设备 4 KiB，`virtio-blk`、`virtio-net` 等） |
| `0x8000_0000 – 0x801f_ffff` | 2 MiB | 系统保留区（`DRAM_MEM_START`） |
| `0x8020_0000 + text_offset (0x8040_0000)` | ~5.1 MiB | **Guest Linux `Image`**（由 `linux-loader` PE 加载器加载） |
| `DRAM_TOP - 2 MiB` | 最大 2 MiB | **动态生成的 FDT（Device Tree Blob）** |
| `FDT_ADDR - align_up(initrd_size)` | 按需 | 可选 `initramfs` 加载区（Phase 4 兼容，Phase 5+ 直接从 `vda` 引导） |

---

## 4. 启动链路与动态 FDT 生成

1. **vCPU 创建与 AIA 初始化顺序**：
   - `KvmVm::create_vcpus(vcpu_count)` 先创建全部 `vcpu_count` 个 vCPU（hart `0..N-1`），再通过 `arch_post_create_vcpus` 创建并初始化内核态 `KVM_DEV_TYPE_RISCV_AIA`（设置 `MODE`、`IDS=127`、`SRCS=96`、`HART_BITS=ceil(log2(N))`、APLIC 地址与全部 `N` 个 IMSIC 地址，最后触发 `CTRL_INIT`）。
2. **寄存器探测与 FDT 动态生成（`arch/riscv64/fdt.rs`）**：
   - 从 `vcpu[0]` 动态读取 `REG_TIMER_FREQ`、`REG_CONFIG_ISA`、`REG_CONFIG_SATP_MODE`、`ISA_EXT_*` 及缓存块大小（`zicbom`/`zicboz`）。
   - 生成包含 `/chosen`（`bootargs`、`stdout-path`、`rng-seed`、可选 `initrd`）、`/memory`、`/cpus`（`cpu@0..N-1` + `cpu-intc` + `/cpus/cpu-map/cluster0/core0..N-1`）、`/soc/imsics@28000000`（含显式 `riscv,hart-index-bits`）、`/soc/aplic@c000000`、`/soc/serial@40001000` 以及按地址排序的 `/soc/virtio_mmio@*` 节点的完整 FDT，写入 DRAM 顶端。
3. **直接内核引导寄存器约定**：
   - `vcpu[0]`：`pc = kernel_entry`，`a0 = 0`（boot hart ID），`a1 = fdt_addr`，`mp_state = RUNNABLE`。
   - `vcpu[1..N-1]`：`mp_state = STOPPED`（由 Guest 内核经 SBI HSM 唤醒）。

---

## 5. 设备模型与事件驱动 I/O

- **NS16550A 串口**：复用 `vm-superio` + Firecracker `EventManager`（`epoll` 监听宿主机 `stdin`/FIFO 可读事件与 `buffer_ready_event_fd`）。
- **Virtio-MMIO 设备（`virtio-blk`、`virtio-net`）**：
  - **Guest → Host 通知路径**：注册 `KVM_IOEVENTFD` 监听 `MMIO_BASE + 0x50`（`QueueNotify`），Guest 写寄存器时内核 KVM `vcpu_insn.c` 直接唤醒宿主机 `eventfd`（免除用户态 `KVM_EXIT_MMIO` 往返），由 `epoll` 事件循环异步处理磁盘（独立 `blk_worker` 线程）与 TAP 网卡队列。
  - **Host → Guest 中断路径**：针对 Linux 6.12 RISC-V KVM `irqfd` 边沿状态卡死缺陷（详见 [kernel-quirks-and-fixes.md](kernel-quirks-and-fixes.md)），在 `EventFdTrigger` 与 `IrqTrigger` 中通过 `KVM_IRQ_LINE(1 → 0)` 显式产生上升沿脉冲，经 APLIC MSI 投递至目标 vCPU 的 IMSIC。

---

## 6. 虚拟机快照与 `MAP_PRIVATE` CoW 恢复

Firecracker `riscv64-port` 实现了完整的全量快照与按需 CoW 恢复链路：

1. **暂停与保存（`PATCH /vm Paused` → `PUT /snapshot/create`）**：
   - 暂停全部 vCPU 线程，先保存设备状态（`ns16550a` 寄存器、Virtio 队列索引/特性/后端配置），再导出每个 vCPU 的 `mp_state` 与全部 `KVM_GET_REG_LIST` / `ONE_REG` 寄存器，最后导出 AIA 状态（APLIC 全部 `SOURCECFG`/`TARGET`/`SETIE`/`SETIP`/`GENMSI`/`DOMAINCFG` 与每核 64 位 IMSIC `EIDELIVERY`/`EITHRESHOLD`/`EIE`/`EIP`）。
   - 将 Guest 物理内存写入 `mem_file_path`，元数据写入 `snapshot_path`（1-vCPU 约 `4.4 KiB`，4-vCPU 约 `11.9 KiB`）。
2. **有序恢复与 CoW 映射（`PUT /snapshot/load`）**：
   - 使用 `mmap(MAP_PRIVATE)` 映射 `mem_file_path` 作为新 MicroVM 的 Guest 内存，实现零拷贝只读共享与写时复制隔离（ backing 内存文件哈希保持 100% 不变）。
   - 创建全部 vCPU 与 AIA 后，按严格顺序恢复：
     1. vCPU `ONE_REG`（`CONFIG/ISA_EXT/SBI_EXT` → `CORE/CSR/FP/SBI_STATE` → `TIMER(FREQ → TIME → STATE → COMPARE)`）→ `mp_state`；
     2. AIA（每核 64 位 IMSIC → APLIC 路由与全局使能）；
     3. 设备与中断重建（串口、Virtio-MMIO、`KVM_IOEVENTFD`、`KVM_IRQ_LINE` 绑定）。
   - 若以 `resume_vm=false` 加载，将 `REG_TIMER_TIME` 暂存于 `deferred_counters`，在后续 `PATCH /vm Resumed` 前重新写入，避免暂停期间虚拟时钟跳变导致 Guest RCU stall。

---

## 7. MiniVMM 原型与 Firecracker 移植对比

| 维度 | MiniVMM（Phase 2 原型） | Firecracker `riscv64-port`（Phase 3–7） |
|---|---|---|
| 代码规模 | ~650 行纯 Rust，零外部 crate 依赖 | 基于上游 v1.20.0-dev，37 文件净增 ~2,075 行 |
| 静态二进制体积 | `648 KiB` | `5.8 MiB` |
| 设备模型 | NS16550A 串口（轮询/单线程） | NS16550A + Virtio-MMIO（`blk`/`net`/完整设备框架）+ `epoll` 事件驱动 |
| 多核 SMP | 单核（学习原型） | 完整 SMP（1–N vCPU，已验收 3 核与 4 核） |
| 管理接口 | CLI 参数直接启动 | REST API over Unix Domain Socket + `seccompiler` BPF |
| 快照与恢复 | 不支持 | 完整 vCPU/AIA/设备序列化 + `MAP_PRIVATE` CoW + 延迟时钟恢复 |
