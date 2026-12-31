#!/usr/bin/env bash
# Prepare an amd64 sysroot for QEMU on Apple Silicon.
set -euo pipefail
cd /work
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl zstd libedit2 libxml2 libz3-4 libpcre2-8-0 >/dev/null
bash /scripts/setup.sh /work
mkdir -p root/lib64 root/lib/x86_64-linux-gnu
cp -L /lib64/ld-linux-x86-64.so.2 root/lib64/
export LD_LIBRARY_PATH=/work/llvm/usr/lib/x86_64-linux-gnu
ldd ./crystal | awk '$2 == "=>" && $3 ~ /^\// {print $3}' | xargs cp -L -t root/lib/x86_64-linux-gnu/
