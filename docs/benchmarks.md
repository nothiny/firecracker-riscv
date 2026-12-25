# Firecracker on RISC-V 性能评测报告

本报告基于自动化评测脚本 [`tests/bench-riscv.sh`](../tests/bench-riscv.sh)（内部执行 [`tests/bench-autorun.sh`](../tests/bench-autorun.sh)）在实测环境下采集的真实数据整理。

---

## 1. 测试环境

| 层级 | 配置 |
|---|---|
| 物理开发机 | x86_64 Ubuntu 22.04.5 LTS（128 核，503 GiB RAM，非 root 用户态运行） |
| 外层硬件仿真 | QEMU `10.2.4` TCG（`-machine virt,aia=aplic-imsic,aia-guests=4 -cpu rv64,h=true,sscofpmf=true -smp 4 -m 4G`） |
| RISC-V Host OS | Linux `6.12.123` (`riscv64`, `CONFIG_KVM=y`, `CONFIG_RISCV_APLIC=y`, `CONFIG_RISCV_IMSIC=y`, `CONFIG_TUN=y`) |
| VMM | Firecracker `v1.20.0-dev` (`riscv64-port`, 静态 musl release) |
| Guest OS | Linux `6.12.123` (`allnoconfig` 白名单裁剪版 `5.1 MiB`) + BusyBox `1.36.1` + `ext4` 根文件系统 |

> **说明**：所有延时与吞吐指标均在 **QEMU TCG 软件翻译模拟的嵌套虚拟化环境** 下测得（存在外层二进制翻译开销）；在原生支持 H-Extension 的物理 RISC-V 服务器上，冷启动、快照恢复及 I/O 吞吐预期将提升 1–2 个数量级。

---

## 2. 二进制与镜像体积对比

| 产物 | 体积 | 说明 |
|---|---|---|
| `firecracker` (`riscv64` 静态 musl) | **5.8 MiB** | 含 REST API、Virtio、SMP、Snapshot、seccompiler |
| `minivmm` (`riscv64` 静态 musl) | **648 KiB** | 零外部依赖学习原型 VMM |
| `guest-Image` (`allnoconfig` 白名单) | **5.1 MiB** | 较常规 `defconfig` (~25 MiB) 缩减 ~80% |
| `guest-initramfs.cpio.gz` | **848 KiB** | 内存盘引导镜像 |
| `guest-rootfs.ext4` | **64 MiB** | 可读写持久化根文件系统 |
| `vm1.snap`（1-vCPU 快照元数据） | **4.4 KiB** | 含全量 `ONE_REG` + APLIC + IMSIC + 设备状态 |
| `smp4.snap`（4-vCPU 快照元数据） | **11.9 KiB** | 含 4 核 `ONE_REG` + 4 路 IMSIC + APLIC + 设备状态 |

---

## 3. 冷启动延时与 VMM 内存占用（RSS）

每组配置连续运行 3 次，测量 `InstanceStart` API 调用至 Guest `/sbin/init` 输出启动横幅的端到端墙钟时间（`wall_ms`）、Guest 内核日志中 `Run /sbin/init` 时间戳（`kernel_init_s`），以及宿主机 `/proc/<pid>/status` 中的实际常驻内存（`VmRSS` / `VmHWM`）：

| 配置 | Run 1 | Run 2 | Run 3 | 均值 | 实测 `VmRSS` 均值 | 占配置内存比例 |
|---|---|---|---|---|---|---|
| **1-vCPU, 128 MiB**（墙钟） | 4,140 ms | 4,820 ms | 6,450 ms | **5,137 ms** | **14.65 MiB** (`15,004 KiB`) | **11.4%** |
| **1-vCPU, 128 MiB**（内核态） | 1.79 s | 2.34 s | 2.64 s | **2.26 s** | — | — |
| **4-vCPU, 256 MiB**（墙钟） | 6,870 ms | 7,890 ms | 5,880 ms | **6,880 ms** | **19.45 MiB** (`19,913 KiB`) | **7.6%** |
| **4-vCPU, 256 MiB**（内核态） | 2.87 s | 2.69 s | 2.85 s | **2.80 s** | — | — |

**观察**：
- 得益于按需缺页（demand paging）与精简的 5.1 MiB Guest 内核，一台配置 128 MiB 内存的 RISC-V MicroVM 启动到交互 Shell 仅消耗 **14.65 MiB 物理 RSS**；4 核 256 MiB MicroVM 仅消耗 **19.45 MiB RSS**。

---

## 4. Virtio-Block 与 Virtio-Net 性能

| 测试项 | 负载参数 | 实测指标 | 折算吞吐 / 延时 |
|---|---|---|---|
| **Virtio-Block 顺序写** | 8 MiB (`bs=64 KiB`, `conv=fsync`, `/dev/vdb`) | 1,260 ms | **6.35 MiB/s** |
| **Virtio-Block 顺序读（冷缓存）** | 8 MiB (`bs=64 KiB`, `drop_caches=3`, `/dev/vdb`) | 230 ms | **34.78 MiB/s** |
| **Virtio-Net ICMP（Host → Guest）** | 5 包 (`tap0` ↔ `eth0`, 0% 丢包) | min 3.145 / max 8.560 ms | **avg 5.304 ms** |
| **Virtio-Net ICMP（Guest → Host）** | 5 包（含首包 ARP，0% 丢包） | min 2.610 / max 32.299 ms | **avg 9.672 ms** |
| **Virtio-Net HTTP/TCP 下载** | 4 MiB 随机负载 (`httpd` → `wget`) | 330 ms | **12.12 MiB/s (~97 Mbps)** |

---

## 5. 快照创建与 `MAP_PRIVATE` CoW 恢复性能

针对已运行 1-vCPU 128 MiB（含 `virtio-blk` + `virtio-net`）MicroVM 执行完整暂停、全量快照落盘与 3 次独立 CoW 恢复：

| 阶段 | 实测指标 | 说明 |
|---|---|---|
| `PATCH /vm {"state":"Paused"}` | **1.31 ms**（VMM 内部）/ **4.79 ms**（API 端到端） | 极低停机暂停开销 |
| `PUT /snapshot/create`（128 MiB Full + `fsync`） | **4,060 ms** | ~31.5 MiB/s 全量内存转储 + 落盘 |
| `PUT /snapshot/load`（Run 1，冷页缓存） | API **3,125 ms** / 到 Shell 响应 **3,530 ms** | 首次从宿主机 ext4 缺页载入 |
| `PUT /snapshot/load`（Run 2–3，热页缓存） | API **1,829–1,884 ms** / 到 Shell 响应 **2,070–2,150 ms** | **较冷启动提速 ~2.4×** |
| 恢复后 VMM `VmRSS`（`MAP_PRIVATE` CoW） | **10.84 MiB** (`11,100–11,104 KiB`) | **较冷启动再省 26% 内存** |

**观察**：
- 借助 `MAP_PRIVATE` CoW 惰性映射，从同一份 128 MiB 快照文件恢复出可立即响应命令的交互式 Shell 仅需约 **2.1s**（热缓存），且常驻内存低至 **10.84 MiB**，展现了 Firecracker 面向 Serverless 冷启动加速的核心优势。
