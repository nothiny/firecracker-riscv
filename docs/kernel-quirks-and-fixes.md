# Linux 6.12 RISC-V KVM 特性、底层不变量与工程修复

本文档总结将 Firecracker 移植到 Linux 6.12 RISC-V KVM（以及非 root QEMU 嵌套实验栈）过程中遇到的底层内核行为差异、关键架构不变量与对应工程修复方案，作为后续维护和功能开发的参考。

---

## 核心底层不变量速览

| 领域 | 必须遵守的工程约束 | 关键代码位置 |
|---|---|---|
| **中断注入** | 使用每 GSI 独立互斥的 `KVM_IRQ_LINE (1 → 0)` 电平脉冲，不依赖未打补丁 Linux 6.12 的 `KVM_IRQFD` | `arch/riscv64/vm.rs`、`devices/legacy/mod.rs`、`devices/virtio/transport/mmio.rs` |
| **AIA 模式与属性** | 默认使用 `KVM_DEV_RISCV_AIA_MODE_EMUL`（`FC_RISCV_AIA_MODE=auto` 可切换）；APLIC 属性宽 `u32`，IMSIC 属性宽 `u64` 且 64 位仅偶索引有效 | `arch/riscv64/aia/{mod,regs}.rs` |
| **定时器恢复顺序** | `ONE_REG` 恢复严格保持 `CONFIG/ISA_EXT/SBI_EXT → CORE/CSR/FP/SBI_STATE → TIMER(FREQ → TIME → STATE → COMPARE) → mp_state`，跳过冗余 `TIMER_STATE=0` 写入并保留 `deferred_counters` | `arch/riscv64/regs.rs` |
| **低端内存隔离** | `riscv64` 仅使用 FDT，禁止向 `0x8000_0000..0x8020_0000` 激活或重放 `VMGenID` / `VMClock` 写入 | `device_manager/{mod,persist}.rs` |
| **设备与启动边界** | 显式拒绝 `--enable-pci`；校验 FDT 大小、最小 DRAM、initrd 与内核不重叠；恢复前校验 Virtio-blk 队列索引一致性 | `arch/riscv64/{mod,fdt}.rs`、`builder.rs`、`device_manager/pci_mngr.rs`、`devices/virtio/block/virtio/` |
| **安全沙箱** | 四类线程（`vmm`/`api`/`vcpu`/`blk_worker`）强制内嵌默认 `trap` seccomp BPF，禁止回退 `unimplemented.json` | `resources/seccomp/riscv64gc-unknown-linux-musl.json`、`src/firecracker/build.rs` |

---

## 1. 中断子系统：`KVM_IRQFD` 边沿卡死与并发脉冲互斥

### 现象与 Linux 6.12 内核根因
在未打补丁的 Linux 6.12.123 宿主机上通过 `KVM_IRQFD` 注入设备中断时，串口 `ttyS0` 等边沿中断设备在收到第 1 次中断后便不再响应后续中断，导致交互 Shell 或 I/O 卡死。追踪内核源码可见：

1. `virt/kvm/eventfd.c` 中 `irqfd_wakeup()` 收到 `eventfd` 信号时，会优先执行原子快速路径 `kvm_arch_set_irq_inatomic(e, kvm, KVM_USERSPACE_IRQ_SOURCE_ID, 1, false)`；只有返回 `-EWOULDBLOCK` 时才会调度工作队列 `irqfd_inject()` 在 `level=1` 后再拉低 `level=0`。
2. 在 `arch/riscv/kvm/vm.c:160` 中，`kvm_arch_set_irq_inatomic()` 对 `KVM_IRQ_ROUTING_IRQCHIP` 直接调用 `kvm_riscv_aia_aplic_inject(..., level=1)` 并返回 `0`，**跳过了拉低 `level=0` 的步骤**。
3. 在 `arch/riscv/kvm/aia_aplic.c` 中，边沿触发（`SM_EDGE_RISE`）要求 `APLIC_IRQ_STATE_INPUT` 从 `0` 跳变到 `1` 才会置位 `PENDING`。由于输入电平永久停留在 `1`，后续所有 `KVM_IRQFD` 信号均被静默丢弃。

### 修复方案与并发加固
- 在 `arch/riscv64/vm.rs` 实现 `RiscvIrqLine`，封装每个 GSI 独立的 `Mutex<()>`，通过 `RiscvIrqLine::pulse()` 原子串行化 `KVM_IRQ_LINE (level=1)` → `KVM_IRQ_LINE (level=0)` 上升沿脉冲。
- 串口（`devices/legacy/mod.rs::EventFdTrigger`）与所有 Virtio-MMIO 设备（`devices/virtio/transport/mmio.rs::IrqTrigger`）统一复用该机制：既无需修改宿主机内核，也避免了多队列 `virtio-blk` 或 `Vring` + `Config` 并发触发同一 GSI 时交错执行 `1 → 1 → 0 → 0` 导致第二个上升沿被 `aia_aplic.c` 丢弃的竞态。

---

## 2. 中断控制器 AIA：`MODE_AUTO` 多核 IPI 死锁与属性语义

### 2.1 QEMU TCG 下 `MODE_AUTO` 多核 IPI 丢失
启用 4 核 SMP（`vcpu_count=4`）时，在 `KVM_DEV_RISCV_AIA_MODE_AUTO` 下 Guest 虽可拉起全部 4 核，但在 `fork`/`exec` 等高频跨核 IPI 负载下会发生死锁（宿主机 `/proc/$PID/task/*/wchan` 显示部分 `fc_vcpu` 休眠于 `kvm_vcpu_block`，其余 `fc_vcpu` 自旋于 `csd_lock_wait` / `smp_call_function_many`）。

**根因**：在 QEMU `-machine virt,aia=aplic-imsic,aia-guests=4` 环境下，`MODE_AUTO` 会自动启用硬件加速模式（`HWACCEL`），将每个 Guest vCPU 的 IMSIC 页直接 G-stage 映射到宿主机的物理 VS-file。4 个 Guest vCPU 在 4 个 TCG 宿主机核间频繁迁移时，VS-file 动态迁移与 HGEI 投递存在竞态，导致跨 hart IMSIC IPI 丢失；强制回收时还会触发宿主机 `smp_call_function_many_cond <- imsic_vsfile_read` 警告。

**修复方案**：在 `arch/riscv64/aia/mod.rs` 将默认模式设为内核软件模拟 `KVM_DEV_RISCV_AIA_MODE_EMUL`：
1. 所有 IMSIC MMIO 写入与跨核 IPI 经由 `kvm_riscv_vcpu_aia_imsic_inject` + `swfile` + `kvm_vcpu_kick` 同步完成，彻底消除 IPI 丢失；
2. 兼容无硬件 VS-file（`aia-guests=0`）的 RISC-V 宿主机；
3. 全部 IMSIC 中断状态确定性保存在 `swfile` 中，快照保存与恢复更稳定。
同时保留环境变量 `FC_RISCV_AIA_MODE=auto`，供原生 RISC-V 物理服务器按需切换。

### 2.2 AIA 配置约束与 64 位 IMSIC 寄存器宽度
- **初始化参数约束**：`arch/riscv/kvm/aia_device.c` 要求 `nr_ids >= nr_sources`、`(nr_ids & 63) == 63`（对 96 路有线源取 `127`），且 `HART_BITS = ceil(log2(vcpu_count))`。
- **IMSIC 64 位宽与偶索引规则**：`aia_device.c:380` 中 `KVM_DEV_RISCV_AIA_GRP_IMSIC` 拷贝 `sizeof(unsigned long)`（64 位 `u64`，不同于 APLIC 的 32 位 `u32`）；且在 64 位内核中 `aia_imsic.c:341` 仅允许偶数索引访问 `EIP`/`EIE`（`0x80, 0x82, ...` / `0xc0, 0xc2, ...`），每个 64 位寄存器覆盖 64 个中断 ID。快照序列化按 `AiaAplicReg(u32)` 与 `AiaImsicReg(u64)` 精确建模。

---

## 3. 定时器快照恢复顺序与非 `Sstc` 宿主机限制

### Linux 6.12 `vcpu_timer.c` 行为分析
核对 `arch/riscv/kvm/vcpu_timer.c:222-242` 可发现两处快照恢复陷阱：

1. **写 `REG_TIMER_STATE = OFF` 返回 `-EINVAL`**：`kvm_riscv_vcpu_set_reg_timer()` 在 `reg_val == 0` 时调用 `kvm_riscv_vcpu_timer_cancel(t)`；而新建 vCPU 的 `t->next_set` 初始即为 `false`，`timer_cancel()` 直接返回 `-EINVAL`。
2. **写 `REG_TIMER_STATE = ON` 覆盖 `t->next_cycles`**：`vcpu_timer.c:235` 调用了 `kvm_riscv_vcpu_timer_next_event(vcpu, reg_val)`（传入状态值 `1` 而非已保存的 `t->next_cycles`），会覆盖之前写入的 `REG_TIMER_COMPARE`。

### 修复方案与宿主机要求
- 在 `arch/riscv64/regs.rs::restore_registers()` 中：
  1. 当保存的 `REG_TIMER_STATE == 0` 且目标 vCPU 当前已为 `0` 时跳过冗余写入；
  2. 强制将定时器恢复顺序固定为 `FREQ → TIME → STATE → COMPARE`（确保 `COMPARE` 在 `STATE` 之后写入），准确恢复 `t->next_cycles` 与 `vstimecmp`；
  3. 配合 `deferred_counters` 在延迟恢复（`resume_vm=false`）时于最终 `Resumed` 前重放 `REG_TIMER_TIME`，避免时钟跳变引发 Guest RCU stall。
- **非 `Sstc` 宿主机提示**：在不支持 `Sstc` 的宿主机上，向 `vcpu_timer.c` 写入 `REG_TIMER_STATE = ON` 会立即以 `ncycles=1` 启动 `hrtimer`；因此快照恢复要求 RISC-V 宿主机支持 `Sstc` 扩展，且 `restore_registers()` 在检测到缺失 `Sstc` 时会显式输出 `warn!` 日志。

---

## 4. 内存隔离：禁止 ACPI 设备覆写 Guest 低端 RAM

### 现象与根因
在四核持续写盘 + 快照暂停/恢复长稳测试（`SNAPSHOT_IO=1 ./tests/soak.sh`）中，曾出现恢复后首次同步磁盘即触发内核异常（`handle_page_fault` / `__filemap_get_folio`）或 `virtio_blk` 描述符链错误（`id 0 is not a head! / DescriptorChainTooShort`），同一故障快照可 15/15 稳定复现。

根因在于：
1. `arch/riscv64/layout.rs` 中 `SYSTEM_MEM_START = DRAM_MEM_START (0x8000_0000)`、`SYSTEM_MEM_SIZE = 2 MiB` 位于内核 `text_offset` 之前；FDT `/memory` 节点将整段 DRAM（含该 2 MiB 低端区域）作为**普通可分配物理内存**暴露给 Guest Linux。
2. 原先 `DeviceManager::attach_vmgenid_device` / `attach_vmclock_device` 与 `ACPIDeviceManager::restore` 仍会在 `riscv64` 上激活并重放 `VMGenID` / `VMClock`，直接向该 2 MiB 区域写入 ACPI 结构。
3. 当 Guest Linux 将页缓存（folio）或 Virtio 队列环分配到这 2 MiB 区域时，快照恢复期的重放写入会直接破坏活跃内核内存。

### 修复与验证
- 在 `device_manager/mod.rs` 与 `device_manager/persist.rs` 中，对 `riscv64` 保留元数据与 GSI 分配兼容，但**跳过 `VMGenID`/`VMClock` 的激活与恢复期内存写入**。
- 在 `src/vmm/tests/integration_tests.rs` 新增集成测试 `test_snapshot_preserves_ram_below_kernel`（将内核下方整段 2 MiB 填满 `0xa5`，快照并恢复后逐字节校验零改动）。
- 故障快照重放 **15/15 全部通过**，持续写盘 8 轮长稳测试（`SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh`）**8/8 全通过（969 s，0 故障）**。

---

## 5. 设备边界、队列校验与安全策略加固

- **Virtio 块设备快照队列一致性校验**：在 `devices/virtio/block/virtio/{persist.rs,worker.rs}` 增加暂停前队列排空记录与恢复时 `used_ring` / `avail_ring` 索引一致性校验；遇到损坏快照队列时 `PUT /snapshot/load` 立即返回 `HTTP 400` 拒绝恢复（已纳入 `tests/test-failures.sh` 的故障注入用例）。
- **显式拒绝 `--enable-pci`**：`riscv64` FDT 仅支持 Virtio-MMIO，在 `DeviceManager::create_virtio_devices`（`PciManagerError::UnsupportedArch`）与 `arch/riscv64/fdt.rs`（`FdtError::UnsupportedPci`）显式拒绝 `pci_enabled=true`，防止设备静默不可见。
- **FDT / initrd 内存边界与 `satp_mode` 保守回退**：在 `configure_system_for_boot` 中校验 `fdt_bytes.len() <= FDT_MAX_SIZE` 与最小 DRAM 空间，在 `builder.rs` 加载 initrd 前校验不与已加载内核映像重叠；`probe_cpu_info()` 在读取 `REG_CONFIG_SATP_MODE` 失败或未知时保守回退至 `"riscv,sv39"`。
- **四线程严格 Seccomp 白名单**：补齐 `riscv64gc-unknown-linux-musl.json` 并在 `src/firecracker/build.rs` 强制校验非空规则且禁止回退 `unimplemented.json`；详见 [seccomp.md](seccomp.md)。

---

## 6. 非 root 交叉构建与最小化 Guest 内核实践

- **静态 musl 链接**：Rust `riscv64gc-unknown-linux-musl` 默认动态链接，通过 `env.sh` 注入 `CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static"` 生成零动态库依赖的静态可执行文件。
- **用户态 `libseccomp 2.6.0` 与 `bindgen` 头文件**：`seccompiler` 依赖 `seccomp_export_bpf_mem`（`libseccomp >= 2.6.0`）；在非 root 前缀 `tools/prefix` 下自编译 `gperf 3.1` 与 `libseccomp 2.6.0`，在 `seccompiler/build.rs` 注入链接路径，并通过 `BINDGEN_EXTRA_CLANG_ARGS_riscv64gc_unknown_linux_musl` 指向 Bootlin musl sysroot。
- **`allnoconfig` 白名单 Guest 内核**：`guest/build-guest-kernel.sh` 基于 `allnoconfig` 仅勾选 6 组必要能力（RISC-V 核心/SMP/FPU/Sstc、AIA、NS16550A/SBI 串口、ELF/基础文件系统、Virtio-MMIO 磁盘/随机源、最小 IPv4 Virtio-net），将 `guest-Image` 从常规 `defconfig` 的 ~25 MiB 压缩至 **5.1 MiB**，显著降低冷启动时间与常驻内存足迹。
