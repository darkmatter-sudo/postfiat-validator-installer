#!/usr/bin/env bash
# Runs INSIDE the throwaway build container: the pr-check.yml build steps (postfiatd PR #45/#46 review).
# /src = postfiatd worktree, CONAN_HOME=/conan (persistent cache), JOBS = make parallelism.
set -uo pipefail
cd /src || exit 2
echo "== toolchain"
gcc --version | head -1; g++ --version | head -1; cmake --version | head -1; conan --version
echo "nproc=$(nproc) JOBS=${JOBS} mem_limit_bytes=$(cat /sys/fs/cgroup/memory.max 2>/dev/null)"
echo "src_head=$(git -c safe.directory=/src rev-parse HEAD)"
t0=$(date +%s)
echo "== conan profile detect"
conan profile detect --force || exit 3
echo "== conan install"
mkdir -p .build && cd .build || exit 4
conan install .. --output-folder . --build missing \
  --settings build_type=Release \
  --settings compiler.version=13 \
  --settings compiler.cppstd=20 \
  --settings compiler.libcxx=libstdc++11 || { echo "conan install rc=$?"; exit 5; }
t1=$(date +%s); echo "conan_install_seconds=$((t1-t0))"
echo "== cmake configure"
# EXTRA_LDFLAGS (optional): linker memory-reduction flags only (e.g. GNU ld --no-keep-memory);
# changes link.txt only, so compiled objects are reused and only the final link re-runs.
[ -n "${EXTRA_LDFLAGS:-}" ] && echo "extra_ldflags=${EXTRA_LDFLAGS}"
# EXTRA_CXXFLAGS (optional): appended to every target's compile flags via CMAKE_CXX_FLAGS, e.g. GCC
# --param ggc-min-expand/ggc-min-heapsize (garbage-collector tuning only; generated code unchanged)
# so the largest test TUs stay under the container memory cap at -j1.
[ -n "${EXTRA_CXXFLAGS:-}" ] && echo "extra_cxxflags=${EXTRA_CXXFLAGS}"
cmake -DCMAKE_TOOLCHAIN_FILE:FILEPATH=build/generators/conan_toolchain.cmake \
  -DCMAKE_BUILD_TYPE=Release -Dxrpld=ON -Dtests=ON \
  ${EXTRA_LDFLAGS:+"-DCMAKE_EXE_LINKER_FLAGS=${EXTRA_LDFLAGS}"} \
  ${EXTRA_CXXFLAGS:+"-DCMAKE_CXX_FLAGS=${EXTRA_CXXFLAGS}"} .. || { echo "cmake rc=$?"; exit 6; }
t2=$(date +%s); echo "cmake_configure_seconds=$((t2-t1))"
echo "== build"
# MAKE_OVERRIDE (optional): one make variable assignment, e.g. CXX_FLAGS=... with GCC ggc params
# (garbage-collector tuning only; generated code unchanged) for TUs not yet built.
if [ -n "${MAKE_OVERRIDE:-}" ]; then
  echo "make_override=${MAKE_OVERRIDE}"
  cmake --build . -j "${JOBS}" -- "${MAKE_OVERRIDE}"; rc=$?
else
  cmake --build . -j "${JOBS}"; rc=$?
fi
t3=$(date +%s); echo "cmake_build_seconds=$((t3-t2)) build_rc=$rc total_seconds=$((t3-t0))"
ls -l postfiatd 2>/dev/null && sha256sum postfiatd
exit $rc
