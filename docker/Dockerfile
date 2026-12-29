# TwimShelf Linux server: the Rust core and the web app on one port.
#
#   scripts/build.sh docker            (passes the pinned Rust and Node versions, see below)
#   docker run -d -p 2778:2778 -v /path/to/data:/data twimshelf
#
# /app holds the program (server + web app), /data everything it keeps (see docker/README.md).
# The version is the server's own (server/Cargo.toml), which the server reports and the image's
# tags and label carry (scripts/build.sh docker builds and saves it; pass it as VERSION by hand).
# The tools are the repository's pinned ones: RUST_VERSION from rust-toolchain.toml, NODE_VERSION
# from web/.node-version (docker build --build-arg RUST_VERSION=… --build-arg NODE_VERSION=… by hand).
#
# On-device AI tagging runs on the GPU the container is given (docker/README.md, GPU), one image
# for all of them, amd64 and arm64: AMD and Intel through /dev/dri (Vulkan, Mesa's drivers), NVIDIA
# through the NVIDIA Container Toolkit (Vulkan, or CUDA once downloaded on the AI page: it is kept in
# /data, so a new image does not lose it). Without a GPU, on-device AI is off (never the
# processor); services still tag.

ARG RUST_VERSION
ARG NODE_VERSION

# ---- the server: the core with HEIC/AVIF, built from pinned sources ----
FROM rust:${RUST_VERSION}-bookworm AS server
RUN apt-get update && apt-get install -y --no-install-recommends cmake ninja-build nasm meson pkg-config g++ && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Cargo.toml Cargo.lock rust-toolchain.toml ./
COPY core core
COPY server server
# owner/name of a GitHub build: the web page then tells of newer releases (empty: never looks)
ARG TL_UPDATE_REPO=""
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    export TL_UPDATE_REPO="$TL_UPDATE_REPO" && \
    cargo build -p tl-server --release --locked && cp target/release/twimshelf-server /twimshelf-server

# ---- llama.cpp (core/engines/llama) with Vulkan, on what runs it below ----
# The libraries find each other where they lie ($ORIGIN): the core opens libtl_llama.so in
# /app/llama. CUDA is a download of its own (build.sh cuda-pack, core/src/ai/cuda.rs).
FROM ubuntu:24.04 AS llama
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates cmake ninja-build g++ git glslc libvulkan-dev && \
    rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY core/engines/llama core/engines/llama
RUN --mount=type=cache,id=llama-vulkan,target=/src/llama-build \
    cmake -S core/engines/llama -B /src/llama-build -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON -DCMAKE_INSTALL_RPATH='$ORIGIN' \
      -DTL_LLAMA_VULKAN=ON -DTL_LLAMA_VULKAN_HEADERS=ON -DTL_LLAMA_CUDA=OFF && \
    cmake --build /src/llama-build --target tl_llama && \
    mkdir -p /llama && \
    find /src/llama-build -maxdepth 4 \( -type f -o -type l \) \
      \( -name 'libtl_llama.so*' -o -name 'libllama.so*' -o -name 'libmtmd.so*' -o -name 'libllama-common.so*' -o -name 'libggml*.so*' \) \
      -exec cp -P {} /llama/ \; && \
    test -e /llama/libggml-vulkan.so

# ---- the web app: the React front end (web/) ----
FROM node:${NODE_VERSION}-bookworm-slim AS web
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
COPY web/packages/core/package.json packages/core/package.json
COPY web/app/package.json app/package.json
COPY web/electron/package.json electron/package.json
# the desktop app's packages (Electron) are not needed here
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund --workspace app --include-workspace-root=false --ignore-scripts
COPY web/tsconfig.base.json ./
COPY web/packages packages
COPY web/app app
RUN npm run build -w app

# ---- what runs: Ubuntu 24.04 (the C library llama.cpp was built against above) ----
FROM ubuntu:24.04
ARG VERSION=dev
LABEL org.opencontainers.image.title="TwimShelf" \
      org.opencontainers.image.description="TwimShelf Linux server: the library and the web app" \
      org.opencontainers.image.source="https://github.com/XGWYTWGDYU/TwimShelf" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}"
# Vulkan: the loader and Mesa's drivers (AMD's RADV, Intel's ANV). Mesa's software renderer goes:
# it is the processor, which models never run on.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates tini libgomp1 libvulkan1 mesa-vulkan-drivers libx11-6 libxext6 && \
    rm -rf /var/lib/apt/lists/* /usr/share/vulkan/icd.d/lvp_icd.*.json
COPY --from=server /twimshelf-server /app/twimshelf-server
COPY --from=llama /llama /app/llama
# `docker exec -it <container> twimshelf passwd`
RUN ln -s /app/twimshelf-server /usr/local/bin/twimshelf
COPY --from=web /src/web/app/dist /app/web
COPY docker/entrypoint.sh /app/entrypoint.sh
# (what the NVIDIA Container Toolkit brings in: CUDA's driver, and Vulkan's, which its default leaves out)
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics
ENV TL_DATA=/data TL_WEB=/app/web TL_PORT=2778
VOLUME /data
EXPOSE 2778
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s CMD ["/app/twimshelf-server", "--health"]
ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]
