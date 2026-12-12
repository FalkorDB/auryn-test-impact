# Dev runner image for act: FalkorDB's own toolchain (the deps-base stage of its build/Dockerfile:
# Debian trixie, clang 23 from apt.llvm.org, a static libomp from build/libomp.sh, rustup), plus
# what act needs to run a workflow's actions (node, git). Built by dev/act.sh from the fixture.
FROM debian:trixie-slim
ARG CLANG_MAJOR=23
ARG RUST_TOOLCHAIN=1.100.1
ENV DEBIAN_FRONTEND=noninteractive PATH="/root/.cargo/bin:${PATH}"
RUN apt-get update -y && \
    apt-get install -y --no-install-recommends ca-certificates libssl3 openssl lsb-release gnupg wget && \
    wget -q https://apt.llvm.org/llvm.sh && chmod +x llvm.sh && ./llvm.sh "${CLANG_MAJOR}" && rm llvm.sh && \
    apt-get update -y && \
    apt-get install -y git make cmake curl zlib1g zlib1g-dev libzstd-dev libssl-dev \
      libpolly-${CLANG_MAJOR}-dev libc++-${CLANG_MAJOR}-dev libc++abi-${CLANG_MAJOR}-dev \
      nodejs jq python3 python3-venv python3-pip sudo && \
    rm -rf /var/lib/apt/lists/*
COPY libomp.sh /tmp/libomp.sh
RUN V=$(clang-${CLANG_MAJOR} --version | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) && \
    CC=clang-${CLANG_MAJOR} CXX=clang++-${CLANG_MAJOR} /tmp/libomp.sh "$V" && rm /tmp/libomp.sh
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain "${RUST_TOOLCHAIN}" \
      --component llvm-tools-preview
ENV CC=clang-${CLANG_MAJOR} CXX=clang++-${CLANG_MAJOR} LIBOMP_PREFIX=/opt/libomp
