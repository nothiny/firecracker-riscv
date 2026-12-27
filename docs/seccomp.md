# RISC-V 默认 Seccomp 安全策略与验证

## 1. 策略设计与编译期约束

Firecracker `riscv64-port` 的默认 seccomp 策略以上游提交 `4c4355622379786165d92128ee3c452cc8362fd1` 的 `resources/seccomp/aarch64-unknown-linux-musl.json` 为起点裁剪适配，直接维护于 [`firecracker/resources/seccomp/riscv64gc-unknown-linux-musl.json`](../firecracker/resources/seccomp/riscv64gc-unknown-linux-musl.json)。

构建期间，开发机上的 `seccompiler` 调用 `libseccomp 2.6.0` 为 `riscv64` 目标生成 BPF 字节码，并由 Firecracker 编译嵌入最终静态可执行文件。`src/firecracker/build.rs` 在构建时强制校验以下不变量（包含开启调试信息的构建），任一条件不满足即中止编译：

- 策略 JSON 文件存在且包含全部四类线程定义；
- 四类线程的默认动作均为 `trap`（未授权系统调用触发 `SIGSYS`）；
- 每类线程规则非空，严禁静默回退至 `unimplemented.json` 的全放行策略。

| 线程角色 | 策略名 | 主要放行能力 |
|---|---|---|
| 主事件循环线程 | `vmm` | 设备事件、AIA 状态读写、快照文件操作 |
| 管理接口线程 | `api` | Unix Domain Socket 与事件循环 |
| 虚拟 CPU 线程 | `vcpu` | `KVM_RUN`、寄存器读写与多核状态 |
| 独立块设备工作线程 | `blk_worker` | 磁盘 I/O 与完成通知 |

由于 RISC-V 端对 NS16550A 串口和 Virtio-MMIO 设备采用 `KVM_IRQ_LINE` 电平脉冲注入中断，策略仅对 `vmm`、`vcpu` 与 `blk_worker` 放行该 `ioctl` 请求号，并移除了参考策略中仅用于 Nitro Enclaves、VFIO、`KVM_IRQFD` 和 MSI 路由的无关规则。

---

## 2. 复现验证

按[构建指南](build.md)完成构建后，在仓库根目录运行以下命令（每次运行独立保存日志）：

```bash
./scripts/build-all.sh
export FC_LOG_DIR="$(mktemp -d)"
echo "$FC_LOG_DIR"
./tests/seccomp/test-default.sh
./tests/run-all.sh
```

验证由三层组成：

1. **内嵌 BPF 与 `SIGSYS` 负例测试（[`tests/seccomp/test-default.sh`](../tests/seccomp/test-default.sh)）**：
   - 重新编译策略并逐字节校验完整 BPF 已嵌入 release 二进制；
   - 在 RISC-V Linux 内核中通过[探针程序](../tests/seccomp/probe.c)分别加载四份过滤器：隔离的子进程先调用白名单内的 `gettid` 写入标记，再调用未授权的 `getppid`。父进程同时断言标记存在且子进程因 `SIGSYS` 终止。`seccomp.log` 应出现四条 `PASS`；若是全放行过滤器，`getppid` 会正常返回并立即触发失败。
2. **运行时四线程状态核验（[`tests/phase3-autorun.sh`](../tests/phase3-autorun.sh)）**：
   - 以默认参数启动 Firecracker 并为根盘显式指定 `num_queues=1` 以拉起独立的 `blk_worker` 线程；
   - Guest 启动后逐一检查 `/proc/<pid>/task/<tid>/status`，断言四类线程全部存在且均处于 `Seccomp=2`（filter 模式）、`NoNewPrivs=1`。（单凭 `Seccomp=2` 无法区分全放行策略，因此需与第 1 步负例测试配合。）
3. **全量功能回归下的默认策略覆盖（[`tests/run-all.sh`](../tests/run-all.sh)）**：
   - 在开启默认过滤器的状态下完整执行重复启停、Virtio 块设备与网络、多核 SMP 以及快照保存/恢复等端到端测试，并在 `$FC_LOG_DIR` 下检查运行日志中无 `SIGSYS` 异常退出。

> 探针默认读取 `firecracker/target/`。若手动使用了独立 Cargo 输出目录，需同时为探针导出相同的 `CARGO_TARGET_DIR`；使用默认构建脚本时请确保该变量未指向其他路径。

---

## 3. 策略维护与已知范围

- **升级与新增系统调用**：升级上游 Firecracker、Rust 工具链、musl 或 `libseccomp` 时，或新功能引入新的系统调用 / `ioctl` 时，若运行日志出现 `bad syscall`，应先定位具体线程、系统调用号与参数，再仅为需要该能力的线程补充最小规则；对 `ioctl` 须按具体请求号约束，并同步补充可覆盖该路径的回归测试后重跑上述校验。
- **验证范围说明**：当前验证基于 QEMU TCG 模拟的 RISC-V Linux 6.12 宿主机，覆盖负例拒绝校验及项目全部常用功能路径（含单/多核启动、Virtio 块与网络、快照恢复），尚未穷举所有可选设备或参数组合，也尚未在原生 RISC-V 硬件上实测；结果仅适用于默认内嵌策略，不涵盖自定义过滤器或关闭 seccomp 的启动模式。
