# syntax=docker/dockerfile:1
# The Basalt server image: the engine built for one CUDA architecture, the Python server and its pinned dependencies.
# Both stages keep the tree at /opt/basalt: `basalt serve` runs the server from the tree it was built in.

ARG CUDA_VERSION=13.0.2
ARG UBUNTU=ubuntu24.04

FROM nvidia/cuda:${CUDA_VERSION}-base-${UBUNTU} AS build
ARG CUDA_VERSION
ARG CUDA_ARCH=86
ARG BUILD_JOBS=
# The distribution's CMake predates CUDA 13; Kitware's release build is used instead.
ARG CMAKE_VERSION=4.5.1
ARG CMAKE_SHA256=83b71181fb62b4fe8f26067a9321448572e7a43bd04ff6c7f54a24c33698f16d
ENV DEBIAN_FRONTEND=noninteractive
RUN v=$(echo "${CUDA_VERSION}" | cut -d. -f1,2 | tr . -) \
 && apt-get update \
 && apt-get install -y --no-install-recommends ninja-build g++ curl ca-certificates \
      cuda-nvcc-${v} cuda-cudart-dev-${v} cuda-crt-${v} cuda-cccl-${v} cuda-nvrtc-dev-${v} libcublas-dev-${v} \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL -o /tmp/cmake.tar.gz \
      "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VERSION}/cmake-${CMAKE_VERSION}-linux-x86_64.tar.gz" \
 && echo "${CMAKE_SHA256}  /tmp/cmake.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/cmake.tar.gz -C /usr/local --strip-components=1 \
 && rm /tmp/cmake.tar.gz
WORKDIR /opt/basalt
COPY . .
RUN cuda_home=/usr/local/cuda-$(echo "${CUDA_VERSION}" | cut -d. -f1,2) \
 && cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
      -DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCH} -DCMAKE_CUDA_COMPILER=${cuda_home}/bin/nvcc \
 && cmake --build build ${BUILD_JOBS:+-j ${BUILD_JOBS}}

FROM nvidia/cuda:${CUDA_VERSION}-base-${UBUNTU}
ARG CUDA_VERSION
ENV DEBIAN_FRONTEND=noninteractive
RUN v=$(echo "${CUDA_VERSION}" | cut -d. -f1,2 | tr . -) \
 && apt-get update \
 && apt-get install -y --no-install-recommends libcublas-${v} python3 python3-venv tini curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/basalt
COPY requirements.txt ./
RUN python3 -m venv .venv && .venv/bin/pip install --no-cache-dir -r requirements.txt
COPY LICENSE THIRD_PARTY_LICENSES ./
COPY data data
COPY tools tools
COPY serve serve
COPY docker docker
RUN .venv/bin/python -m compileall -q serve tools
COPY --from=build /opt/basalt/bin bin
COPY --from=build /opt/basalt/build/basalt-device build/basalt-device

# HOME holds the server's unpacked model files (~/.cache/basalt), so they persist with the config.
ENV HOME=/config PYTHONUNBUFFERED=1
# Where a missing model file is downloaded from: the pack revision whose files are model-file version 1, the version
# this engine reads.
ENV BASALT_HF_REPO=jesdga/Qwen3.8-Flash-Next-Basalt \
    BASALT_HF_REVISION=a229744b82e18c3e12057ab944062c0c713c7006
# Links a pushed image's GHCR package to this repository.
LABEL org.opencontainers.image.source=https://github.com/wickeddoc/basalt-ampere
EXPOSE 8088
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s \
  CMD .venv/bin/python -c "import json,sys,urllib.request; r=urllib.request.urlopen('http://127.0.0.1:8088/health',timeout=4); sys.exit(json.load(r).get('service')!='basalt')"
ENTRYPOINT ["/usr/bin/tini", "--", "bash", "/opt/basalt/docker/entrypoint.sh"]
