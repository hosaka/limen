#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/log.sh
. "$(dirname "$0")/log.sh"

root=${VM_RECIPES:-$(cd "$(dirname "$0")" && pwd)}
image=${1:?usage: hash.sh <image>}
dir=$root/$image

if [ ! -f "$dir/build.sh" ]; then
  error "no image recipe test/vm/$image/build.sh"
fi

cd "$dir"
export LC_ALL=C
# Dotfiles and *~ are what editors leave next to the files they edit, not part of the recipe.
find . -type f ! -path './scenarios/*' ! -path ./lib.sh ! -name '.*' ! -name '*~' -print0 | sort -z |
  while IFS= read -r -d '' file; do
    printf '%s\0' "${file#./}"
    cat "$file"
  done | sha256sum | cut -c1-12
