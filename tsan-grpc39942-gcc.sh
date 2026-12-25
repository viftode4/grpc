#!/usr/bin/env bash
# TSan build of grpc v1.72.0 C-core plus a fork repro for grpc #39942
# (SIGABRT in WorkStealingThreadPoolImpl::Quiesce after fork). Made by SLIME.
set -uo pipefail
W="$PWD"
SRC="$W/grpc"; BUILD="$W/build"; INST="$W/install"
if [ ! -d "$SRC" ]; then
  git clone --depth 1 --branch v1.72.0 --recurse-submodules --shallow-submodules \
    https://github.com/grpc/grpc "$SRC" || exit 1
fi
TSAN="-fsanitize=thread -g -O1 -fno-omit-frame-pointer"
cmake -S "$SRC" -B "$BUILD" -G "Unix Makefiles" \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo \
  -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \
  -DCMAKE_C_FLAGS="$TSAN" -DCMAKE_CXX_FLAGS="$TSAN" \
  -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=thread" -DCMAKE_SHARED_LINKER_FLAGS="-fsanitize=thread" \
  -DgRPC_BUILD_TESTS=OFF -DgRPC_BUILD_CODEGEN=OFF -DgRPC_INSTALL=ON \
  -DCMAKE_INSTALL_PREFIX="$INST" > cmake.log 2>&1 || { echo "CMAKE_FAILED"; tail -30 cmake.log; exit 2; }
cmake --build "$BUILD" -j4 --target install > build.log 2>&1 || { echo "BUILD_FAILED"; tail -40 build.log; exit 3; }

cat > repro.cc <<'CC'
// Repro for grpc #39942: create and destroy grpc state, fork, use grpc in the child.
#include <grpc/grpc.h>
#include <grpc/grpc_security.h>
#include <sys/wait.h>
#include <unistd.h>
#include <cstdio>
static void use_grpc_once() {
  grpc_init();
  grpc_channel_credentials* creds = grpc_insecure_credentials_create();
  grpc_channel* ch = grpc_channel_create("127.0.0.1:1", creds, nullptr);
  grpc_channel_destroy(ch);
  grpc_channel_credentials_release(creds);
  grpc_shutdown();
}
int main() {
  for (int i = 0; i < 50; ++i) {
    use_grpc_once();
    pid_t pid = fork();
    if (pid == 0) {
      use_grpc_once();
      _exit(0);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
      std::fprintf(stderr, "child %d status %d signal %d\n", i, st, WIFSIGNALED(st) ? WTERMSIG(st) : 0);
    }
  }
  std::printf("done\n");
  return 0;
}
CC
cat > CMakeLists.txt <<'CM'
cmake_minimum_required(VERSION 3.13)
project(repro CXX)
find_package(gRPC CONFIG REQUIRED)
add_executable(repro repro.cc)
target_link_libraries(repro gRPC::grpc)
CM
cmake -S . -B rbuild -DCMAKE_PREFIX_PATH="$INST" -DCMAKE_CXX_COMPILER=g++ \
  -DCMAKE_CXX_FLAGS="-fsanitize=thread -g" -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=thread" > rcmake.log 2>&1 \
  || { echo "REPRO_CMAKE_FAILED"; tail -30 rcmake.log; exit 4; }
cmake --build rbuild -j2 > rbuild.log 2>&1 || { echo "REPRO_BUILD_FAILED"; tail -30 rbuild.log; exit 5; }
TSAN_OPTIONS="second_deadlock_stack=1 history_size=5" ./rbuild/repro > run.out 2> tsan.log
echo "exit=$?"
echo "tsan_warnings=$(grep -c 'WARNING: ThreadSanitizer' tsan.log)"
echo "quiesce_mentions=$(grep -c 'Quiesce' tsan.log)"
grep -m3 -E 'WARNING: ThreadSanitizer|SUMMARY' tsan.log
