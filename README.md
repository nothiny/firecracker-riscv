# Firecracker on RISC-V

**基于 Linux KVM 的 RISC-V 轻量级虚拟机引擎（MicroVM）移植与可复现实验平台**

本项目采用单仓库（Monorepo）结构，整合了以下组件，支持在 x86_64 Linux、原生 RISC-V 64 物理机或 Docker 容器中无 `sudo` 一键构建与验证：

- **Firecracker `riscv64` 移植引擎**（`firecracker/`，基于上游提交 `4c4355622379786165d92128ee3c452cc8362fd1`）：完整的 RISC-V 架构后端、动态 FDT 生成、AIA（APLIC + IMSIC）中断控制、Virtio-MMIO、SMP 多核、全量快照与 `MAP_PRIVATE` CoW 恢复、四线程默认严格 Seccomp 策略。
- **独立 Rust `MiniVMM` 原型**（`minivmm/`）：约 650 行零外部依赖的极简 RISC-V KVM VMM，用于快速验证内核引导与展示最小 VMM 原理。
- **可复现实验与构建基础设施**（`env/`、`guest/`、`scripts/`、`docker/`）：非 root 构建的 QEMU 10.2.4 TCG（H-Extension + AIA）嵌套 RISC-V KVM 宿主机、5.1 MiB `allnoconfig` 白名单 Guest 内核与根文件系统。
- **自动化验证与性能评测套件**（`tests/`）：端到端功能回归、78 项 Rust/KVM 单元与集成测试、Seccomp 内核态 `SIGSYS` 负例探针、故障注入、持续写盘多轮快照长稳测试与统一口径基准脚本。

---

## 系统架构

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

## 核心能力与验证矩阵

| 功能模块 | 实现内容 | 核心验收项 | 验证入口 |
|---|---|---|---|
| **KVM 与 AIA 基础环境** | QEMU 10.2.4 TCG + RISC-V Linux 6.12 Host（H-Extension + APLIC/IMSIC） | `/dev/kvm` 可用，创建并运行 RV64 vCPU 与 AIA 控制器 | [`tests/test-phase1.sh`](tests/test-phase1.sh) |
| **MiniVMM 独立原型** | 零外部依赖 Rust VMM（`648 KiB` 静态 musl） | 直接内核引导最小化 RISC-V Linux 至 Shell 并干净关机 | [`tests/test-phase2.sh`](tests/test-phase2.sh) |
| **REST API 与严格 Seccomp** | `riscv64` Firecracker（`5.8 MiB` 静态 musl）+ 四线程 BPF 白名单 | Unix Socket API 正常响应；四类线程均启用严格 `Seccomp=2` 并拦截未授权调用 | [`tests/test-phase3.sh`](tests/test-phase3.sh) / [`tests/seccomp/test-default.sh`](tests/seccomp/test-default.sh) |
| **Guest 引导与实例复用** | Linux PE 加载、动态 FDT 生成与 NS16550A 串口中断脉冲 | API 启动 Guest 至交互 Shell，连续多轮创建/关机零残留 | [`tests/test-phase4.sh`](tests/test-phase4.sh) |
| **Virtio 存储与网络** | Virtio-MMIO `virtio-blk`（支持多盘与持久化）+ `virtio-net`（TAP） | 无 initrd 直接从 ext4 根盘引导、跨重启持久化、双向 ICMP 与 TCP SHA-256 校验 | [`tests/test-phase5.sh`](tests/test-phase5.sh) |
| **SMP 多核虚拟化** | SBI HSM 多核拉起 + AIA IMSIC 跨核 IPI（`MODE_EMUL` 默认） | 4 核与 3 核拓扑识别、并行负载、跨核 IPI 与干净关机 | [`tests/test-phase6.sh`](tests/test-phase6.sh) |
| **快照与 CoW 恢复** | 全量 `ONE_REG` / APLIC / 64 位 IMSIC / 设备序列化 + `MAP_PRIVATE` 内存映射 | 销毁源进程后恢复单核/4 核状态、磁盘、网络与延迟时钟，backing 文件零污染 | [`tests/test-phase7.sh`](tests/test-phase7.sh) |
| **测试、加固与评测** | 78 项 Rust/KVM 测试、5 项故障注入、8 轮持续写盘长稳测试与统一口径基准 | 零告警编译、边界与队列损坏拦截、长稳零故障、冷启动/恢复性能归档 | [`tests/run-all.sh`](tests/run-all.sh) / [`tests/test-rust.sh`](tests/test-rust.sh) / [`tests/test-failures.sh`](tests/test-failures.sh) / [`tests/soak.sh`](tests/soak.sh) |

---

## 仓库目录结构

```text
firecracker-riscv/
├── env.sh                        # 跨平台非 root 工具链与交叉/原生编译环境变量
├── docker/
│   └── Dockerfile                # 可复现 Ubuntu 24.04 (x86_64) 容器开发环境
├── firecracker/                  # Firecracker riscv64 完整源码（基于上游 4c43556）
├── minivmm/                      # 独立 Rust MiniVMM 原型（零外部依赖，648 KiB）
├── env/                          # RISC-V KVM 宿主机环境与工具构建脚本
│   ├── build-tools.sh            # meson, ninja, bison, dtc, libslirp, QEMU 10.2.4
│   ├── build-host-kernel.sh      # RISC-V Host Linux 6.12.123 (KVM + AIA + TUN)
│   ├── build-busybox.sh          # 静态 riscv64 BusyBox 1.36.1
│   ├── build-curl.sh             # 静态 riscv64 curl 8.11.1 (Unix Socket)
│   ├── build-host-rootfs.sh      # mke2fs -d 打包宿主机 ext4（无需 sudo）
│   ├── run-host.sh               # 启动交互式 QEMU RISC-V KVM 宿主机
│   └── kvm-check/                # 零依赖 Rust KVM + AIA 验证程序
├── guest/                        # 最小化 RISC-V Guest 内核与根文件系统构建脚本
│   ├── build-guest-kernel.sh     # allnoconfig 白名单裁剪（5.1 MiB）
│   └── build-guest-rootfs.sh     # BusyBox + /hello + lsblk（initramfs + 64 MiB ext4）
├── scripts/                      # 跨平台初始化、依赖准备、一键构建与体验启动脚本
│   ├── bootstrap-host.sh         # 检查或安装宿主机系统包、uv 与 Rust 工具链
│   ├── prepare-deps.sh           # 非 root 准备工具链、libseccomp 与 SHA-256 源码归档
│   ├── prepare-firecracker.sh    # 校验库内 firecracker/ 并按需配置离线 Cargo vendor
│   ├── build-all.sh              # 一键串行构建（支持 --vmm-only 增量编译与原生 riscv64）
│   ├── launch-microvm.sh         # RISC-V KVM 宿主机内一键拉起 MicroVM（QEMU/真机通用）
│   └── run-demo.sh               # 打包临时 /work 盘并进入交互式 QEMU RISC-V 宿主机
├── tests/                        # 自动化验收、Rust 测试、seccomp 探针、故障注入、长稳与基准
│   ├── run_in_host.py            # 非交互式 QEMU RISC-V KVM 宿主机执行框架
│   ├── run-all.sh                # 全量端到端顺序回归测试套件
│   ├── test-rust.sh              # 格式/Clippy + 78 项 Rust/KVM 单元与集成测试
│   ├── seccomp/test-default.sh   # 四类线程内嵌 BPF 策略校验与 SIGSYS 负例测试
│   ├── test-failures.sh          # 5 项故障注入测试（验证断言无误报）
│   ├── soak.sh                   # 多轮连续启动/快照/恢复稳定性测试（支持 SNAPSHOT_IO=1）
│   └── bench-riscv.sh            # 统一口径冷启动 / RSS / Block / Net / Snapshot 基准测试
└── docs/                         # 技术架构、构建指南、安全策略、内核问题记录与评测报告
    ├── architecture.md           # RISC-V 虚拟化机制与 Firecracker 架构设计
    ├── build.md                  # 多平台构建、原生 RISC-V、Docker 与离线缓存指南
    ├── seccomp.md                # 四线程默认 seccomp 策略设计与验证方法
    ├── kernel-quirks-and-fixes.md# Linux 6.12 RISC-V KVM 内核特性、不变量与工程修复
    └── benchmarks.md             # 统一口径性能评测方法与实测数据
```

---

## 快速上手

### 方式 A：x86_64 Linux / WSL2（QEMU RISC-V KVM 实验环境）

```bash
# 1. 检查或安装宿主机基础包、uv 与 Rust riscv64 目标（无 sudo 时用 --check 查看依赖）
./scripts/bootstrap-host.sh --install

# 2. 非 root 串行构建工具链、QEMU、主客内核/根盘与 Firecracker（默认 -j16）
./scripts/build-all.sh

# 修改 firecracker/ 或 minivmm/ Rust 代码后的快速增量重编：
./scripts/build-all.sh --vmm-only
```

### 方式 B：原生 RISC-V 64 Linux 宿主机（真实 `/dev/kvm` 硬件）

```bash
# 自动跳过 QEMU 与 Host 镜像，仅准备 libseccomp、Guest 镜像并原生构建 Firecracker
./scripts/bootstrap-host.sh --install
./scripts/build-all.sh

# 直接在当前 RISC-V 宿主机启动 4 核 256 MiB MicroVM
./scripts/launch-microvm.sh 4 256
```

### 方式 C：Docker 容器（macOS / ARM64 / 其他发行版）

```bash
docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
docker run --rm -it --platform linux/amd64 -v "$PWD:/workspace" fc-riscv-dev
# 容器内执行 ./scripts/build-all.sh && ./tests/run-all.sh
```

更多环境细节、离线源码归档与 Cargo vendor 配置请参见 [`docs/build.md`](docs/build.md)。

---

## 自动化验证与交互体验

### 1. 运行自动化验证套件（x86_64 QEMU 实验环境）

```bash
./tests/run-all.sh                           # 全量端到端回归（约 3–4 分钟）
./tests/test-rust.sh                         # 78 项 Rust 格式/Clippy/单测 + KVM 集成测试
./tests/seccomp/test-default.sh              # 四类线程严格 seccomp BPF 与 SIGSYS 负例测试
./tests/test-failures.sh                     # 5 项故障注入验证
python3 -m unittest discover -s tests        # 基准解析器单元测试
SNAPSHOT_IO=1 SOAK_ROUNDS=8 ./tests/soak.sh  # 8 轮持续写盘四核快照稳定性测试
./tests/bench-riscv.sh                       # 统一口径性能评测（输出 tests/bench-summary.json）
```

### 2. 在 RISC-V 宿主机内交互式体验 Firecracker

在 x86_64 开发机执行 `./scripts/run-demo.sh`（自动挂载一次性 `/work` 磁盘并进入 QEMU RISC-V KVM 宿主机），退出 QEMU 后临时写入自动丢弃：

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

## 技术文档

- **[架构设计 (`docs/architecture.md`)](docs/architecture.md)**：H-Extension、SBI v2.0、AIA（APLIC + IMSIC）、Guest 内存布局、动态 FDT、Virtio-MMIO、快照恢复与 MiniVMM 对比。
- **[构建与环境指南 (`docs/build.md`)](docs/build.md)**：x86_64 QEMU、原生 RISC-V 64、Docker 容器以及离线源码归档 / Cargo vendor 配置。
- **[Seccomp 安全策略 (`docs/seccomp.md`)](docs/seccomp.md)**：四类线程（`vmm`/`api`/`vcpu`/`blk_worker`）默认白名单设计与内核态 `SIGSYS` 验证。
- **[Linux 6.12 KVM 特性与工程修复 (`docs/kernel-quirks-and-fixes.md`)](docs/kernel-quirks-and-fixes.md)**：`KVM_IRQFD` 边沿卡死与并发脉冲互斥、AIA 模式与 64 位 IMSIC 语义、`vcpu_timer.c` 恢复顺序、ACPI 低端内存隔离及安全边界加固。
- **[性能评测报告 (`docs/benchmarks.md`)](docs/benchmarks.md)**：统一口径冷启动/恢复加速比（`2.95×`）、VMM RSS（低至 `7.94 MiB`）与 Virtio 磁盘/网络实测数据。

---

## 开源协议

本项目基于 [Apache License 2.0](LICENSE) 开源，与上游 AWS Firecracker 保持一致。完整的版权与第三方组件声明见 [NOTICE](NOTICE) 及 [`firecracker/THIRD-PARTY`](firecracker/THIRD-PARTY)。
