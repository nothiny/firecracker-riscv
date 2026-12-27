# RISC-V KVM 移植关键问题与根因分析

在将 Firecracker 移植到 Linux 6.12 RISC-V KVM（及非 root QEMU 嵌套实验环境）的过程中，我们定位并解决了 5 个极具代表性的底层内核与系统工程问题。本文档记录每个问题的现象、内核源码根因及最终修复方案。

---

## 问题 1：Linux 6.12 RISC-V KVM `KVM_IRQFD` 中断“只触发一次即卡死”

### 现象
Phase 4 首次通过 Firecracker 引导 Guest Linux 时，串口 `ttyS0` 在收到第 1 次中断后彻底收不到后续输入/输出中断，导致交互 Shell 卡死。

### 内核源码根因
追踪 Linux 6.12.123 内核源码：
1. `virt/kvm/eventfd.c` 中 `irqfd_wakeup()` 在收到 `eventfd` 信号时，会先尝试原子快速路径 `kvm_arch_set_irq_inatomic(e, kvm, KVM_USERSPACE_IRQ_SOURCE_ID, 1, false)`；只有返回 `-EWOULDBLOCK` 时才会调度工作队列 `irqfd_inject()` 来执行 `level=1` 后再拉低 `level=0`。
2. 然而在 `arch/riscv/kvm/vm.c:160` 中，`kvm_arch_set_irq_inatomic()` 对 `KVM_IRQ_ROUTING_IRQCHIP` 直接调用 `kvm_riscv_aia_aplic_inject(..., level=1)` 并返回 `0`，**完全跳过了 `irqfd_inject()` 拉低 `level=0` 的步骤**。
3. 在 `arch/riscv/kvm/aia_aplic.c` 中，边沿触发（`SM_EDGE_RISE`）要求 `APLIC_IRQ_STATE_INPUT` 从 `0` 跳变到 `1` 才置位 `PENDING`。由于 `INPUT` 永远卡在 `1`，后续所有 `KVM_IRQFD` 触发均被静默丢弃。

### 修复方案
在 `arch/riscv64/vm.rs` 实现 `pulse_irq_line(vm_fd, gsi)`，通过 `KVM_IRQ_LINE` 显式依次执行 `level=1` 与 `level=0` 脉冲，并接入 `devices/legacy/mod.rs`（`EventFdTrigger`，串口）与 `devices/virtio/transport/mmio.rs`（`IrqTrigger`，所有 Virtio-MMIO 设备）。该方案在不修改宿主机内核的前提下完全兼容未打补丁的 Linux 6.12+ 宿主机。

---

## 问题 2：QEMU TCG + Linux 6.12 KVM AIA `MODE_AUTO` 多核 IPI 唤醒丢失死锁

### 现象
Phase 6 启用 4 核 SMP（`vcpu_count=4`）后，Guest 能成功拉起全部 4 核，但在执行 `fork`/`exec` 等频繁触发跨核 IPI 的操作时发生死锁。在宿主机检查 Firecracker 线程状态（`/proc/$PID/task/*/wchan`）：
- `fc_vcpu 0/1` 休眠于 `kvm_vcpu_block`（等待唤醒）；
- `fc_vcpu 2/3` 处于运行态（`wchan=0`）并持续 100% 占用 CPU（自旋等待 `csd_lock_wait` / `smp_call_function_many` 应答）。

### 根因分析
- `KVM_DEV_RISCV_AIA_MODE_AUTO` 在 QEMU `-machine virt,aia=aplic-imsic,aia-guests=4` 环境下自动启用硬件加速模式（`HWACCEL`），将每个 Guest vCPU 的 IMSIC 页直接 G-stage 映射到宿主机的物理 VS-file。
- 在 4 个 Guest vCPU 频繁在 4 个 QEMU TCG 宿主机核间迁移时，VS-file 动态迁移与 HGEI 投递存在竞态，导致跨 hart IMSIC IPI 丢失；同时在强制回收时还会触发宿主机 `smp_call_function_many_cond <- imsic_vsfile_read` 警告。

### 修复方案
在 `arch/riscv64/aia/mod.rs` 中将默认模式设为内核软件模拟 `KVM_DEV_RISCV_AIA_MODE_EMUL`：
1. 所有 IMSIC MMIO 写入与跨核 IPI 均通过 `kvm_riscv_vcpu_aia_imsic_inject` + `swfile` + `kvm_vcpu_kick` 同步完成，彻底消除 IPI 丢失；
2. 兼容 `aia-guests=0`（无硬件 VS-file）的 RISC-V 宿主机；
3. 全部 IMSIC 中断状态确定性地保存在 `swfile` 中，使 Phase 7 快照保存/恢复更加稳定。
同时保留 `FC_RISCV_AIA_MODE=auto` 环境变量供物理 RISC-V 服务器按需切换。

---

## 问题 3：Linux 6.12 `vcpu_timer.c` 快照恢复的两处定时器陷阱

### 现象与根因
在 Phase 7 实现 `ONE_REG` 快照恢复时，核对 `arch/riscv/kvm/vcpu_timer.c:222-242` 发现两处关键行为：
1. **写 `REG_TIMER_STATE = OFF` 返回 `-EINVAL`**：`kvm_riscv_vcpu_set_reg_timer()` 在 `reg_val == 0` 时调用 `kvm_riscv_vcpu_timer_cancel(t)`；而新建 vCPU 的 `t->next_set` 初始即为 `false`，`timer_cancel()` 直接返回 `-EINVAL`。
2. **写 `REG_TIMER_STATE = ON` 覆盖 `t->next_cycles`**：`vcpu_timer.c:235` 调用了 `kvm_riscv_vcpu_timer_next_event(vcpu, reg_val)`（传入了状态值 `1` 而非 `t->next_cycles`），导致先前写入的 `REG_TIMER_COMPARE` 被改写为 `1`。

### 修复方案
在 `arch/riscv64/regs.rs::restore_registers()` 中：
1. 当保存的 `REG_TIMER_STATE == 0` 且目标 vCPU 当前已为 `0` 时跳过冗余写入；
2. 强制将定时器恢复顺序固定为 `FREQ → TIME → STATE → COMPARE`（将 `COMPARE` 放在 `STATE` 之后），确保 `t->next_cycles` 与 `vstimecmp` 恢复为精确的截止时间。

---

## 问题 4：KVM AIA 约束与 IMSIC 64 位属性语义

1. **AIA `nr_ids` 与 `hart_bits` 约束（Phase 4）**：`arch/riscv/kvm/aia_device.c` 要求 `nr_ids >= nr_sources`、`(nr_ids & 63) == 63`（对 96 路有线源取 `127`），且 `HART_BITS = ceil(log2(vcpu_count))`。
2. **IMSIC 属性 64 位宽与偶索引规则（Phase 7）**：`aia_device.c:380` 中 `KVM_DEV_RISCV_AIA_GRP_IMSIC` 拷贝 `sizeof(unsigned long)`（64 位 `u64`，不同于 APLIC 的 32 位 `u32`）；且在 64 位内核中 `aia_imsic.c:341` 仅允许偶数索引访问 `EIP`/`EIE`（`0x80, 0x82, ...` / `0xc0, 0xc2, ...`），每个 64 位寄存器覆盖 64 个中断 ID。按此精确建模 `AiaAplicReg(u32)` 与 `AiaImsicReg(u64)` 后，单核及 4 核快照恢复一次通过。

---

## 问题 5：非 root 交叉构建与最小化 Guest 内核工程实践

- **Rust `riscv64gc-unknown-linux-musl` 默认动态链接**：通过 `env.sh` 注入 `CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static"` 生成零动态库依赖的静态 ELF。
- **`seccompiler` 依赖 `libseccomp 2.6.0`（`seccomp_export_bpf_mem`）与 `bindgen` 头文件**：在非 root 前缀 `tools/prefix` 中自编译 `gperf 3.1` + `libseccomp 2.6.0`，在 `seccompiler/build.rs` 注入链接路径，并通过 `BINDGEN_EXTRA_CLANG_ARGS_riscv64gc_unknown_linux_musl` 指向 Bootlin musl sysroot。
- **`allnoconfig` 白名单 Guest 内核**：仅保留 6 组最小能力（RISC-V 核心/SMP/FPU/Sstc、AIA、NS16550A/SBI 串口、ELF/基础文件系统、Virtio-MMIO 磁盘/随机源、最小 IPv4 Virtio-net），将 `guest-Image` 从常规 `defconfig` 的 ~25 MiB 压缩至 **5.1 MiB**，Phase 2–8 全程一次编译、零返工复用。

---

## 问题 6：RISC-V 快照恢复时 ACPI 设备（VMGenID / VMClock）覆写 Guest 低端活动内存

### 现象
在四核持续写盘 + 快照暂停/恢复稳定性测试（`SNAPSHOT_IO=1 ./tests/soak.sh`）的第 3 轮中，Guest 在恢复后首次同步磁盘时发生内核异常（`handle_page_fault` / `__filemap_get_folio`）或 `virtio_blk` 描述符链错误（`id 0 is not a head! / DescriptorChainTooShort`）。提取出故障快照反复重放，旧版二进制 **15/15 全部复现崩溃**。

### 根因分析
1. 在 `arch/riscv64/layout.rs` 中，`SYSTEM_MEM_START = DRAM_MEM_START (0x8000_0000)`、`SYSTEM_MEM_SIZE = 2 MiB` 对应 Linux RISC-V `text_offset` 之前的区域；FDT 的 `/memory` 节点将整段 DRAM（含 `0x8000_0000..0x8020_0000`）作为**普通可分配物理内存**暴露给 Guest Linux。
2. 然而 `DeviceManager::attach_vmgenid_device` / `attach_vmclock_device` 与 `ACPIDeviceManager::restore` 在 `riscv64` 上仍执行了 `activate_vmgenid` / `do_post_restore_vmgenid` 与 `activate_vmclock` / `do_post_restore_vmclock`，将 ACPI 设备的结构数据直接写入 `SYSTEM_MEM_START` 分配的 Guest 物理地址中。
3. 当 Guest Linux 恰好把内核页缓存（folio）或 Virtio 队列环分配在这 2 MiB 低端内存时，快照恢复阶段对 ACPI 结构的重放写入便会直接踩坏活跃内核内存。

### 修复与验证
- 在 `device_manager/mod.rs` 与 `device_manager/persist.rs` 中，对 `riscv64` 保留元数据与 GSI 分配兼容，但**跳过 `VMGenID`/`VMClock` 的激活与恢复期内存写入**；
- 在 `src/vmm/tests/integration_tests.rs` 新增集成测试 `test_snapshot_preserves_ram_below_kernel`（将内核下方整段 2 MiB 填满 `0xa5`，暂停快照并恢复后逐字节校验零修改）；
- 用同一份故障现场重放 **15/15 全部通过**，并在持续写盘 8 轮稳定性测试（`SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh`）中 **8/8 全通过（969s，0 故障）**。

---

## 问题 7：Virtio 块设备快照队列校验与 RISC-V 严格 seccomp 策略补齐

1. **Virtio 块队列一致性校验**：在 `devices/virtio/block/virtio/{persist.rs,worker.rs}` 增加暂停前队列排空记录与恢复时 `used_ring` / `avail_ring` 索引一致性校验；损坏快照队列时 `PUT /snapshot/load` 立即返回 `HTTP 400` 拒绝恢复（已纳入 `tests/test-failures.sh` 的 `ring` 故障注入用例）。
2. **RISC-V 默认严格 seccomp 策略**：补齐 `firecracker/resources/seccomp/riscv64gc-unknown-linux-musl.json`（覆盖 `vmm`、`api`、`vcpu`、`blk_worker` 四类线程，`default_action: "trap"` 拒绝未授权调用），在 `src/firecracker/build.rs` 强制校验非空规则且禁止静默回退 `unimplemented.json`；详见 [seccomp.md](seccomp.md)。

---

## 问题 8：静态审计加固（`pulse_irq_line` 并发互斥、PCI 显式拦截、FDT/initrd 边界与非 `Sstc` 提示）

1. **多队列/并发 `KVM_IRQ_LINE (1 → 0)` 竞态修复**：`arch/riscv64/vm.rs` 引入 `RiscvIrqLine` 封装每 GSI 独立 `Mutex<()>`，串口（`EventFdTrigger`）与所有 Virtio-MMIO（`IrqTrigger`）统一通过 `RiscvIrqLine::pulse()` 原子串行化 `1 → 0` 电平脉冲，避免多队列 `virtio-blk` 或 `Vring` + `Config` 并发触发时被 `aia_aplic.c` 静默丢弃上升沿。
2. **`--enable-pci` 显式拒绝**：`riscv64` FDT 当前仅支持 Virtio-MMIO，在 `DeviceManager::create_virtio_devices`（`PciManagerError::UnsupportedArch`）与 `arch/riscv64/fdt.rs`（`FdtError::UnsupportedPci`）显式拒绝 `pci_enabled=true`，避免设备在 Guest 中静默不可见。
3. **FDT / initrd 内存边界与 `satp_mode` 保守回退**：在 `configure_system_for_boot` 中校验 `fdt_bytes.len() <= FDT_MAX_SIZE` 与最小 DRAM 空间，在 `builder.rs` 加载 initrd 前校验不与已加载内核重叠；`probe_cpu_info()` 在读取 `REG_CONFIG_SATP_MODE` 失败或未知时保守回退至 `"riscv,sv39"`。
4. **非 `Sstc` 宿主机定时器恢复限制**：Linux 6.12 `vcpu_timer.c` 中写 `REG_TIMER_STATE=ON` 会在无 `Sstc` 的宿主机上立即以 `ncycles=1` 启动 `hrtimer`，快照恢复需运行在支持 `Sstc` 的 RISC-V 宿主机上；`restore_registers()` 检测到无 `Sstc` 时显式打印 `warn!` 提示。
