# 从新克隆构建 Firecracker on RISC-V

## 开发机准备

在 x86_64 Linux 上使用 Bash，从仓库根目录执行命令。开发环境为 Ubuntu 22.04、Rust 1.97.1、uv 0.12.17。需要能访问源码站点、Git 和软件包索引，构建脚本无需 sudo。

- 确保已安装 Git、curl、Python 3、uv、Cargo、rustc，以及 GCC/G++、make、m4、pkg-config、flex、bc、Perl、file、tar、xz、bzip2、gzip、cpio 和 e2fsprogs。
- 准备 GLib、zlib、OpenSSL 的开发文件和 libclang。非标准位置的 libclang 可用 `LIBCLANG_PATH` 指定。
- 如使用 rustup，执行 `rustup target add riscv64gc-unknown-linux-musl`。已有 Rust 工作区时，检查当前工具链是否也装有该目标。

## 构建与验证

```bash
./scripts/build-all.sh
./tests/run-all.sh
```

构建脚本先调用 `scripts/prepare-deps.sh` 和 `scripts/prepare-firecracker.sh`。前者校验并准备 Bootlin musl SDK、CMake、gperf、libseccomp 和所需源码。后者获取固定的 Firecracker 上游提交，应用 `patches/` 中的 RISC-V 移植补丁，并将上游的工具链配置保留为 `rust-toolchain.toml.upstream`。需要单独调试时可依次运行这两个脚本，然后执行 `source env.sh` 加载交叉编译环境。

- `JOBS=8 ./scripts/build-all.sh` 限制并行编译任务数。默认值为 16。
- `FORCE=1 ./scripts/build-all.sh` 重新构建主客内核和文件系统。已安装的工具、BusyBox 和 curl 仍会复用。Rust 产物由 Cargo 增量更新，输出到各自的 `target/riscv64gc-unknown-linux-musl/release/`。
- `./scripts/prepare-deps.sh --check` 只检查主机依赖、已安装的 SDK、CMake、libseccomp 和当前构建仍需读取的归档。检查不下载文件，也不检查 Firecracker 工作树或 Cargo 缓存。

## 缓存与已有工作树

源码归档存放在 `src-deps/`。默认版本、下载地址和基于本地构建归档计算的 SHA-256 见 [source-archives.sha256](../scripts/source-archives.sha256)。可提前按 URL 的文件名放置归档。脚本会拒绝校验失败的文件，保留原件供排查。已有的解压目录和已安装产物会直接复用。Python 包和 Rust 依赖各自使用 uv 和 Cargo 缓存。

如果使用 `KVER`、`BB_VER`、`CURL_VER` 或 `QEMU_VER` 测试其他版本，在新的工作目录中为相应归档补充校验值和下载地址，避免读到旧版构建产物。

`firecracker/` 是独立工作树。若已存在，脚本保留其内容并检查移植文件。先用 `git -C firecracker status --short` 核对本地更改，特别注意 `.cargo/config.toml` 和 `rust-toolchain.toml`。若需验证补丁能否从头应用，另选干净的根仓库副本，保留现有源码和构建缓存。

如有镜像仓库，可将 `FC_UPSTREAM` 设为含固定提交的 Git 地址。首次准备时，`FC_VENDOR_DIR` 可指定与 `Cargo.lock` 匹配的 Cargo vendor 目录。换到另一份仓库时，先执行 `unset FC_RV_ROOT`，以免误用旧路径。
