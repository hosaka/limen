#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)

arch_install_snapshot_support
N=$(arch_create_snapshot test)
arch_boot_snapshot "$N"
arch_assert_snapshot_boot "$N" "$V"
