#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/lib.sh
. "$repo/test/vm/lib.sh"

recipes=${VM_RECIPES:-$repo/test/vm}
out=${VM_OUT:-$repo/out/vm}

# run_in_use <run directory> <process id>: whether the run.sh or shell.sh that made the directory still runs, or the
# run's QEMU does, which a killed run.sh leaves behind. The script is told by its command line, not by kill -0,
# which fails for another user's process and succeeds for a process that reused the id.
run_in_use() {
  local args=() arg
  if mapfile -d '' args 2>/dev/null <"/proc/$2/cmdline"; then
    for arg in "${args[@]}"; do
      case ${arg##*/} in
        run.sh | shell.sh) return 0 ;;
      esac
    done
  fi
  RUN_DIR=$1 vm_qemu_pid >/dev/null
}

for build in "$recipes"/*/build.sh; do
  [ -f "$build" ] || continue
  image=$(basename "$(dirname "$build")")
  if ! hash=$("$repo/test/vm/hash.sh" "$image"); then
    warning "could not hash the $image recipe, leaving its images"
    continue
  fi
  # Like a build or a fetch, prune only once the current recipe has its image, so that one image is always left.
  if ! vm_image_ready "$out/$image-$hash"; then
    info "no $image image for the current recipe yet, leaving the others"
    continue
  fi
  vm_prune_images "$image" "$hash"
done

for run in "$out"/runs/*; do
  [ -d "$run" ] || continue
  # run.sh and shell.sh name it <image>-<scenario>-<UTC time>-<their process id>, and run.sh adds -2, -3 and so on
  # for a scenario named twice. Any other directory is not theirs to remove.
  [[ ${run##*/} =~ -[0-9]{8}T[0-9]{6}Z-([0-9]+)(-[0-9]+)?$ ]] || continue
  if run_in_use "$run" "${BASH_REMATCH[1]}"; then
    info "$run is in use, leaving it"
    continue
  fi
  if rm -rf --one-file-system "$run" 2>/dev/null; then
    info "removed $run"
  else
    warning "could not remove $run, delete it by hand"
  fi
done
