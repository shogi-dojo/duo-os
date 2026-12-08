# Build environment for the Duo 2 kernel, DTBs and firmware tools.
# On an x86_64 host it cross-compiles; on an arm64 host (an Apple Silicon Mac's
# Linux VM, vm/lima) the native gcc already provides the aarch64-linux-gnu-*
# names the build scripts use, so no cross toolchain is installed.
FROM ubuntu:24.04
ARG TARGETARCH
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential bison flex bc \
        $([ "$TARGETARCH" = arm64 ] || echo gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu) \
        libssl-dev libelf-dev device-tree-compiler python3 python3-dev python3-pip python3-venv swig cpio kmod \
        git ca-certificates xz-utils zstd lz4 rsync file \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /work
