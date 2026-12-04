# Test image for the upstreamwatch cases: fresh ubuntu:22.04 (pinned by digest) + what pft-upstreamwatch and its
# pytest fixtures need. The installer cases (vulnscan, patch) run on the plain pinned ubuntu:22.04 image.
FROM ubuntu@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
      python3 python3-pytest jq curl ca-certificates >/dev/null && rm -rf /var/lib/apt/lists/*
