# Reproducible x86_64 Linux development container for Firecracker on RISC-V.
# Useful on macOS (Apple Silicon via --platform linux/amd64), Windows, or Linux
# hosts where you prefer not to install system dev headers globally.
#
# Build:
#   docker build --platform linux/amd64 -f docker/Dockerfile -t fc-riscv-dev .
# Run:
#   docker run --rm -it --platform linux/amd64 -v "$PWD:/workspace" fc-riscv-dev
FROM --platform=linux/amd64 ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    curl \
    build-essential \
    m4 \
    pkg-config \
    flex \
    bc \
    perl \
    file \
    python3 \
    tar \
    xz-utils \
    bzip2 \
    gzip \
    cpio \
    e2fsprogs \
    libglib2.0-dev \
    zlib1g-dev \
    libssl-dev \
    libclang-dev \
  && rm -rf /var/lib/apt/lists/*

# Use an existing non-root user (ubuntu in 24.04) or create dev
RUN id -u ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu
USER ubuntu
ENV HOME=/home/ubuntu
ENV PATH="/home/ubuntu/.cargo/bin:/home/ubuntu/.local/bin:${PATH}"

RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
  && curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable \
  && rustup target add riscv64gc-unknown-linux-musl \
  && rustup component add rustfmt clippy

WORKDIR /workspace
CMD ["/bin/bash"]
