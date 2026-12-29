# Throwaway build image for postfiatd PR reviews (same layers as the PR #44/#53 reviews) (mirrors .github/workflows/pr-check.yml).
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install --yes --no-install-recommends gcc-13 g++-13 libssl-dev libprotobuf-dev protobuf-compiler \
      cmake make git python3 python3-venv ca-certificates curl perl pkg-config \
 && update-alternatives --install /usr/bin/gcc gcc /usr/bin/gcc-13 100 \
 && update-alternatives --install /usr/bin/g++ g++ /usr/bin/g++-13 100 \
 && update-alternatives --install /usr/bin/cc cc /usr/bin/gcc-13 100 \
 && update-alternatives --install /usr/bin/c++ c++ /usr/bin/g++-13 100 \
 && python3 -m venv /opt/conan && /opt/conan/bin/pip install --no-cache-dir 'conan>=2.17,<3' \
 && rm -rf /var/lib/apt/lists/*
ENV PATH=/opt/conan/bin:$PATH
