#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
number_limit=2

# update <command> <description>: a pre/post pair around the command, as the target system takes one around each
# update; prints the pair's numbers as snapper does, <pre>..<post>.
update() {
  local out
  out=$(vm_ok "snapper -c root create -p --command '$1' --cleanup-algorithm number --description '$2'") || return
  out=${out##*$'\n'}
  [[ $out =~ ^[0-9]+\.\.[0-9]+$ ]] || {
    fail "snapper create --command printed '$out' instead of the numbers of the pair"
    return
  }
  echo "$out"
}

# One run of the hourly cron job: a timeline snapshot, then every cleanup the config enables.
hour() {
  vm_ok "/etc/cron.hourly/snapper"
}

number_snapshots() {
  vm_ok "grep -lx '  <cleanup>number</cleanup>' /.snapshots/*/info.xml | wc -l"
}

# xml_field <element> <info.xml>
xml_field() {
  sed -n "s|^  <$1>\\(.*\\)</$1>\$|\\1|p" <<<"$2"
}

# The title and comment lines of the entries that the snapshots in /.snapshots call for, newest first: every type
# but post, which skip_types leaves out. The image has no /etc/localtime, so the titles show UTC.
expected_titles() {
  local nums num xml type date description
  nums=$(vm_ok "ls /.snapshots/*/info.xml | cut -d / -f 3 | sort -rn") || return
  for num in $nums; do
    xml=$(vm_ok "cat /.snapshots/$num/info.xml") || return
    type=$(xml_field type "$xml")
    [ "$type" != post ] || continue
    date=$(xml_field date "$xml")
    description=$(xml_field description "$xml")
    echo "//$num  ${date:0:16} UTC  ${description:-$type}"
    echo "    comment: snapper snapshot $num ($type), kernel $V"
  done
}

actual_titles() {
  local text
  text=$(vm_ok "cat $conf") || return
  awk '/^# BEGIN limen snapshots$/ { inside = 1 }
    inside && (/^\/\// || /^    comment: snapper snapshot /) { print }
    /^# END limen snapshots$/ { inside = 0 }' <<<"$text"
}

void_install_snapshot_support
vmlinuz=$(vm_ok "b2sum /boot/vmlinuz-$V")
initramfs=$(vm_ok "b2sum /boot/initramfs-$V.img")

# The target system's setup (SPEC appendix 17.6), except that the number cleanup keeps only the last update's pair and
# deletes the others at once instead of after an hour.
vm_ok "echo 'skip_types = post' >/etc/limen.conf"
vm_ok "snapper -c root set-config TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=0 TIMELINE_LIMIT_DAILY=7 \
  NUMBER_MIN_AGE=0 NUMBER_LIMIT=$number_limit NUMBER_LIMIT_IMPORTANT=$number_limit"

manual=$(vm_ok "snapper -c root create -p -d 'before the day'")
hour
pair1=$(update "xbps-install -y -i -R ${void_local_repo:?} linux6.12" "xbps-install linux6.12")
hour
pair2=$(update "echo 2 >/etc/limen-day" "xbps-install -Su")
hour
pair3=$(update "echo 3 >/etc/limen-day" "xbps-install -Su")
hour
# A cleanup through D-Bus right after a create was once seen to delete nothing, so it runs until it has deleted all it
# should.
for _ in 1 2 3 4 5; do
  count=$(number_snapshots)
  [ "$count" -gt "$number_limit" ] || break
  sleep 1
  vm_ok "snapper -c root cleanup number"
done

# The cleanup keeps the newest snapshots and deletes a pre/post pair as a whole.
for num in ${pair1%..*} ${pair1#*..} ${pair2%..*} ${pair2#*..}; do
  vm_run "test -e /.snapshots/$num/info.xml"
  assert_eq 1 "$VM_STATUS" "the status of 'test -e /.snapshots/$num/info.xml' after the number cleanup"
done
vm_ok "test -e /.snapshots/${pair3%..*}/info.xml && test -e /.snapshots/${pair3#*..}/info.xml"

expected=$(expected_titles)
actual=$(actual_titles)
assert_eq "$expected" "$actual" "the snapshot entries at the end of the day"
for num in "$manual" "${pair3%..*}"; do
  entry=$(void_snapshot_entry "$num")
  [ -n "$entry" ] || fail "snapshot $num has no entry at the end of the day"
done
timeline=$(vm_ok "grep -lx '  <cleanup>timeline</cleanup>' /.snapshots/*/info.xml | cut -d / -f 3 | sort -n")
[ -n "$timeline" ] || fail "no timeline snapshot at the end of the day"
for num in $timeline; do
  entry=$(void_snapshot_entry "$num")
  [ -n "$entry" ] || fail "timeline snapshot $num has no entry at the end of the day"
done

log=$(vm_ok "cat /var/log/limen.log")
for num in ${pair1#*..} ${pair2#*..} ${pair3#*..}; do
  assert_contains "$log" "snapper-plugin: snapshot $num is a post snapshot, which skip_types leaves out, nothing was changed" \
    "the limen log"
done
entry=$(void_snapshot_entry "${pair3#*..}")
assert_eq "" "$entry" "the entry of post snapshot ${pair3#*..}"
vm_run "grep -F error: /var/log/limen.log"
[ "$VM_STATUS" -eq 1 ] || fail "/var/log/limen.log has errors (grep exited $VM_STATUS): $VM_STDOUT"

files=$(void_limen_files)
expected_files=$(
  {
    sed -n 's|^//\([0-9]*\)  .*|/boot/limen/records/\1|p' <<<"$expected"
    echo "/boot/limen/store/${vmlinuz:0:32}"
    echo "/boot/limen/store/${initramfs:0:32}"
  } | LC_ALL=C sort
)
assert_eq "$expected_files" "$files" "the files in /boot/limen at the end of the day"

sync=$(vm_ok "limen sync")
assert_eq "limen: $conf unchanged" "${sync##*$'\n'}" "the last line of limen sync at the end of the day"
