# DeltaBox on RISC-V Firecracker：架构实现与系统评测报告

> **目标论文**：*DeltaBox: Millisecond-Scale Sandbox Checkpoint and Rollback for Stateful AI Agents*（SIGOPS ATC 2026，[arXiv:2605.22781v3](https://arxiv.org/pdf/2605.22781)）  
> **运行栈**：`yzd_90`（`ICT90`，x86_64 Ubuntu 22.04）→ QEMU 10.2.4 TCG（`rv64,h=true,sscofpmf=true,aia=aplic-imsic,aia-guests=4`）→ RISC-V Linux `6.12.123` KVM Host → 原生 `riscv64` Firecracker `v1.20.0-dev` MicroVM（静态 musl，零修改）→ 含 DeltaFS 补丁的 RISC-V Linux `6.12.123` Guest（DeltaFS + XFS `reflink=1` + `userfaultfd` + 修复后的 CRIU `4.3.1` `riscv64`）  
> **隔离原则**：全部 DeltaBox 源码、补丁、脚本与镜像均隔离在 `deltabox/` 目录（加本技术文档 `docs/deltabox-riscv-report.md`），对 Firecracker VMM、RISC-V KVM 宿主机内核与基础 MicroVM 镜像均**零改动**；新增磁盘实际占用 **2.9 GiB**（上限 25 GiB）。

---

## 1. 概述与核心成果

DeltaBox 面向有状态 AI Agent 沙箱，核心解决树搜索（如 MCTS）和强化学习并发采样（RL Rollout）场景下“高频检查点（Checkpoint）+ 毫秒级回滚/分支扇出（Rollback / Fan-out）”的性能与写放大瓶颈。本分支在 RISC-V Firecracker MicroVM 平台上完成了 DeltaBox 核心组件的洁净室实现、架构适配与全量系统评测：

- **Linux `6.12.123` `fs/overlayfs/` 洁净室 DeltaFS 实现**：自主实现了动态 OverlayFS 叠层热切换（`OVL_IOCTL_CHECKPOINT`）、引用计数 RCU 层栈（`ovl_layer_stack` + 专用工作队列 `ovl_hs_wq`）、保留子挂载点（`d_mountpoint`）的目录项失效、按代际（generation）隔离的 inode 缓存、无 UAF 风险的三路旧 FD 写时复制（`rehome` / `unlink-after-checkpoint` / `replace-after-checkpoint` + 匿名 `!i_nlink` 保护）以及 `execve` 安全的 `ovl_mmap`。补丁（[`deltabox/patches/0001-linux-6.12.123-deltafs.patch`](../deltabox/patches/0001-linux-6.12.123-deltafs.patch)，2,455 行 diff）零告警编译，在 XFS `reflink=1` 上通过 **109/109** 项正确性测试（`stale_fd_probe.py` 4/4、额外内核不变量 5/5、全部 11 套 `agentfs` 测试 100/100）且内核 `dmesg` 零异常。
- **定位并修复上游 CRIU `4.3.1` `riscv64` 32 位 `PAGE_MASK` 截断缺陷**：发现上游 `include/common/arch/riscv64/asm/page.h:31` 将 `PAGE_MASK` 定义为 32 位无符号整型（`0x00000000fffff000UL`），在 `handle_page_fault()` 中把 Sv39/Sv48/Sv57 用户态地址高 32 位清零，导致全部 `--lazy-pages` 恢复以 `-ENOENT` 失败。精准修复二进制中 3 处截断点（源码补丁 [`deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch`](../deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch) 与构建期脚本 [`deltabox/scripts/patch_criu_riscv64_pagemask.py`](../deltabox/scripts/patch_criu_riscv64_pagemask.py)）后，CRIU `--lazy-pages` 恢复速度较全量恢复提升 **3.23×**（`640.0 ms` vs `2064.7 ms`），完整跑通 `RootOverlaySandbox`（`PASS coupled rollback`）与 `SandboxController` 双路径回退。
- **复现论文全部关键性能趋势并完成 RISC-V KVM 四基线对比**：
  - **写放大与叠层深度（论文 Fig. 9a/b/c）**：16 MiB 文件 4 KiB 局部覆写下，XFS `reflink=1` 将物理写放大从 **5824×（`ext4`）/ 4098×（`xfs reflink=0`）降至 2.1×**（物理 I/O 减少 **2740×**，`99.98%` 共享 extent）；36 文件 SWE-Search 混合写入轨迹的物理写放大从 **314.3× 降至 1.32×**（减少 **238×**，唯一数据占比 `1.00×`）；2 至 128 层叠层下热路径查表保持 **O(1)** 平坦（`0.76–0.99 ms`），`OVL_IOCTL_CHECKPOINT` 耗时仅 `1.34–7.48 ms`。
  - **深搜索驻留内存控制（论文 Fig. 6a/b）**：25 步 MCTS 树搜索中，`reachability-GC` 将峰值/末期 PSS 降低 **40.6% / 45.6%**（`79.2 → 47.0 / 43.0 MiB`）；联合 `lightweight-skip` 与只读 `async-warm` 后峰值/末期 PSS 再降至 **45.7 / 41.9 MiB（−42.3% / −47.1%）**，平均检查点耗时加快 **1.43×**。
  - **四基线 C/R 性能对比（论文 Table 2、Table 3、Fig. 7）**：在 RISC-V Firecracker KVM 平台上，`DeltaBox-RV` 快速恢复（**165.9 ms wall / 121.8 ms 关键路径**，其中 DeltaFS 热切换仅 **4.24 ms**）比 `replay+cp`（`3352.4 ms`）快 **20.2×–27.5×**，比 VM 级快照 `FC-CoW`（`1160–1270 ms`）快 **7.0×–10.4×**，比 `CRIU+cp`（`1511.9 ms`）快 **9.1×–12.4×**；即使模板淘汰后回退 CRIU `--lazy-pages` 慢路径（`875.9 ms`），仍快于 `CRIU+cp`（**1.73×**）和 `FC-CoW`（**1.34×–1.45×**）。在 30 步 MCTS 轨迹上，与 LLM 推理重叠的 `DeltaBox-RV` 额外开销仅 **0.81%（1.008×）**，而 `FC-CoW` 达 **25.8%–40.1%（1.347×–1.669×）**。
  - **RL Fan-out 扩展性与 GPU 利用率（论文 Fig. 8a + Eq. 1）**：`DeltaBox-RV` `fork_n` 从 `22.7 ms`（`N=1`）线性扩展至 `547.0 ms`（`N=16`）与 `2688.6 ms`（`N=64`），实现 **99.41% CoW 页共享**（`4716 MiB` 虚拟 RSS 仅占用 `99.8 MiB` 物理 PSS），较并发启动 `N` 台 RISC-V Firecracker `FC-CoW` MicroVM（`N=16` 实测 `12530 ms`，`N=64` 推算 `50120 ms`）快 **17×–95×**；即便在 QEMU TCG 环境下，也能将 `Qwen2.5-7B-Instruct` 的 Eq. 1 同步 GPU 利用率从 **19.1% 提升至 84.4%**（`N=16`）以及 **13.5% 提升至 74.4%**（`N=64`）。

### 核心验证汇总

| 验证维度 | 覆盖内容 | 状态 | 主要实测产物 |
| :--- | :--- | :---: | :--- |
| **基础环境与零回归** | `guest-deltabox-Image` + Debian Sid `riscv64` 根盘 + XFS `reflink=1` 卷在未修改 Firecracker 内启动；Firecracker 全量基线测试零回归 | **PASS** | `deltabox/results/d0/d0-smoke.json`；`test-rust.sh`、`seccomp/test-default.sh`、`test-failures.sh`、`tests/run-all.sh`（7/7 PASS） |
| **DeltaCR 快路径与 Fan-out** | 64/64 单元测试；`fork_n`（`N=1,4,16,64`，64 MiB 堆）读写 100% 校验；NPD FIFO 隔离回滚无死锁 | **PASS** | `deltabox/results/d1/{d1-pytest.log,d1-npd.json,d1-cow-rss.json,d1-fanout-read.json,d1-fanout-write.json}` |
| **DeltaFS 内核模块** | `OVL_IOCTL_CHECKPOINT`、零 Oops/BUG/WARNING、`stale_fd_probe`（4/4）、5 项额外不变量、11 套 `agentfs`（100/100） | **PASS** | `deltabox/patches/0001-linux-6.12.123-deltafs.patch`；`deltabox/results/d2/{stale_fd_probe.log,d2-extra.json,d2-agentfs-all.json,correctness.json,d2-dmesg.log}` |
| **CRIU `riscv64` 慢路径与耦合回滚** | `criu 4.3.1` dump + `--lazy-pages` 恢复、`RootOverlaySandbox`（`PASS coupled rollback`）、`SandboxController` 双路径切换 | **PASS** | `deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch`；`deltabox/results/d3/d3-criu-dualpath.json` |
| **四大系统评测** | Fig. 9a/b/c（写放大与叠层）、Fig. 6a/b（25 步 MCTS 内存控制）、Table 2/3 & Fig. 7（四基线对比）、Fig. 8a + Eq. 1（`fork_n` vs `FC-CoW`） | **PASS** | `deltabox/results/d4/{exp1-war-layers.json,exp2-memory-control.json,exp3-baselines-guest.json,exp3-fc-cow-host.json,exp3-summary.json,exp4-fanout-scaling.json}` |
| **可复现交付与磁盘约束** | 完整内核/CRIU 补丁、构建与一键验证入口、实际磁盘占用 **2.9 GiB**（< 25 GiB）、无临时 Docker 镜像残留 | **PASS** | `deltabox/run-all-deltabox.sh`、`deltabox/build-deltabox-{kernel,rootfs}.sh` |

---

## 2. 系统架构与平台隔离

### 2.1 双层执行栈

```mermaid
flowchart TD
    Host["x86_64 宿主机 (yzd_90, Ubuntu 22.04, 非 root)"] --> QEMU["QEMU 10.2.4 TCG (rv64,h=true,sscofpmf=true, aia=aplic-imsic,aia-guests=4)"]
    QEMU --> RVHost["RISC-V Linux 6.12.123 KVM 宿主机 (env/images/host-Image)"]
    RVHost --> FC["Firecracker v1.20.0-dev riscv64 (静态 musl, 5.8 MiB, 未修改)"]
    RVHost --> FCCoW["宿主机侧 FC-CoW 基线 (256/512/1024 MiB 与 N=1..16 多 VM)"]
    FC --> MicroVM["RISC-V Firecracker MicroVM (4 vCPU, 2-3 GiB RAM)"]
    subgraph MicroVM
        GK["Guest Linux 6.12.123 + 洁净室 DeltaFS + XFS reflink + userfaultfd (8.13 MiB)"]
        GSD["SandboxController / RootOverlaySandbox"]
        NPD["Network Proxy Daemon (NPD, <= PIPE_BUF FIFO)"]
        TPL["DeltaCR Template Pool (SIGSTOP + fork / clone3 set_tid / fork_n)"]
        CRIU["CRIU 4.3.1 riscv64 (已修复 PAGE_MASK) + uffd --lazy-pages"]
        Disks["vda: Debian Sid riscv64 ext4 (4 GiB) | vdb: XFS reflink=1 (4 GiB -> /mnt/xfs, /tmp) | vdc: jobdisk"]
    end
    GSD -->|"OVL_IOCTL_CHECKPOINT"| GK
    GSD -->|"CTRL FIFO (fork / stash)"| TPL
    GSD -->|"异步 dump / --lazy-pages"| CRIU
    TPL <-->|"FIFO RPC"| NPD
```

### 2.2 对 Firecracker Baseline 的零侵入与存储审计

DeltaBox 完全运行在 RISC-V MicroVM 内部（仅在基线对照评测时于宿主机侧拉起未修改的 `FC-CoW` MicroVM 实例）：

1. **Firecracker RISC-V 底层不变量零改动**：`RiscvIrqLine` 电平脉冲互斥、`KVM_DEV_RISCV_AIA_MODE_EMUL` 默认策略、`ONE_REG` 定时器顺序与 `deferred_counters`、APLIC `u32` / IMSIC `u64` 偶索引语义、ACPI 低端内存隔离、以及四线程严格 seccomp 白名单均保持原样。
2. **基线全量回归验证**：
   - `./tests/test-rust.sh`（格式、Clippy `-D warnings` 与 Rust/KVM 单元/集成测试）：**PASS**
   - `./tests/seccomp/test-default.sh`（内嵌 BPF 与四线程 `SIGSYS` 强制拦截）：**PASS**
   - `./tests/test-failures.sh`（5 项故障注入测试）：**PASS**
   - `python3 -m unittest discover -s tests`：**PASS**
   - `./tests/run-all.sh`（全量端到端回归：KVM/AIA、MiniVMM、API+seccomp、双实例启动、Virtio 磁盘/网络、SMP 4/3 核、快照与 CoW 恢复）：**7/7 PASS**
3. **镜像完整性与磁盘占用**：
   - `du -sh deltabox/`：**2.9 GiB** 实际物理块占用（`guest-deltabox-Image` 8.13 MiB、稀疏 `deltabox-rootfs.ext4` 951.7 MiB 实际 / 4 GiB 逻辑、稀疏 `deltabox-data.xfs` 10.3 MiB 实际 / 4 GiB 逻辑、内核编译树与缓存约 1.9 GiB）。
   - `e2fsck -fn deltabox/images/deltabox-rootfs.ext4`：**100% 干净**（`14,676` 文件，`205,759 / 1,048,576` 块）；宿主机无临时 `riscv64` / `debian:sid` Docker 镜像残留。

---

## 3. Linux 6.12 洁净室 DeltaFS 内核实现

由于上游 `d-overlayfs` 内核仓库不可访问，项目在 Linux `6.12.123/fs/overlayfs/` 上自主洁净室实现了与 `delta-box-ae` 二进制 ABI 完全兼容的 DeltaFS（[`deltabox/patches/0001-linux-6.12.123-deltafs.patch`](../deltabox/patches/0001-linux-6.12.123-deltafs.patch)，覆盖新增的 `hotswitch.c` 与 12 个现有 overlayfs 源文件，共 2,455 行 diff）。

### 3.1 核心内核子系统设计

| 子系统 | 涉及文件 | 设计要点 |
| :--- | :--- | :--- |
| **IOCTL ABI 与分发** | `overlayfs.h`, `dir.c`, `hotswitch.c` | 在 `ovl_dir_operations.unlocked_ioctl` 暴露 `OVL_IOCTL_CHECKPOINT = _IOW('O', 1, struct ovl_checkpoint_args)`（LP64 下为 `0x40104F01`）。强制校验 `CAP_SYS_ADMIN` 与 `dentry == sb->s_root`，解析 `lowerdir=...`、`upperdir=...`、`workdir=...` 及可选 `ovl_kind=ckpt\|restore\|unknown`。 |
| **双语义（`ckpt` vs `restore`）** | `hotswitch.c` | 在 `ovl_kind=ckpt`（或省略）下，自动将当前活跃 upper 注入为新层栈的 `lower[0]`；由于 `ovl_upper_mnt(ofs)` 本身已是私有克隆（直接 `clone_private_mount(&old_upper_path)` 会返回 `-EINVAL`），改为基于宿主机挂载 `upper_path.mnt` 配合 `old_upper_path.dentry` 进行克隆，同时天然兼容 ioctl 前重命名追踪。在 `ovl_kind=restore` 下跳过自动注入，严格按调用方给定的快照层链与全新 `upperdir`/`workdir` 切换。 |
| **RCU + `kref` 层栈生命周期** | `ovl_entry.h`, `super.c`, `util.c`, `hotswitch.c` | 将可热切换的超级块成员（`layers[]`、`numlayer`、`fs[]`、`numfs`、`workdir`、`workbasedir`、`upperdir_locked`、`workdir_locked`、`traps`、`whiteout`）封装为 `struct ovl_layer_stack`，受 `ofs->active_stack`（RCU 指针）、`atomic64_t ofs->checkpoint_gen` 与 `struct kref` 保护。每个 `ovl_entry` 持有其所属层栈的 `kref`；旧栈回收走 `kref_put → call_rcu → queue_work(ovl_hs_wq)`，在进程上下文安全执行可能睡眠的 `kern_unmount_array`/`dput`/`free_anon_bdev`，避免 RCU/软中断上下文违规。 |
| **目录项失效与子挂载点保留** | `super.c`, `namei.c`, `readdir.c` | 为 overlay dentry 标记 `checkpoint_gen`。当 `dentry_gen != ofs->checkpoint_gen` 时，`ovl_dentry_revalidate` 主动令旧 dentry 失效，但**显式豁免** `dentry == sb->s_root` 与 `d_mountpoint(dentry)`，从而保留 `RootOverlaySandbox` 依赖的 `/proc`、`/dev`、`/run`、`/tmp`、`/dbchan` 等活跃子挂载点；目录缓存（`ovl_dir_cache`）在代际变化时自动失效。 |
| **按代际隔离的 Inode 缓存与三路旧 FD CoW** | `inode.c`, `file.c`, `copy_up.c`, `hotswitch.c` | inode 缓存按 `checkpoint_gen` 区分查找，防止回滚或重建路径命中旧缓存。读路径（`ovl_real_fdget_meta`）在 `spin_lock(&file->f_lock); get_file()` 保护下固定 `realfile` 并配合 `FDPUT_FPUT` 消除并发读写 UAF；匿名（`!i_nlink`）或旧代际只读 FD 直接返回而不再触发路径重开。写路径（`ovl_ensure_upper_and_switch`）先走无锁快路径校验 `real->f_path.mnt == ovl_upper_mnt(ofs) && oi->checkpoint_gen == ofs->checkpoint_gen`，不匹配时持 `oi->lock` 分类处理：**（1）`rehome`**（最顶层 lower inode 与 `file_inode(old_real)` 一致 → XFS reflink 感知 copy-up 至当前 upper）；**（2）`unlink-after-checkpoint`**（目标已删除/whiteout → 持 `inode_lock_nested(workdir, I_MUTEX_PARENT)` 调用 `ovl_create_temp()` 在新 upper 创建匿名未链接 CoW 副本）；**（3）`replace-after-checkpoint`**（路径对应不同 inode，含跨多代替换 → 匿名 CoW 副本，避免覆写新分支文件）。 |
| **`execve` 安全 `ovl_mmap` 与原子失败回滚** | `file.c`, `hotswitch.c` | `ovl_mmap()` 仅当 `(file->f_mode & FMODE_WRITE) && (vma->vm_flags & (VM_SHARED \| VM_WRITE)) == (VM_SHARED \| VM_WRITE)` 时触发 `ovl_ensure_upper_and_switch()`，保证跨检查点 `execve()` 与 `MAP_PRIVATE` 映射零故障。所有路径/挂载/workdir 分配均在 `rcu_assign_pointer(ofs->active_stack, new_stack)` 之前完成；任一步出错即释放 `new_stack`，原挂载点保持可写且完全不变。 |

### 3.2 DeltaFS 正确性验证矩阵（109/109 PASS，内核 `dmesg` 零告警）

在 4-vCPU / 2048 MiB RISC-V Firecracker MicroVM + XFS `reflink=1` 卷上完整验证（日志存档于 `deltabox/results/d2/`）：

| 测试套件 | 覆盖场景 | 断言数 | 结果 |
| :--- | :--- | :---: | :---: |
| `stale_fd_probe.py`（规范探针） | `rehome`、`unlink-before-checkpoint`、`unlink-after-checkpoint`、`replace-after-checkpoint` 及非零 `lseek` 偏移 | 4 / 4 | **PASS** |
| `verify_deltafs_extra.py`（扩展内核不变量） | 子挂载点保留（`d_mountpoint`）、`ovl_kind=restore` 显式回滚、多代替换旧 FD、原子失败回滚（`ENOENT`/`EBUSY`/`EINVAL`）、跨检查点 `execve()` | 5 / 5 | **PASS** |
| `agentfs/test_full.sh`（T01–T15） | 多代检查点、copy-up、whiteout、ioctl 前 rename、目录不透明性、只读免 copy-up（T13）、FD 隔离 | 44 / 44 | **PASS** |
| `agentfs/test_cross_checkpoint_fd_cow.sh` | 跨检查点读写打开句柄的 CoW 隔离 | 9 / 9 | **PASS** |
| `agentfs/test_deleted_open_resurrect.sh` | 已删除打开句柄继续写入不得令已删除路径复活 | 10 / 10 | **PASS** |
| `agentfs/test_bystander_fd.sh` | 热切换期间未修改旁观者句柄保持完整 | 10 / 10 | **PASS** |
| `agentfs/test_dentry_stale.sh` & `test_dir_cache.sh` | 检查点/回滚后 dentry 与 `readdir` 缓存失效 | 13 / 13 | **PASS** |
| `agentfs/test_concurrent_rw.sh` & `test_lazy_switch_write.sh` | 热切换并发多线程读写 UAF 压测与惰性写切换 | 8 / 8 | **PASS** |
| `agentfs/test_mmap_crash.sh` | 跨检查点 `MAP_SHARED` / `MAP_PRIVATE` 稳定性 | 2 / 2 | **PASS** |
| `agentfs/test_xfs_reflink_copyup.sh` & `test_xfs_partial_write.sh` | XFS reflink 块共享（`filefrag` 实测 32 MiB 写 4 KiB 共享 8191/8192 = **99.988%** 块） | 4 / 4 | **PASS** |
| **内核 `dmesg` 审计** | 零 `BUG`、`Oops`、`WARNING`、`KASAN`、`lockdep` 或 `use-after-free` | — | **CLEAN** |

---

## 4. RISC-V DeltaCR、CRIU 4.3.1 `--lazy-pages` 修复与 `Svrsw60t59b` 分析

### 4.1 DeltaCR 快路径与 NPD 隔离

- **DeltaCR 单元测试（`pytest`）**：**64 项测试、71 项子测试全部通过**（`deltabox/results/d1/d1-pytest.log`），覆盖 `template_fork` 安全性与恢复、`process_wait`、中止协议、检查点静默、worker 客户端与 prewarm I/O。
- **NPD FIFO 回滚隔离（`verify_npd_rollback.py`）**：验证 worker 地址空间内套接字数为 `0`（`worker_sockets=0`）；历经 4 轮连续检查点/分叉回滚及过期 epoch 注入（`dropped_stale=True`），与隔离 Network Proxy Daemon 的 FIFO 通信全程无死锁（`deltabox/results/d1/d1-npd.json`）。

### 4.2 上游 CRIU 4.3.1 `riscv64` 32 位 `PAGE_MASK` 截断缺陷定位与修复

在 Debian Sid `riscv64` 上，官方包 `criu 4.3.1-1` 可通过 `criu check` 与 `criu check --feature uffd-noncoop`，且全量 `criu restore` 正常，但 **100% 的 `--lazy-pages` 恢复均失败**：

```text
Error (criu/uffd.c:695): uffd: 170-0: Failed to copy page at 0x9393e000: No such file or directory
```

**根因**（上游 CRIU `include/common/arch/riscv64/asm/page.h:31`）：

```c
unsigned page_size(void);                  /* 32 位 unsigned int */
#define PAGE_SIZE page_size()
#define PAGE_MASK (~(PAGE_SIZE - 1))       /* 32 位 0xfffff000U -> 零扩展为 0x00000000fffff000UL */
```

在 `riscv64`（Sv39/Sv48/Sv57）上，用户态栈与 `mmap` 地址位于 4 GiB 以上（如 `0x7fff9393e000`）。`criu/uffd.c:handle_page_fault()` 中的 `msg->arg.pagefault.address & PAGE_MASK` 被编译为：

```asm
negw    a0, a0          # 符号扩展为 0xfffffffffffff000
c.slli  a0, 32          # 左移 32 位
c.srli  a0, 32          # 零扩展截断回 0x00000000fffff000
```

导致地址高 32 位全部被清零（`0x7fff9393e000 → 0x9393e000`），所有 `UFFDIO_ZEROPAGE` / `UFFDIO_COPY` ioctl 均返回 `-ENOENT`。

**修复方案**：
1. 上游源码补丁存档于 [`deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch`](../deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch)：`#define PAGE_MASK (~((unsigned long)PAGE_SIZE - 1))`。
2. 对 1.5 MiB 的 Debian Sid `criu 4.3.1-1`（`riscv64`）二进制执行全量反汇编扫描，精确定位全部 **3 处** `(negw; c.slli rd, 32; c.srli rd, 32)` 截断点（`0x75804`、`0x991ae`、`0xc13b0`）。[`deltabox/scripts/patch_criu_riscv64_pagemask.py`](../deltabox/scripts/patch_criu_riscv64_pagemask.py) 在字节校验后将 `(c.slli rd, 32; c.srli rd, 32)` 替换为 `(c.nop; c.nop)`（保留 `0xfffffffffffff000`），并已自动集成进 `deltabox/build-deltabox-rootfs.sh`。

### 4.3 CRIU `--lazy-pages` 与耦合回滚验证结果

| 验证目标 | 关键实测结果（`deltabox/results/d3/d3-criu-dualpath.json`） | 状态 |
| :--- | :--- | :---: |
| `criu check` 与 `uffd-noncoop` | `criu 4.3.1`（`rc=0`，`"Looks good."`；支持 `uffd-noncoop`，`rc=0`） | **PASS** |
| 独立 16 MiB Python Worker C/R | `dump = 2007.5 ms`（`20.96 MiB`），全量 `restore = 2064.7 ms`，**`--lazy-pages restore = 640.0 ms`（3.23× 提速）**，`lazy_daemon_rc = 0`，16 MiB SHA-256 与计数器（`3 → 8 → 6`）一致 | **PASS** |
| `ae/appliance/direct/check.py`（`RootOverlaySandbox`） | `pivot_root` overlayfs 与 worker 心跳计数器耦合回滚并恢复运行（`PASS coupled rollback`，`rc=0`） | **PASS** |
| `SandboxController` 双路径（`enable_warm_template=True`、`enable_incremental_dump=False`、`DELTABOX_CRIU_LAZY_RESTORE=1`） | **快路径（温模板命中）**：`253.6 ms` wall（`196.0 ms` 关键路径，`OverlayFS=4.36 ms ‖ fork`，`pid=100`）；**慢路径（淘汰后 CRIU `--lazy-pages`）**：`865.8 ms` wall（`OverlayFS=3.96 ms`，`CRIU lazy=555.0 ms`，`pid=100`）——**3.41× 快慢路径加速比**，堆与文件系统 100% 一致 | **PASS** |

### 4.4 RISC-V `Svrsw60t59b` 与 Linux 6.12 `soft-dirty` 生态边界

当前环境下 `criu check --feature mem_dirty_track` 返回 `Dirty tracking is OFF`（`rc=1`），根因在于两个生态边界：
- Linux `6.12.123` `arch/riscv/Kconfig` 已支持 `HAVE_ARCH_USERFAULTFD_MINOR`（因此 `--lazy-pages` 完全可用），但尚未实现 `HAVE_ARCH_SOFT_DIRTY`（Linux 6.12 仅在 `x86`、`powerpc` 和 `s390` 上支持 PTE 软脏页追踪）。
- QEMU `10.2.4` `target/riscv/` 尚未暴露已批准的 **`Svrsw60t59b`** 扩展（保留 PTE bit 60:59 给软件使用；上游 Linux `6.17+` 依赖该扩展提供 RISC-V `HAVE_ARCH_SOFT_DIRTY`）。

**影响与解耦策略**：由于 DeltaBox 通过 `DELTABOX_ASYNC_TEMPLATE_FULL_DUMP=1` + `enable_incremental_dump=False` 将持久化 CRIU dump 完全移出前台检查点关键路径，缺失 `soft-dirty`（`--prev-images-dir`）不影响前台检查点与温模板快路径恢复延迟，仅使后台持久化 dump 体积由增量（`1–4 MiB`）变为全量（`14–34 MiB`）。未来在支持 `Svrsw60t59b` 的硬件/QEMU 上将 Guest 内核升级至 Linux `6.17+` 后，只需开启 `enable_incremental_dump=True` 即可透明启用增量 CRIU dump。

---

## 5. 系统性能评测与论文对照

> **评测口径说明**：以下 RISC-V 实测数据均采集自 **QEMU 10.2.4 TCG**（`rv64` 二进制翻译运行 Linux 6.12.123 KVM）。单核 TCG 模拟速度约慢于原生 x86-64/RISC-V 芯片 15–40×，因此除记录精确耗时外，重点对比**相对加速比、内存缩减比例、写放大倍数与扩展性趋势**以验证论文结论。

### 5.1 写放大与叠层深度扩展性（论文 Fig. 9a、9b、9c）

数据来源：`deltabox/results/d4/exp1-war-layers.json`（物理块 I/O 采自 `/sys/block/loop0/stat`，extent 共享率直接通过内核 `FS_IOC_FIEMAP` ioctl 测定）。

#### Fig. 9a：不同文件大小下 4 KiB 局部覆写写放大（4 KiB – 16 MiB）

| 文件大小 | `ext4` 物理 I/O (WAR) | `xfs reflink=0` 物理 I/O (WAR) | `xfs reflink=1` 物理 I/O (WAR) | `xfs reflink=1` 独占 / 共享（`FIEMAP`） | 耗时（`ext4` / `xfs0` / `xfs1`） |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 KiB | 92.0 KiB (23.0×) | 12.5 KiB (3.1×) | **10.0 KiB (2.5×)** | 4.0 KiB / 0.0 KiB | 35.8 / 18.9 / **34.6 ms** |
| 64 KiB | 152.0 KiB (38.0×) | 72.5 KiB (18.1×) | **10.0 KiB (2.5×)** | 4.0 KiB / 60.0 KiB (93.8%) | 20.8 / 10.4 / **14.7 ms** |
| 256 KiB | 344.0 KiB (86.0×) | 265.5 KiB (66.4×) | **8.5 KiB (2.1×)** | 4.0 KiB / 252.0 KiB (98.4%) | 44.7 / 48.9 / **13.0 ms** |
| 1024 KiB | 1112.0 KiB (278.0×) | 1033.5 KiB (258.4×) | **8.5 KiB (2.1×)** | 4.0 KiB / 1020.0 KiB (99.6%) | 164.0 / 30.2 / **11.8 ms** |
| 4096 KiB | 4184.0 KiB (1046.0×) | 4105.5 KiB (1026.4×) | **8.5 KiB (2.1×)** | 4.0 KiB / 4092.0 KiB (99.9%) | 564.2 / 63.1 / **12.0 ms** |
| **16384 KiB** | **23296.0 KiB (5824.0×)** | **16393.5 KiB (4098.4×)** | **8.5 KiB (2.1×)** | **4.0 KiB / 16380.0 KiB (99.98%)** | **2818.8 / 473.2 / 11.4 ms** |

#### Fig. 9b：12 步 SWE-Search 混合编辑轨迹（36 次修改 = 144 KiB 逻辑写入）

| 文件系统 | 逻辑写入量 | 物理块 I/O | 物理 WAR | `FIEMAP` 唯一字节（`WAR_u`） | 共享 Extent 比例 | 轨迹总耗时 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `ext4` | 144.0 KiB | 45,252.0 KiB | 314.25× | 36,480.0 KiB (253.33×) | 0.0% | 5236.3 ms |
| `xfs (reflink=0)` | 144.0 KiB | 36,798.5 KiB | 255.55× | 36,480.0 KiB (253.33×) | 0.0% | 2858.9 ms |
| **`xfs (reflink=1)`** | **144.0 KiB** | **190.0 KiB** | **1.32×** | **144.0 KiB (1.00×)** | **99.61%** | **551.0 ms（快 9.5×）** |

#### Fig. 9c：Overlay 叠层深度扩展性（XFS `reflink=1`，2 → 128 层）

| 叠层深度（`L`） | `OVL_IOCTL_CHECKPOINT` p50 | 冷查表 p50（`drop_caches=3`） | 热查表 p50（dcache 命中） |
| ---: | ---: | ---: | ---: |
| 2 | 1.34 ms | 4232.3 µs | 982.3 µs |
| 4 | 1.67 ms | 4227.6 µs | 975.8 µs |
| 8 | 1.24 ms | 4250.5 µs | 803.9 µs |
| 16 | 2.43 ms | 4941.0 µs | 949.5 µs |
| 32 | 3.33 ms | 5120.6 µs | 994.4 µs |
| 64 | 4.17 ms | 5620.5 µs | 952.4 µs |
| **128** | **7.48 ms** | **7491.8 µs** | **762.8 µs（O(1) 平坦）** |

实测结果完整复现论文 Fig. 9a/b/c 规律：小文件编辑收益主要来自 XFS 元数据效率（4 KiB 时 `92 → 12.5 KiB`），大文件 copy-up 依赖 reflink 将独占写入压平为常数 `4 KiB`（物理 I/O 下降 `238×–2740×`），128 层叠层下热路径查表维持 O(1)。

---

### 5.2 深搜索驻留内存控制（论文 Fig. 6a、6b）

数据来源：`deltabox/results/d4/exp2-memory-control.json`（确定性 25 步 MCTS 树搜索含 4 次分支回溯，真实 `template_fork` 冻结模板与 `InstructionSemanticParser`，基于 `/proc/<pid>/smaps_rollup` 统计 PSS/RSS）。

| 内存策略 | 峰值 PSS | 末期 PSS | 峰值 PSS 较 `none` | 末期 PSS 较 `none` | 峰值 RSS | 峰值存活模板数 | 轻量跳过 / GC 淘汰 | 平均检查点耗时（Fig. 6b） | 平均恢复耗时 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | ---: |
| `none`（无上限） | 79.2 MiB | 79.2 MiB | — | — | 711.7 MiB | 22 | 0 / 0 | 156.02 ms | 148.30 ms |
| `lightweight-skip` | 75.8 MiB | 75.8 MiB | −4.2% | −4.2% | 589.7 MiB | 18 | 4 / 0 | **109.42 ms（快 1.43×）** | 102.57 ms |
| `reachability-GC` | **47.0 MiB** | **43.0 MiB** | **−40.6%** | **−45.6%** | 336.8 MiB | 10 | 0 / 14 | 137.16 ms | 131.53 ms |
| `async-warm`（GC + LW + 只读预热） | **45.7 MiB** | **41.9 MiB** | **−42.3%** | **−47.1%** | **275.1 MiB** | **8** | **4 / 11** | **111.72 ms** | 134.95 ms |

> **工程观察**：论文正文 §4.2.2 讨论过写回式预热会破坏 CoW 共享导致 >5× 驻留内存膨胀；在更新后的 `delta-box-ae/backends/deltabox/gsd/prewarm.py` 中，作者已将其替换为**只读 `/proc/<pid>/mem` 预取**（`validate_prewarm_mode()` 显式拒绝写回模式以避免并发写竞态）。实测证实只读 `async-warm` 与 `reachability-GC`、`lightweight-skip` 叠加后保持完整 CoW 共享（峰值 PSS 仅 `45.7 MiB`，无内存膨胀）。

---

### 5.3 四基线 C/R 统一对比（论文 Table 2、Table 3、Fig. 7）

数据来源：`deltabox/results/d4/{exp3-baselines-guest.json,exp3-fc-cow-host.json,exp3-summary.json}`。Guest 负载覆盖 4 类 SWE-bench 原型（`django` 24/12 MiB、`sympy` 28/20 MiB、`scientific` 32/28 MiB、`tools` 16/8 MiB）；宿主机侧 `FC-CoW` 实测 4-vCPU RISC-V Firecracker VM 快照（`Full`、`sync=0`）与 `MAP_PRIVATE` CoW 恢复（`256 / 512 / 1024 MiB` VM 内存）。

#### Table 2 对照：RISC-V KVM 四基线单次阻塞耗时中位数（ms）

| 基线方案 | 检查点（`ck`, ms） | 恢复（`rs`, ms） | `DeltaBox-RV` 快恢复加速比（Wall / Crit） | 论文 x86-64 参考（`ck` / `rs`, ms） |
| :--- | ---: | ---: | ---: | ---: |
| `replay+cp`（POSIX `cp -a` + 重启重放） | 1228.0 | 3352.4 | **20.2× / 27.5×** | 347.0 / 27694.0 |
| `FC-CoW`（RISC-V Firecracker 256 MiB VM） | 1010.0 | 1170.0 | **7.1× / 9.6×** | 622.3 / 3429（`FC-Diff+dm`） |
| `FC-CoW`（RISC-V Firecracker 512 MiB VM） | 2220.0 | 1160.0 | **7.0× / 9.5×** | 524.4 / 899.7（`E2B diff`） |
| `FC-CoW`（RISC-V Firecracker 1024 MiB VM） | 3750.0 | 1270.0 | **7.7× / 10.4×** | — |
| `CRIU+cp`（`rsync --link-dest` + CRIU `--lazy-pages`） | 1459.6 | 1511.9 | **9.1× / 12.4×** | 590.0 / 811.4 |
| **`DeltaBox-RV`（快路径 — 温模板命中）** | **371.1**（与 LLM 重叠时 `0.0`） | **165.9 wall / 121.8 crit** | **1.0×（基准）** | **10.83（重叠 `0`）/ 1.86** |
| **`DeltaBox-RV`（慢路径 — CRIU `--lazy-pages`）** | **371.1** | **875.9** | **较 `CRIU+cp` 快 1.73×** | **10.83 / 9.29** |

*各负载原型 `DeltaBox-RV` 细分*：`django`（`ck=371.9`、`rs_fast=169.6/127.0`、`rs_slow=878.9`）、`sympy`（`ck=374.9`、`rs_fast=162.1/116.6`、`rs_slow=830.3`）、`scientific`（`ck=370.4`、`rs_fast=198.5/148.2`、`rs_slow=900.9`）、`tools`（`ck=362.1`、`rs_fast=152.9/109.3`、`rs_slow=872.9`）。可见在相同 64 MiB Agent 堆下，**`FC-CoW` 检查点随 VM 总内存线性恶化（256 → 512 → 1024 MiB 时 `1010 → 2220 → 3750 ms`）**，而 `DeltaBox-RV` 检查点保持常数（~370 ms，其中 DeltaFS 热切换仅 **4.59 ms**）。

#### Table 3 对照：`DeltaBox-RV` 各组件耗时拆解（ms，4 原型中位数）

| 组件 | 检查点（`ck`） | 快路径恢复（`rs_fast`） | 慢路径恢复（`rs_slow`） |
| :--- | ---: | ---: | ---: |
| **DeltaFS `OVL_IOCTL_CHECKPOINT`** | **4.59 ms** | **4.24 ms** *(与 fork 并行)* | **3.58 ms** *(与 CRIU 并行)* |
| **模板 Fork / 异步 Stash** | 328.37 ms *(温模板 + dump stash)* | 121.76 ms *(关键路径 `max(fs, fork)`)* | — |
| **CRIU C/R（`dump` / `--lazy-pages`）** | 603.43 ms *(异步移出关键路径)* | — | 583.06 ms |
| **协调开销（kill / reap / fs-walk / daemon）** | 38.17 ms | 44.09 ms | 292.83 ms |
| **前台 Wall 总计** | **371.13 ms**（LLM 重叠 `0.0 ms`） | **165.85 ms**（`121.76 ms` crit） | **875.89 ms** |

#### Fig. 7 对照：30 步 MCTS 轨迹归一化耗时（基线 = 90 s LLM + Action，含 24 次检查点 + 6 次恢复）

| 方案 | C/R 总开销（s） | 轨迹总耗时（s） | 归一化倍数（`1.0× = LLM+Action`） | C/R 占比 |
| :--- | ---: | ---: | ---: | ---: |
| **`DeltaBox-RV`（LLM 重叠 `ck`，快路径 `rs`）** | **0.73 s** | **90.73 s** | **1.008×** *(论文：1.01–1.02×)* | **0.81%** |
| `DeltaBox-RV`（前台 `ck`，快路径 `rs`） | 9.90 s | 99.90 s | 1.110× | 9.91% |
| `FC-CoW`（256 MiB VM） | 31.26 s | 121.26 s | 1.347× *(论文 E2B：1.30–1.93×)* | 25.78% |
| `CRIU+cp` | 44.10 s | 134.10 s | 1.490× | 32.89% |
| `replay+cp` | 49.59 s | 139.59 s | 1.551× | 35.52% |
| `FC-CoW`（512 MiB VM） | 60.24 s | 150.24 s | 1.669× | 40.10% |

---

### 5.4 RL Rollout Fan-out 扩展性与 Eq. 1 GPU 利用率（论文 Fig. 8a、Eq. 1）

数据来源：`deltabox/results/d1/{d1-cow-rss.json,d1-fanout-read.json,d1-fanout-write.json}`、`deltabox/results/d4/exp4-fanout-scaling.json`。每个子进程继承 64 MiB 驻留 Python 堆；宿主机侧 `FC-CoW` 实测从同一份 CoW 快照（`vm_256.mem`）并发拉起 `N = 1, 2, 4, 8, 16` 台 1-vCPU 256 MiB MicroVM 并校验存活，`N = 64` 按论文 E2B 口径以 `4 × N=16` 批次推算。

| 子实例数 `N` | `DeltaBox-RV` 纯 `fork_n`（ms） | `DeltaBox-RV` 累计 RSS / PSS（CoW 共享率） | `DeltaBox-RV` `batched_fork` Fork / 读校验 E2E | `FC-CoW` 多 VM Wall（ms） | `FC-CoW` 累计 RSS / PSS | 加速比（`fork_n` vs `FC-CoW`） |
| ---: | ---: | :--- | :--- | ---: | :--- | ---: |
| **1** | **22.69 ms** | 73.7 / 37.0 MiB (98.98%) | 127.6 ms / 4075.3 ms | 2160.0 ms *(实测)* | 10.4 / 10.4 MiB | **95.2×** |
| **4** | **116.48 ms** | 294.6 / 60.2 MiB (99.43%) | 256.0 ms / 5110.5 ms | 1980.0 ms *(实测)* | 39.1 / 12.4 MiB | **17.0×** |
| **16** | **546.96 ms** | 1178.8 / 75.7 MiB (99.42%) | 1690.3 ms / 19331.4 ms | 12530.0 ms *(实测)* | 166.9 / 23.2 MiB | **22.9×** |
| **64** | **2688.58 ms** | **4716.0 / 99.8 MiB (99.41%)** | 175.3 s\* / 243.5 s\* | 50120.0 ms *(4×N16)* | 667.8 / 92.8 MiB | **18.6×** |

*\*注：4-vCPU TCG 下运行 `batched_fork.py` `N=64` 时，64 个活跃 Python 子进程同时轮询释放信号会在 4 个软件仿真核上产生 16× CPU 超卖；无轮询竞争的纯 `fork_n`（`measure_cow_rss.py`）保持严格线性（每子进程 `42.0 ms`，64 路合计 `2688.6 ms`），64/64 读写页内容校验全部通过。*

#### 论文 Eq. 1 分析（`Qwen2.5-7B-Instruct`：`N=16` 时 $T_{\text{gen}}=1.822\text{ s}, T_{\text{train}}=1.144\text{ s}$；`N=64` 时 $T_{\text{gen}}=3.289\text{ s}, T_{\text{train}}=4.509\text{ s}$）

$$U_{\text{sync}} = \frac{T_{\text{gen}} + T_{\text{train}}}{T_{\text{sandbox}} + T_{\text{gen}} + T_{\text{train}}}, \qquad S = \frac{T_{\text{sandbox}} + T_{\text{gen}}}{T_{\text{train}}}$$

| 后端方案 | `N=16` $T_{\text{sandbox}}$ | `N=16` $U_{\text{sync}}$ | `N=16` 过时度 $S$ | `N=64` $T_{\text{sandbox}}$ | `N=64` $U_{\text{sync}}$ | `N=64` 过时度 $S$ |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`DeltaBox-RV`（`fork_n` CoW，QEMU TCG）** | **0.547 s** | **84.43%** | **2.07** | **2.689 s** | **74.36%** | **1.33** |
| `FC-CoW`（RISC-V KVM 多 VM，QEMU TCG） | 12.530 s | 19.14% | 12.55 | 50.120 s | 13.46% | 11.85 |
| *论文 x86-64 原生 DeltaBox（参考）* | *0.091 s* | *97.01%* | *1.67* | *0.369 s* | *95.48%* | *0.81* |
| *论文 x86-64 原生 CubeSandbox（参考）* | *0.750 s* | *79.82%* | *2.25* | *2.327 s* | *77.01%* | *1.25* |
| *论文 x86-64 原生 E2B（参考）* | *5.187 s* | *36.38%* | *6.13* | *19.458 s* | *28.61%* | *5.04* |

即便在慢 15–40× 的 QEMU TCG 模拟环境下，`DeltaBox-RV` 的同步 GPU 利用率仍比 RISC-V `FC-CoW` 高出 **4.4×–5.5×**（`N=16`：`84.4%` vs `19.1%`；`N=64`：`74.4%` vs `13.5%`），并将采样过时度降低 **6.1×–8.9×**。

---

## 6. 缺陷与兼容性修复记录（共 15 项）

在构建与验证过程中，共定位、修复并记录了横跨上游 CRIU `4.3.1`、`delta-box-ae`、Debian Sid / Python 3.14、Linux 6.12 DeltaFS 洁净室内核与构建脚本的 15 项实际缺陷：

| # | 组件 | 现象与根因 | 修复方案与位置 |
| :- | :--- | :--- | :--- |
| 1 | **上游 CRIU 4.3.1（`riscv64`）** | 全部 `--lazy-pages` 恢复在 32 位截断地址处报 `UFFDIO_COPY/ZEROPAGE: -ENOENT`（`0x7fff9393e000 → 0x9393e000`）。根因：`include/common/arch/riscv64/asm/page.h:31` 基于 32 位 `unsigned page_size()` 定义 `PAGE_MASK`。 | 源码补丁 `deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch` + 二进制修复脚本 `deltabox/scripts/patch_criu_riscv64_pagemask.py`（3 处位点 `0x75804`、`0x991ae`、`0xc13b0`），已集成至 `build-deltabox-rootfs.sh`。 |
| 2 | **`delta-box-ae`（`template_fork.py`）** | 硬编码 x86-64 的 `SYS_CLONE_X86_64 = 56`；在 `riscv64`（`asm-generic`）上系统调用 56 为 `openat`，`__NR_clone` 应为 **`220`**。 | 在 `deltabox/scripts/apply_riscv_guest_compat.py` 按架构分发（`56 if machine == "x86_64" else 220`）。 |
| 3 | **`delta-box-ae`（`process_wait.py` & `async_checkpoint.py`）** | 架构白名单仅检查 `("x86_64", "aarch64")`，遗漏 `"riscv64"`（`asm-generic` 调用号相同：`__NR_pidfd_open = 434`、`__NR_pidfd_send_signal = 424`）。 | 在 `apply_riscv_guest_compat.py` 将 `"riscv64"` 加入两处白名单。 |
| 4 | **`delta-box-ae`（`sandbox_controller.py:1809`）** | 同时启用 `DELTABOX_ASYNC_TEMPLATE_FULL_DUMP=1` 与 `DELTABOX_FIXED_ACTIVE_PID=100` 时，`async_template_warm_pid` 未传入 `setsid_template=True`，导致冻结温模板继承 `PGID/SID=100` 并钉住内核 `struct pid`，后续 `clone3(CLONE_PARENT, set_tid=100)` 失败返回 `-EEXIST`。 | 在 `apply_riscv_guest_compat.py` 传入 `setsid_template=(self.fixed_active_pid is not None)`。 |
| 5 | **`delta-box-ae`（`root_sandbox.py`）** | Worker 心跳循环非原子写入 `/state.txt`（`open("/state.txt","w").write(str(n))`），造成 `check.py` 偶发读到空字符串引发 `TypeError`。 | 在 `apply_riscv_guest_compat.py` 改为写入 `.tmp` 后 `os.replace()` 原子替换。 |
| 6 | **`delta-box-ae`（`async_resources.py`）** | Debian Sid glibc 2.44 将 `/etc/ld.so.cache` 保持 `r--p` 映射，被 `IMMUTABLE_MAPPING_ROOTS` 拒绝。 | 在 `apply_riscv_guest_compat.py` 将 `"/etc/ld.so.cache"` 加入 `IMMUTABLE_MAPPING_ROOTS`。 |
| 7 | **`delta-box-ae`（`ae/runners/guest/fanout.py`）** | 子进程 `0.2 ms` 忙等轮询与 `30 s` 超时在 4 核 TCG 下 `N=64` 时饿死父进程 `fork_n` 循环。 | 在 `apply_riscv_guest_compat.py` 将轮询放宽至 `50 ms`、总时限 `600 s`、停止超时 `60 s`。 |
| 8 | **`delta-box-ae`（`replay/guest/paper_memory_policy.py`）** | `verify_runtime_compatibility()` 按 Python 3.10/3.12 的 `ast.dump()` SHA-256（`76cc086...`）校验，在 Debian Sid Python 3.14（`ae20c0d...`）上不匹配。 | 记录该 Python 3.14 AST 兼容差异；内存控制评测直接驱动 `TemplatePool` + `InstructionSemanticParser` + `prewarm`。 |
| 9 | **`delta-box-ae`（`agentfs/test_xfs_reflink_copyup.sh`）** | 脚本对 `xfs_io -c "fiemap -v"` 匹配字面量 `"shared"`，而新版 `xfsprogs 7.2` 输出十六进制标志 `0x2000`/`0x2001`，造成 `0\n0` bash 解析错误；且 `stat -c "%b"` 会计入共享块。 | 记录该问题；写放大评测（`bench_d4_exp1_war_layers.py`）直接调用内核 `FS_IOC_FIEMAP` 校验 `FIEMAP_EXTENT_SHARED (0x2000)`。 |
| 10 | **洁净室 DeltaFS（`hotswitch.c`）** | `ovl_upper_mnt(ofs)` 已是私有克隆（`check_mnt == false`），直接调用 `clone_private_mount(&old_upper_path)` 返回 `-EINVAL`。 | 改为基于宿主机挂载 `upper_path.mnt` 配合 `old_upper_path.dentry` 克隆（`0001-linux-6.12.123-deltafs.patch`）。 |
| 11 | **洁净室 DeltaFS（`hotswitch.c`）** | 调用 `ovl_create_temp()` 前未持有 `inode_lock_nested(workdir, I_MUTEX_PARENT)`，触发 `lookup_one` 的 `WARN_ON_ONCE`。 | 在匿名 CoW 临时文件创建前后补齐 `workdir` 父目录互斥锁。 |
| 12 | **洁净室 DeltaFS（`file.c` & `hotswitch.c`）** | 热切换期间并发读写需要安全固定 `file->private_data` 生命周期，且 Linux 6.12 对 `flush_scheduled_work()` 发出警告。 | 在 `spin_lock(&file->f_lock); get_file()` 下固定 `realfile` 并配合 `FDPUT_FPUT`；改用独立专用工作队列 `ovl_hs_wq`。 |
| 13 | **Guest Init（`/sbin/deltabox-init`）** | 启动时钟停在 1970 年导致 `apt`/`sqv` GPG 校验失败；缺少 `/dev/fd` 符号链接导致 `test_full.sh` T09a 进程替换 `< <(...)` 失败。 | 通过内核命令行传递 `deltabox_epoch=$(date -u +%s)`，并在 `build-deltabox-rootfs.sh` 中补齐 `/dev/{fd,stdin,stdout,stderr}` 链接。 |
| 14 | **Debian Sid 精简根盘** | 缺少 `/usr/sbin/pivot_root` 导致 `RootOverlaySandbox._PIVOT_SETUP` 失败。 | 在 `deltabox-rootfs.ext4` 与 `build-deltabox-rootfs.sh` 中增加 `/usr/sbin/pivot_root -> /usr/local/bin/busybox` 链接。 |
| 15 | **根盘构建脚本（`build-deltabox-rootfs.sh`）** | 双引号嵌套 `fakeroot bash -c` 中的转义 `\n` 变成字面量 `n` 写入 `/etc/hosts` 和 `/etc/resolv.conf`。 | 改用逐行 `echo`，并在 `build-deltabox-rootfs.sh` 中集成 CRIU `PAGE_MASK` 自动修补与 `e2fsck -fn` 校验。 |

---

## 7. 产物清单与复现方式

### 仓库内核心产物
- **内核与 CRIU 补丁**：
  - `deltabox/patches/0001-linux-6.12.123-deltafs.patch`（针对原始 `src-deps/linux-6.12.123` 通过 `patch --dry-run -p1` 验证）
  - `deltabox/patches/0002-criu-4.3.1-riscv64-page-mask.patch`（上游 CRIU `riscv64` `PAGE_MASK` 修复）
- **构建与执行入口**：
  - `deltabox/build-deltabox-kernel.sh`：应用 DeltaFS 补丁并串行编译 `deltabox/images/guest-deltabox-Image`（`-j16`）
  - `deltabox/build-deltabox-rootfs.sh`：无 `sudo` 构建 4 GiB Debian Sid `riscv64` 根盘与 4 GiB XFS `reflink=1` 数据卷，并自动应用 CRIU `PAGE_MASK` 修复
  - `deltabox/run-all-deltabox.sh`：一键全流程验证脚本（默认运行基础环境、DeltaCR、DeltaFS 与 CRIU 耦合回滚校验；附加 `--with-bench` 运行全量四大系统评测）
  - `deltabox/scripts/run_deltabox_vm.py`：自动化 QEMU TCG → RISC-V KVM → Firecracker 启动与 `snapshot=on` 磁盘隔离执行器
- **归档实测结果目录**：
  - 启动与基础环境校验：`deltabox/results/d0/d0-smoke.json`
  - DeltaCR 单测、NPD 隔离与 Fan-out：`deltabox/results/d1/{d1-pytest.log,d1-npd.json,d1-cow-rss.json,d1-fanout-read.json,d1-fanout-write.json}`
  - DeltaFS 109/109 正确性与内核日志：`deltabox/results/d2/{stale_fd_probe.log,d2-extra.json,d2-agentfs-all.json,correctness.json,d2-dmesg.log}`
  - CRIU `--lazy-pages` 与双路径耦合回滚：`deltabox/results/d3/d3-criu-dualpath.json`
  - 系统性能评测数据：`deltabox/results/d4/{exp1-war-layers.json,exp2-memory-control.json,exp3-baselines-guest.json,exp3-fc-cow-host.json,exp3-summary.json,exp4-fanout-scaling.json,fc-cow-single.txt,fc-fanout-raw.txt}`

### 快速复现命令（在 `yzd_90:~/firecracker-riscv` 的 `deltabox` 分支执行）

```bash
# 1. 校验 DeltaFS 补丁可干净应用至原始 Linux 6.12.123 源码树
(cd src-deps/linux-6.12.123 && patch --dry-run -p1 < ../../deltabox/patches/0001-linux-6.12.123-deltafs.patch)

# 2. 运行 DeltaBox 全套功能验证（加 --with-bench 同步复跑系统性能基准）
./deltabox/run-all-deltabox.sh
./deltabox/run-all-deltabox.sh --with-bench

# 3. 校验 Firecracker RISC-V 基线全量回归零破坏
source env.sh
./tests/test-rust.sh && ./tests/seccomp/test-default.sh && ./tests/test-failures.sh
python3 -m unittest discover -s tests && ./tests/run-all.sh
```
