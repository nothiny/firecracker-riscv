# Firecracker on RISC-V 性能评测报告

本报告基于统一口径的自动化评测脚本 [`tests/bench-riscv.sh`](../tests/bench-riscv.sh)（执行 [`tests/bench-autorun.sh`](../tests/bench-autorun.sh) 并由 [`tests/bench_summary.py`](../tests/bench_summary.py) 解析输出 `tests/bench-summary.json`）在最终构建的 `firecracker` release 二进制（含严格 RISC-V seccomp 策略与 ACPI 低端内存修复）上实测整理。

---

## 1. 测试环境与口径

| 项目 | 配置 |
|---|---|
| 物理开发机 | x86_64 Ubuntu 22.04.5 LTS（128 核，503 GiB RAM，非 root 用户态运行） |
| 外层硬件仿真 | QEMU `10.2.4` TCG（`-machine virt,aia=aplic-imsic,aia-guests=4 -cpu rv64,h=true,sscofpmf=true -smp 4 -m 4G`） |
| RISC-V Host OS | Linux `6.12.123` (`riscv64`, `CONFIG_KVM=y`, `CONFIG_RISCV_APLIC=y`, `CONFIG_RISCV_IMSIC=y`, `CONFIG_TUN=y`) |
| VMM | Firecracker `v1.20.0-dev` (`riscv64-port`, 静态 musl release, 含严格 seccomp BPF) |
| Guest OS | Linux `6.12.123` (`allnoconfig` 白名单裁剪版 `5.1 MiB`) + BusyBox `1.36.1` + `ext4` 根文件系统 |
| 统一对照口径 | `endpoint=shell_ack`（统一计时至 Guest Shell 实际应答）、`cache=host_preread`、`root=ro`、`network=none`、`poll_ms=20`、`runs=3`（配对测冷启动、快照、恢复），I/O 项独立测量并校验下载 SHA-256 |

> **说明**：所有延时与吞吐指标均在 **QEMU TCG 软件翻译模拟的嵌套虚拟化环境** 下测得（存在外层二进制翻译开销），用于同环境可复现纵向对照；在原生支持 H-Extension 的物理 RISC-V 服务器上，延时与吞吐预期将显著提升。

---

## 2. 二进制与镜像体积

| 产物 | 体积 | 说明 |
|---|---|---|
| `firecracker` (`riscv64` 静态 musl) | **5.8 MiB** | 含 REST API、严格四线程 seccomp BPF、Virtio、SMP、Snapshot |
| `minivmm` (`riscv64` 静态 musl) | **648 KiB** | 零外部依赖学习原型 VMM |
| `guest-Image` (`allnoconfig` 白名单) | **5.1 MiB** | 较常规 `defconfig` (~25 MiB) 缩减约 80% |
| `guest-initramfs.cpio.gz` | **848 KiB** | 内存盘引导镜像 |
| `guest-rootfs.ext4` | **64 MiB** | 可读写持久化根文件系统 |
| `vm1.snap`（1-vCPU 快照元数据） | **4.4 KiB** | 含全量 `ONE_REG` + APLIC + IMSIC + 设备状态 |
| `smp4.snap`（4-vCPU 快照元数据） | **11.9 KiB** | 含 4 核 `ONE_REG` + 4 路 IMSIC + APLIC + 设备状态 |

---

## 3. 配对冷启动、快照创建与 CoW 恢复对照（1-vCPU, 128 MiB）

以下 3 轮均采用相同终点（`shell_ack`：从发起 API 到 Guest 交互 Shell 实际回显确认）与相同的宿主机页缓存预热条件：

| 轮次 | 冷启动 `wall_ms` | 冷启动 `VmRSS` | 暂停 `pause_ms` | 创建快照 `create_ms` | 恢复 API `api_load_ms` | 恢复至 Shell `wall_ms` | 恢复后 `VmRSS` | 配对加速比（冷启动/恢复） |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Run 1 | 4,370 ms | 14,980 KiB (14.63 MiB) | 30 ms | 1,450 ms | 990 ms | 1,210 ms | 8,132 KiB (7.94 MiB) | **3.61×** |
| Run 2 | 4,830 ms | 15,012 KiB (14.66 MiB) | 30 ms | 1,510 ms | 1,450 ms | 1,720 ms | 8,128 KiB (7.94 MiB) | **2.81×** |
| Run 3 | 7,610 ms | 15,012 KiB (14.66 MiB) | 30 ms | 5,320 ms | 2,300 ms | 2,580 ms | 8,276 KiB (8.08 MiB) | **2.95×** |
| **中位数** | **4,830 ms** | **15,012 KiB (14.66 MiB)** | **30 ms** | **1,510 ms** | **1,450 ms** | **1,720 ms** | **8,132 KiB (7.94 MiB)** | **2.95×**（中位数比 **2.81×**） |

---

## 4. 四核 SMP 冷启动与 RSS（4-vCPU, 256 MiB）

| 轮次 | 冷启动 `wall_ms` (`shell_ack`) | `VmRSS` | 占配置内存比例 |
|---|---:|---:|---:|
| Run 1 | 7,430 ms | 19,932 KiB (19.46 MiB) | 7.6% |
| Run 2 | 6,330 ms | 19,916 KiB (19.45 MiB) | 7.6% |
| Run 3 | 6,900 ms | 20,044 KiB (19.57 MiB) | 7.6% |
| **中位数** | **6,900 ms** | **19,932 KiB (19.46 MiB)** | **7.6%** |

---

## 5. 独立 Virtio-Block 与 Virtio-Net 实测

| 测试项 | 负载参数 | 实测耗时 / RTT | 折算吞吐 / 校验 |
|---|---|---|---|
| **Virtio-Block 顺序写** | 8 MiB (`bs=64 KiB`, `conv=fsync`, `/dev/vdb`) | 920 ms | **8.70 MiB/s** |
| **Virtio-Block 顺序读（冷缓存）** | 8 MiB (`bs=64 KiB`, `drop_caches=3`, `/dev/vdb`) | 750 ms | **10.67 MiB/s** |
| **Virtio-Net ICMP（Host → Guest）** | 5 包 (`tap0` ↔ `eth0`, 0% 丢包) | min 4.827 / max 8.543 ms | **avg 5.874 ms** |
| **Virtio-Net ICMP（Guest → Host）** | 5 包（含首包 ARP，0% 丢包） | min 3.611 / max 32.057 ms | **avg 10.009 ms** |
| **Virtio-Net HTTP/TCP 下载** | 4 MiB 随机负载 (`httpd` → `wget`, SHA-256 校验通过) | 890 ms | **4.49 MiB/s** |

---

## 6. 核心结论

- **低内存足迹**：得益于按需缺页与 5.1 MiB 裁剪内核，1-vCPU 128 MiB MicroVM 冷启动常驻内存仅 **14.66 MiB**，4-vCPU 256 MiB 仅 **19.46 MiB**。
- **`MAP_PRIVATE` CoW 显著加速与省内存**：在统一 `shell_ack` 终点与缓存口径下，从快照恢复交互 Shell 中位数为 **1,720 ms**（较冷启动提速 **2.95×**），且恢复后 `VmRSS` 低至 **7.94 MiB**（较冷启动再降 **45.8%**）。
