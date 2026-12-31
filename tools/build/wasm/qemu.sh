#!/usr/bin/env bash
exec /work/qemu-x86_64 -cpu max -L /work/root /work/crystal "$@"
