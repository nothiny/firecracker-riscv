# RISC-V 默认 seccomp 策略与验证

## 策略来源

本移植以 Firecracker 上游提交 `4c4355622379786165d92128ee3c452cc8362fd1` 的
`resources/seccomp/aarch64-unknown-linux-musl.json` 为起点。RISC-V 策略直接保存在本仓库的
[`firecracker/resources/seccomp/riscv64gc-unknown-linux-musl.json`](../firecracker/resources/seccomp/riscv64gc-unknown-linux-musl.json)
中。构建时，开发机上的 `seccompiler` 调用 libseccomp
为目标架构生成 BPF，Firecracker 把编译结果嵌入可执行文件。

四类线程各用一份允许列表。未匹配的调用触发 `SIGSYS`。RISC-V 的构建脚本会检查策略文件、
四类线程、默认动作和非空规则，即使启用调试信息也会检查。缺文件、缺任一线程或使用
`unimplemented.json` 的全放行策略都会导致构建失败。

| 线程 | 策略 | 关键调用 |
|---|---|---|
| 主线程 | `vmm` | 设备事件、AIA 状态、快照文件 |
| API | `api` | Unix 套接字与事件循环 |
| 虚拟 CPU | `vcpu` | `KVM_RUN`、寄存器与多核状态 |
| 独立块设备工作线程 | `blk_worker` | 磁盘读写与完成通知 |

RISC-V 端对串口和 Virtio-MMIO 中断使用 `KVM_IRQ_LINE`。只有 `vmm`、`vcpu` 和
`blk_worker` 允许这一 `ioctl` 请求号。策略去掉了参考文件中用于 Nitro Enclaves、
VFIO、`KVM_IRQFD` 和 MSI 路由的专用规则。

## 复现验证

按[构建指南](build.md)准备环境，在根目录用 Bash 执行。以下命令为每次运行新建日志目录。

```bash
./scripts/build-all.sh
export FC_LOG_DIR="$(mktemp -d)"
echo "$FC_LOG_DIR"
./tests/seccomp/test-default.sh
./tests/run-all.sh
```

1. [负例测试](../tests/seccomp/test-default.sh) 重新生成策略，确认完整 BPF 包含在
   release 二进制中，再将四份过滤器分别交给 RISC-V Linux 内核执行。
   [探针](../tests/seccomp/probe.c)在隔离的子进程先调用允许的 `gettid`，成功写入标记后再调用
   未列入规则的 `getppid`。父进程同时要求标记存在和子进程收到 `SIGSYS`。
   `seccomp.log` 应有四条 `PASS`。全放行策略会让 `getppid` 返回，测试随即失败。
2. [Phase 3](../tests/phase3-autorun.sh) 用默认参数启动 Firecracker 并为根盘指定
   `num_queues=1`，让块设备使用独立线程。Guest 启动后，脚本逐个读取
   `/proc/<pid>/task/<tid>/status`，要求四类线程均存在，且 `Seccomp=2`、`NoNewPrivs=1`。
   单靠这两个字段无法识别全放行过滤器，因此需要单独运行负例测试。
3. Phase 4–7 在默认过滤器下验证重复启动、块设备与网络、多核和快照恢复。
   可在 `phase3.log` 至 `phase7.log` 中检查各阶段结果和异常退出信息。

探针默认读取 `firecracker/target/`。若手动使用独立 Cargo 输出目录构建，可针对探针设置
`CARGO_TARGET_DIR`。使用默认构建脚本时，确保该变量未指向其他目录。

## 更新与局限

升级上游、Rust、musl 或 libseccomp 时，重新检查各线程实际需要的系统调用。若日志出现
`bad syscall`，先定位线程、调用号和参数，再为需要该功能的线程补充最小规则。
对 `ioctl` 按请求号约束，记录用途并补充可触发该路径的回归测试。更新策略后，
重新构建并跑上述两组测试。

本次在 QEMU TCG 模拟的 RISC-V Linux 6.12 宿主机上验证了四份策略和 Phase 3–7。
测试覆盖一个拒绝样例和项目常用功能，尚未穷举所有调用、参数组合或可选设备，也未在
原生 RISC-V 硬件上验证。上述结果仅适用于默认策略，不涵盖自定义过滤器或关闭 seccomp 的启动方式。
