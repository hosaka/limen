#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

out=$tmp/out
chmod 777 "$tmp"

# A stand-in for sudo or doas: it records what it was asked to run and runs nothing.
stub=$tmp/stub-sudo
calls=$tmp/stub-calls
cat >"$stub" <<STUB
#!/bin/bash
printf '%s\n' "\$@" >"$calls"
STUB
chmod 755 "$stub"

# A tool that runs the script without making it root.
passthrough=$tmp/stub-passthrough
printf '#!/bin/bash\nexec "$@"\n' >"$passthrough"
chmod 755 "$passthrough"

# Only what build.sh runs before the root check (and setpriv, for the drop to nobody) is on this PATH.
bare=$tmp/bare
mkdir "$bare"
for tool in id dirname setpriv; do
  ln -s "$(command -v "$tool")" "$bare/$tool"
done

# check_elevation <image> <mirror variable>
check_elevation() {
  local image=$1 mirror=$2 recipe status expected msg
  recipe=$(cd "test/vm/$image" && pwd)

  rm -f "$calls"
  status=0
  (
    export "$mirror=https://mirror.example/$image"
    VM_SUDO=$stub VM_OUT=$out OVMF_DIR=/ovmf run_unprivileged "test/vm/$image/build.sh" --some-arg "two words" \
      >/dev/null 2>&1
  ) || status=$?
  t_eq 0 "$status" "$image: build.sh as a normal user exits 0 through VM_SUDO"
  expected=$(printf '%s\n' env "$mirror=https://mirror.example/$image" "VM_OUT=$out" OVMF_DIR=/ovmf \
    LIMEN_BUILD_ELEVATED=1 /bin/bash "$recipe/build.sh" --some-arg "two words")
  t_eq "$expected" "$(cat "$calls" 2>/dev/null || true)" \
    "$image: build.sh hands its settings and arguments to the privilege tool"
  t_fails "$image: build.sh as a normal user creates nothing" test -e "$out"

  # Unset settings reach the re-run as empty values, which build.sh treats as unset.
  rm -f "$calls"
  (
    unset VM_OUT OVMF_DIR "$mirror"
    VM_SUDO=$stub run_unprivileged "test/vm/$image/build.sh" >/dev/null 2>&1
  )
  expected=$(printf '%s\n' env "$mirror=" VM_OUT= OVMF_DIR= LIMEN_BUILD_ELEVATED=1 /bin/bash "$recipe/build.sh")
  t_eq "$expected" "$(cat "$calls" 2>/dev/null || true)" "$image: unset settings are handed over empty"

  # A tool that runs the script without making it root must not send build.sh round again.
  status=0
  msg=$(VM_SUDO=$passthrough VM_OUT=$out run_unprivileged timeout 10 "test/vm/$image/build.sh" 2>&1) || status=$?
  t_eq 1 "$status" "$image: build.sh exits 1 when the privilege tool does not make it root"
  t_eq "[build.sh] the privilege tool did not run build.sh as root" "$msg" "$image: build.sh names the problem"

  status=0
  msg=$(
    unset VM_SUDO
    export PATH=$bare VM_OUT=$out
    run_unprivileged /bin/bash "test/vm/$image/build.sh" 2>&1
  ) || status=$?
  t_eq 1 "$status" "$image: build.sh without sudo and doas exits 1"
  t_eq "[build.sh] must run as root, and neither sudo nor doas is available" "$msg" \
    "$image: build.sh names the problem"
  t_fails "$image: build.sh without sudo and doas creates nothing" test -e "$out"
}

check_elevation void XBPS_MIRROR_URL
check_elevation arch ARCH_MIRROR_URL

# build.sh needs root to run, so its snapper setup is checked in the text.
t_ok "build.sh installs snapper in the base system" grep -qE '^xbps_install .* base-system .*\bsnapper\b' test/vm/void/build.sh
t_ok "build.sh installs dbus in the base system" grep -qE '^xbps_install .* base-system .*\bdbus\b' test/vm/void/build.sh
t_ok "build.sh enables dbus next to sshd and dhcpcd" grep -qE '^for service in .*\bdbus\b' test/vm/void/build.sh
t_ok "build.sh has a configuring snapper step" grep -q '^step "configuring snapper"' test/vm/void/build.sh
t_done
