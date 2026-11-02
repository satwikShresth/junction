#!/bin/bash
# Builds PostgreSQL 16 twice from /data/src/postgres (out-of-tree):
#   vanilla      - stock build, the Linux baseline
#   execbackend  - EXEC_BACKEND (each backend is fork+exec'd and rebuilds its
#                  state, instead of inheriting it through fork) and poll()
#                  latches instead of epoll/signalfd. This is the variant for
#                  Junction.
set -e
SRC=/data/src/postgres
build() {
  name=$1; shift
  mkdir -p /data/build/$name && cd /data/build/$name
  $SRC/configure --prefix=/data/pg/$name --enable-debug --without-icu \
    CFLAGS="-O2 -g" "$@" > configure.log
  make -s -j"$(nproc)" world-bin > make.log 2>&1
  make -s install-world-bin > install.log 2>&1
  echo "$name: $(/data/pg/$name/bin/postgres --version)"
}
build vanilla
build execbackend CPPFLAGS="-DEXEC_BACKEND -DWAIT_USE_POLL"
