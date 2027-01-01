#!/bin/bash
# Live code paths. /etc, /var/lib and /usr/local are throwaway tmpfs here.
[[ -z $(ls -A /etc) && -z $(ls -A /var/lib) ]] || { echo "not in the sandbox; refusing"; exit 1; }
source "$(dirname "$0")/lib.sh"
printf 'root:x:0:0::/root:/bin/sh\ntester:x:1000:1000::/home/tester:/bin/sh\n' >/etc/passwd
mkdir -p /etc/systemd/system /etc/polkit-1/rules.d /etc/sysctl.d
export STATIO_WATCHDOG_DEV=/tmp/watchdog0 STATIO_WAIT=0 OMARCHY_BOOT_STORE=/tmp/store
export OMARCHY_BOOT_SYSTEMD_MARKER=/tmp/marker STATIO_BOOT_ID_FILE=/tmp/boot_id
export STATIO_PROC_CMDLINE=/tmp/cmdline STATIO_PROC_CGROUP=/tmp/cgroup
export STATIO_CGROUP_DIR=/tmp/cg STATIO_CPU_DIR=/tmp/cpu
echo '0::/user.slice/user-1000.slice/session-3.scope' >$STATIO_PROC_CGROUP
mkdir -p $STATIO_CGROUP_DIR/user.slice $STATIO_CPU_DIR
: >$STATIO_WATCHDOG_DEV
: >$OMARCHY_BOOT_SYSTEMD_MARKER
mkdir -p /tmp/store /tmp/esp/EFI/Linux /tmp/esp/loader/entries
I=/usr/local/bin/statio
HELPER=/usr/local/lib/statio/lib/state
POSTBOOT=/usr/local/lib/statio/lib/postboot
VAR=/var/lib/statio
PUB=/var/lib/statio-status
BOOT1=11111111-1111-1111-1111-111111111111
BOOT2=22222222-2222-2222-2222-222222222222

line() { grep -nF -m1 -e "$1" "$STUBLOG" | cut -d: -f1; }
all() { echo "$(tree /etc)$(tree /var/lib)$(tree /usr/local)"; }
as_root() { FAKE_UID=0 "$@"; }
# The suite reuses the same sandbox for different simulated boots.
reboot_tmp() { rm -f /run/systemd/system/tmp.mount; }
t() { test_case "$@"; reboot_tmp; }

c_lookup_error() {
  local f
  for f in lookup-fails lookup-lies; do
    : >"$STATE/$f"
    ! as_root "$S" install --user tester || return 1
    rm "${STATE:?}/$f"
    # only the lock and its directory
    [[ $(find /var/lib/* /usr/local -type f) == $VAR/lock && -z $(find /etc -newer $VAR/lock -type f) ]] || return 1
  done
}

c_temp_preflight() { # /tmp may only move to a disk with room, and only from systemd's default
  local v out
  for v in 'btrfs 5368709119' 'btrfs' 'btrfs lots' ''; do
    echo "$v" >"$STATE/mnt-root"
    ! as_root "$S" install --user tester || { echo "accepted: $v"; return 1; }
    [[ $(find /var/lib/* /usr/local -type f) == $VAR/lock ]] || return 1
  done
  : >"$STATE/tmp-generated" # an fstab line: no move, so the room does not matter
  out=$(as_root "$S" install --user tester --dry-run) || return 1
  rm "${STATE:?}/mnt-root" "$STATE/tmp-generated"
  has "$out" "left as it is" && hasnot "$out" "tmp.mount" && hasnot "$out" "tmpfiles.d"
}

c_live_dry() {
  local before dry
  rm -rf "${VAR:?}"
  before=$(all)
  : >"$STUBLOG"
  ! "$S" install --user tester --dry-run || return 1 # an incomplete preview is refused
  dry=$(as_root "$S" install --user tester --dry-run) || return 1
  [[ $(all) == "$before" ]] || return 1
  has "$dry" "start statio-net-repair.timer" || return 1
  ! grep -E 'enable-linger|daemon-reload|^systemctl (re)?start|sysctl -q' "$STUBLOG" || return 1
  echo "$dry" >/tmp/dry
}

c_install() {
  local real
  : >"$STUBLOG"
  real=$(as_root "$S" install --user tester) || return 1
  diff <(grep '^  ' /tmp/dry | grep -v '^      |') <(grep '^  ' <<<"$real") || return 1
  has "$(cat "$STUBLOG")" "loginctl enable-linger tester" || return 1
  hasnot "$(cat "$STUBLOG")" "logind" || return 1
  [[ -x $I && $(stat -c %a $VAR) == 700 && $(stat -c %a $VAR/manifest) == 600 && $(stat -c %a $VAR/lock) == 600 ]] || return 1
  [[ $(stat -c %a $PUB/status.json) == 644 && ! -e /run/statio ]] || return 1
  "$I" check
}

c_status() {
  local out
  out=$("$I" status) || return 1
  has "$out" "installed for tester" || return 1
  has "$out" "ok    tailscale-running" || return 1
  has "$out" "ok    last-update-boot"
}

c_live_reads() { # good-looking output from a failed command does not pass
  local out
  echo NeedsLogin >"$STATE/ts"
  out=$("$I" check --json) && return 1
  rm "${STATE:?}/ts"
  fails_only "$out" tailscale-running || return 1
  : >"$STATE/ts-fails"
  out=$("$I" check --json) && return 1
  rm "${STATE:?}/ts-fails"
  fails_only "$out" tailscale-running || return 1
  : >"$STATE/analyze-fails"
  out=$("$I" check) && return 1
  rm "${STATE:?}/analyze-fails"
  has "$out" "FAIL  power-key" && has "$out" "FAIL  sleep-config"
}

c_polkit_unprivileged() {
  local out out2
  mv /etc/polkit-1/rules.d/50-statio-power.rules /tmp/rule
  "$I" check >/dev/null || return 1 # logind says yes
  echo 's "challenge"' >"$STATE/can"
  out=$("$I" check --json) && return 1
  rm "${STATE:?}/can"
  : >"$STATE/bus-fails"
  out2=$("$I" check --json) && return 1
  rm "${STATE:?}/bus-fails"
  mv /tmp/rule /etc/polkit-1/rules.d/50-statio-power.rules
  fails_only "$out" polkit-rule && fails_only "$out2" polkit-rule
}

c_agent_memory_live() { # what the kernel enforces on running agents
  local out u=$STATIO_CGROUP_DIR/user.slice/user-1000.slice/user@1000.service/app.slice a b
  a=$u/app-t3code.slice/t3code-codex-0a1b.scope b=$u/tmux-spawn-0a-1b.scope
  mkdir -p "$a" "$b" "$u/other.scope"
  echo 0 >"$a/memory.swap.max"; echo 0 >"$b/memory.swap.max"
  echo 1000000000 >"$a/memory.max"; echo 1000000000 >"$b/memory.max"; echo max >"$u/other.scope/memory.max"
  "$I" check >/dev/null || return 1
  for v in max 99999999999999999 "" junk; do
    echo "$v" >"$b/memory.max"
    out=$("$I" check --json) && { echo "passed: $v"; return 1; }
    fails_only "$out" agent-memory && has "$out" "1 running without a limit" || return 1
  done
  rm "$b/memory.max" # no memory controller
  out=$("$I" check --json) && return 1
  fails_only "$out" agent-memory || return 1
  rm -r "${STATIO_CGROUP_DIR:?}/user.slice"
  "$I" check >/dev/null # nobody logged in: only the settings count
  out=$?
  mkdir -p $STATIO_CGROUP_DIR/user.slice
  return $out
}

c_temp_live() {
  local out v
  for v in 'tmpfs 107374182400' 'ramfs 0' 'btrfs 5368709119' 'btrfs' 'btrfs lots' ''; do
    echo "$v" >"$STATE/mnt-tmp"
    out=$("$I" check --json) && { echo "passed: $v"; return 1; }
    fails_only "$out" temp-on-disk || return 1
  done
  echo 'btrfs 5368709120' >"$STATE/mnt-tmp"
  "$I" check >/dev/null || return 1
  rm "${STATE:?}/mnt-tmp"
}

cpu() { # DRIVER GOVERNOR MAX HWMAX [STEPS [EPP]]: two CPUs
  local c
  rm -rf "${STATIO_CPU_DIR:?}"
  for c in 0 1; do
    c=$STATIO_CPU_DIR/cpu$c/cpufreq
    mkdir -p "$c"
    echo "$1" >"$c/scaling_driver"; echo "$2" >"$c/scaling_governor"
    echo "$3" >"$c/scaling_max_freq"; echo "$4" >"$c/cpuinfo_max_freq"
    [[ -z ${5:-} ]] || echo "$5 " >"$c/scaling_available_frequencies"
    [[ -z ${6:-} ]] || echo "$6" >"$c/energy_performance_preference"
  done
}
c_cpu_live() {
  local out
  good() { "$I" check >/dev/null || { echo "refused: $1"; "$I" check; return 1; }; }
  held() { out=$("$I" check --json) && { echo "passed: $1"; return 1; }; fails_only "$out" cpu-speed && has "$out" "$1"; }
  # acpi-cpufreq with turbo on: the limit reads 2.1 GHz, the CPU reaches 3.7
  cpu acpi-cpufreq schedutil 2100000 3700000 '2100000 1700000 1400000'
  mkdir $STATIO_CPU_DIR/cpufreq; echo 1 >$STATIO_CPU_DIR/cpufreq/boost
  good "turbo above the listed steps" || return 1
  echo 0 >$STATIO_CPU_DIR/cpufreq/boost; held "turbo is off" || return 1
  cpu acpi-cpufreq powersave 2100000 3700000 '2100000 1400000'; held "governor is powersave" || return 1
  cpu acpi-cpufreq schedutil 1400000 3700000 '1400000 2100000'; held "limited to 1400 of 2100 MHz" || return 1
  cpu intel_pstate powersave 4500000 4500000 '' balance_performance; good "intel_pstate powersave" || return 1
  mkdir $STATIO_CPU_DIR/intel_pstate
  echo 1 >$STATIO_CPU_DIR/intel_pstate/no_turbo; held "turbo is off" || return 1
  echo 0 >$STATIO_CPU_DIR/intel_pstate/no_turbo
  echo 50 >$STATIO_CPU_DIR/intel_pstate/max_perf_pct; held "limited to 50%" || return 1
  cpu amd-pstate-epp powersave 4500000 4500000 '' power; held "energy preference is power" || return 1
  cpu amd-pstate-epp powersave junk 4500000; held "cannot be read" || return 1
  cpu amd-pstate-epp powersave 4500000 4500000
  echo 2250000 >$STATIO_CPU_DIR/cpu1/cpufreq/scaling_max_freq; held "limited to 2250 of 4500 MHz" || return 1 # one core
  rm -rf "${STATIO_CPU_DIR:?}"; good "no speed control, as in a VM" || return 1
  mkdir $STATIO_CPU_DIR
}

c_update_root() {
  local out
  out=$(FAKE_UID=0 TMUX=x "$I" update 2>&1) && return 1
  has "$out" "normal user, not root"
}

# every scenario starts from: one old snapshot, no run on record, first boot
scenario() {
  local f
  for f in "$STATE"/*; do
    case ${f##*/} in panic | timer | service) ;; *) rm -f "$f" ;; esac
  done
  rm -f "${VAR:?}"/{run,pending} "${PUB:?}/last-boot-check.json"
  sed -i '/^state\t.*\/\(run\|pending\|last-boot-check.json\)$/d' $VAR/manifest
  local setup
  setup=$(awk -F '\t' '$1 == "tmp" { print $2 }' "$VAR/manifest")
  printf '{"schema_version": 1, "user": "tester", "tmp_setup": "%s", "run": null}\n' "$setup" >"$PUB/status.json"
  printf '7,4.6.2\n' >"$STATE/snapshots"
  printf 'BOOT_IMAGE=/vmlinuz-linux-omarchy root=UUID=11112222 rootflags=subvol=@ rw noresume quiet loglevel=3\n' >/tmp/cmdline
  : >/tmp/store/entries
  rm -f /tmp/esp/EFI/Linux/* /tmp/esp/loader/entries/*
  echo image >/tmp/esp/EFI/Linux/snap8.efi
  echo $BOOT1 >$STATIO_BOOT_ID_FILE
  echo '0::/user.slice/user-1000.slice/session-3.scope' >$STATIO_PROC_CGROUP
  : >"$STUBLOG"
}
run() { out=$(TMUX=x "$I" update 2>&1) && rc=0 || rc=$?; }
not_rebooted() {
  hasnot "$(cat "$STUBLOG")" "systemctl reboot" || return 1
  [[ ! -e $VAR/pending ]]
}
held() { # why-text
  run
  [[ $rc != 0 ]] || return 1
  has "$out" "NOT REBOOTING" || return 1
  has "$out" "$1" || return 1
  has "$out" "omarchy snapshot list" || return 1
  grep -qx status=held $VAR/run || return 1
  not_rebooted || return 1
  has "$("$I" check || true)" "FAIL  last-update-boot"
}
stopped() { # why-text: stopped before the updater, nothing on record
  run
  [[ $rc != 0 ]] || { echo "exit 0"; return 1; }
  has "$out" "$1" || return 1
  has "$out" "nothing was updated" || return 1
  hasnot "$(cat "$STUBLOG")" "omarchy update" || return 1
  [[ ! -e $VAR/run ]] || return 1
  not_rebooted
}

c_update_clean() {
  local out rc create start upd arm boot
  scenario
  OMARCHY_UPDATE_UNATTENDED=0 run
  [[ $rc == 0 ]] || { echo "$out"; return 1; }
  has "$(cat "$STUBLOG")" "env OMARCHY_UPDATE_UNATTENDED=1" || return 1
  has "$out" "omarchy snapshot boot 8" || return 1
  grep -qx snapshot=8 $VAR/run && grep -qx status=armed $VAR/run || return 1
  grep -qx "armed_boot=$BOOT1" $VAR/run || return 1
  grep -qx 'rollback=Try snapshot 8 once:  omarchy snapshot boot 8' $VAR/run || return 1
  create=$(line "sudo snapper -c root create")
  start=$(line "sudo $HELPER start")
  upd=$(line "omarchy update -y")
  arm=$(line "sudo $HELPER arm")
  boot=$(line "sudo systemctl reboot")
  ((create < start && start < upd && upd < arm && arm < boot)) || { cat "$STUBLOG"; return 1; }
  # a fresh authorization right before the snapshot, and right before arming
  [[ $(sed -n "$((create - 1))p" "$STUBLOG") == "sudo -v" && $(sed -n "$((arm - 1))p" "$STUBLOG") == "sudo -v" ]] || return 1
  [[ $(cat $VAR/pending) == "$(sed -n 's/^id=//p' $VAR/run)" ]] || return 1
  [[ $(stat -c %a $VAR/run) == 600 && $(stat -c %a $VAR/pending) == 600 ]] || return 1
  has "$("$I" check || true)" "has not completed"
}

c_p_backend() { local out rc; scenario; echo grub >"$STATE/backend"; stopped "unknown boot loader"; }
c_p_backend_fails() { local out rc; scenario; : >"$STATE/backend-fails"; stopped "cannot read the boot loader"; }
c_p_bootctl_fails() { local out rc; scenario; : >"$STATE/bootctl-fails"; stopped "bootctl status failed"; }
c_p_product() {
  local out rc p
  for p in 'not-systemd-boot 262' 'systemd-boot 262 (Limine)' 'Limine 9.1' 'systemd-boot' 'n/a' $'systemd-boot 262\n       Product: Limine 9.1'; do
    scenario
    echo "$p" >"$STATE/product"
    stopped "bootctl does not confirm" || { echo "product: $p"; return 1; }
  done
}
c_p_create() {
  local out rc
  scenario; : >"$STATE/create-fails"; stopped "could not create a snapshot" || return 1
  scenario; echo "8x" >"$STATE/number"; stopped "did not return a snapshot number" || return 1
  scenario; printf '8\n9\n' >"$STATE/number"; stopped "did not return a snapshot number" || return 1
  scenario; echo 9 >"$STATE/number"; stopped "snapshot 9 is not in the listing"
}
c_p_csv() {
  local out rc row
  scenario; : >"$STATE/list-fails"; stopped "listing failed" || return 1
  for row in 'x7,old\n' '5\n' '5,a,b\n' '5,"open\n' '5,a"b\n' '\n' '5,cut off'; do
    scenario
    printf "$row" >"$STATE/rows"
    stopped "listing is malformed" || { echo "row: $row"; return 1; }
  done
  scenario
  printf '5,"a ""quoted"", two\nline text"\n' >"$STATE/rows" # valid, so it passes
  run
  [[ $rc == 0 ]]
}
c_p_duplicate() { local out rc; scenario; echo '8,other' >"$STATE/rows"; stopped "repeats a number"; }
c_p_description() { local out rc; scenario; echo 4.6.3 >"$STATE/desc"; stopped "another description"; }
c_p_sync() { local out rc; scenario; : >"$STATE/sync-fails"; stopped "boot entry could not be built"; }
c_p_no_entry() {
  local out rc
  scenario; printf 'snapshot-80\tsnap80.efi\tT\n' >"$STATE/entries"; stopped "no boot entry" || return 1
  scenario
  mv $OMARCHY_BOOT_SYSTEMD_MARKER /tmp/marker.off # reference behaviour: no plugin, no sync
  stopped "no boot entry"; local r=$?
  mv /tmp/marker.off $OMARCHY_BOOT_SYSTEMD_MARKER
  ((r == 0)) && hasnot "$(cat "$STUBLOG")" "omarchy-boot-sync"
}
c_p_two_entries() { local out rc; scenario; printf 'snapshot-8\tsnap8.efi\tT\nsnapshot-8\tsnap9.efi\tT\n' >"$STATE/entries"; stopped "exactly one usable boot entry"; }
c_p_two_partitions() { local out rc; scenario; printf 'a\t/tmp/esp\nb\t/tmp/esp2\n' >"$STATE/partitions"; stopped "exactly one boot partition"; }
c_p_entry_shape() { # a store row or partition line that is not well formed
  local out rc e
  for e in . .. ..@1 @1 .hidden.efi .conf a/b; do
    scenario; printf 'snapshot-8\t%s\tT\n' "$e" >"$STATE/entries"
    stopped "exactly one usable boot entry" || { echo "entry: $e"; return 1; }
  done
  # a repeated row, also with an empty or equal name
  for e in 'snapshot-8\t\tT' 'snapshot-8' 'snapshot-8\tsnap8.efi@1\tT'; do
    scenario; printf "snapshot-8\tsnap8.efi@1\tT\n$e\n" >"$STATE/entries"
    stopped "exactly one usable boot entry" || { echo "row: $e"; return 1; }
  done
  for e in '/tmp/esp' 'disk /tmp/esp' '/tmp/esp\t' 'a\t/tmp/esp\nb'; do
    scenario; printf "$e\n" >"$STATE/partitions"
    stopped "exactly one boot partition" || { echo "partition: $e"; return 1; }
  done
}
c_p_image_dir() { # a directory has a size too
  local out rc
  scenario
  printf 'snapshot-8\tsnap88.efi@1\tT\n' >"$STATE/entries"
  mkdir -p /tmp/esp/EFI/Linux/snap88.efi/x
  [[ -s /tmp/esp/EFI/Linux/snap88.efi ]] || return 1
  stopped "no boot image"; rc=$?
  rmdir /tmp/esp/EFI/Linux/snap88.efi/x /tmp/esp/EFI/Linux/snap88.efi
  return $rc
}
c_p_image() {
  local out rc
  scenario; : >/tmp/esp/EFI/Linux/snap8.efi; stopped "no boot image" || return 1
  scenario; rm /tmp/esp/EFI/Linux/snap8.efi; stopped "no boot image" || return 1
  scenario; printf 'snapshot-8\tsnap8.conf\tT\n' >"$STATE/entries"; : >/tmp/esp/loader/entries/snap8.conf
  stopped "no boot image" || return 1
  # a non-empty .conf that the boot loader does not list is refused
  scenario; printf 'snapshot-8\tsnap8.conf\tT\n' >"$STATE/entries"; echo x >/tmp/esp/loader/entries/snap8.conf
  stopped "not in the boot loader's listing"
}
c_p_bootctl_list() {
  local out rc good='"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot"'
  scenario; : >"$STATE/bootctl-list-fails"; stopped "entry listing failed" || return 1
  scenario; echo garbage >"$STATE/bootctl-list.json"; stopped "listing is malformed" || return 1
  scenario; echo '[1]' >"$STATE/bootctl-list.json"; stopped "listing is malformed" || return 1
  scenario; printf '{}\n' >"$STATE/bootctl-list.json"; stopped "listing is malformed" || return 1
  scenario; printf '[]\n' >"$STATE/bootctl-list.json"; stopped "not in the boot loader's listing" || return 1
  # only the loader and the other profile: ours is absent
  scenario
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@omarchy","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"rootflags=subvol=@","profile":0},{"type":"loader","id":"x"}]' >"$STATE/bootctl-list.json"
  stopped "not in the boot loader's listing" || return 1
  # our entry twice
  scenario
  printf '%s\n' "[{\"type\":\"type2\",\"id\":\"snap8.efi@1\",\"path\":\"/tmp/esp/EFI/Linux/snap8.efi\",\"root\":\"/tmp/esp\",\"options\":$good},{\"type\":\"type2\",\"id\":\"snap8.efi@1\",\"path\":\"/tmp/esp/EFI/Linux/snap8.efi\",\"root\":\"/tmp/esp\",\"options\":$good}]" >"$STATE/bootctl-list.json"
  stopped "more than once" || return 1
  # type, root and path must match what the file system shows
  local bad
  for bad in \
    '{"type":"type1","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"rootflags=subvol=@/.snapshots/8/snapshot"}' \
    '{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp2","options":"rootflags=subvol=@/.snapshots/8/snapshot"}' \
    '{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/other.efi","root":"/tmp/esp","options":"rootflags=subvol=@/.snapshots/8/snapshot"}'; do
    scenario
    printf '[%s]\n' "$bad" >"$STATE/bootctl-list.json"
    case $bad in *type1*) stopped "wrong type" ;; *) stopped "does not match the file on disk" ;; esac || { echo "object: $bad"; return 1; }
  done
  # options must name exactly our snapshot's subvolume and nothing else
  for bad in \
    '"root=UUID=x rootflags=subvol=@/.snapshots/7/snapshot rw"' \
    '"root=UUID=x rootflags=subvol=@/.snapshots/8/snapshot,subvolid=5 rw"' \
    '"root=UUID=x rootflags=subvol=@/.snapshots/8/snapshot rootflags=subvol=@ rw"' \
    '"root=UUID=x rootflags=subvolid=5,subvol=@/.snapshots/8/snapshot rw"' \
    '"root=UUID=x rw"' \
    'null' \
    '["rootflags=subvol=@/.snapshots/8/snapshot"]'; do
    scenario
    printf '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":%s}]\n' "$bad" >"$STATE/bootctl-list.json"
    stopped "does not select its subvolume" || { echo "options: $bad"; return 1; }
  done
  # extra words around a good rootflags are fine, and so are the other entries
  scenario
  printf '%s\n' "[{\"type\":\"loader\",\"id\":\"x\"},{\"type\":\"type2\",\"id\":\"snap8.efi@omarchy\",\"path\":\"/tmp/esp/EFI/Linux/snap8.efi\",\"root\":\"/tmp/esp\",\"options\":$good,\"profile\":0},{\"type\":\"type2\",\"id\":\"snap8.efi@1\",\"path\":\"/tmp/esp/EFI/Linux/snap8.efi\",\"root\":\"/tmp/esp\",\"options\":\"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw noresume\",\"profile\":1}]" >"$STATE/bootctl-list.json"
  run
  [[ $rc == 0 ]]
}
c_p_bootctl_stderr() { # bootctl's own stderr must not bury our reason
  local out rc
  scenario
  : >"$STATE/bootctl-list-fails"
  run
  [[ $rc != 0 ]] || return 1
  has "$out" "entry listing failed" || return 1
  hasnot "$out" "Failed to read boot entry"
}
c_p_bootctl_files() {
  local out rc
  local list='[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"/snap8/vmlinuz","initrd":["/snap8/initramfs.img"]}]'
  type1() {
    scenario
    rm -rf /tmp/esp/snap8
    printf 'snapshot-8\tsnap8.conf\tT\n' >"$STATE/entries"
    echo x >/tmp/esp/loader/entries/snap8.conf
    printf '%s\n' "$list" >"$STATE/bootctl-list.json"
  }
  type1; stopped "no kernel or initrd" || return 1 # neither file is there
  type1; mkdir -p /tmp/esp/snap8 && echo k >/tmp/esp/snap8/vmlinuz || return 1
  stopped "no kernel or initrd" || return 1 # the initrd is missing
  type1; mkdir -p /tmp/esp/snap8 && : >/tmp/esp/snap8/vmlinuz && echo i >/tmp/esp/snap8/initramfs.img || return 1
  stopped "no kernel or initrd" || return 1 # the kernel is empty
  type1; mkdir -p /tmp/esp/snap8 && echo k >/tmp/esp/snap8/vmlinuz && echo i >/tmp/esp/snap8/initramfs.img || return 1
  run
  [[ $rc == 0 ]] || { echo "$out"; return 1; } # both there: passes
  # a listed kernel or initrd must stay inside the boot partition
  local bad
  for bad in \
    '[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"/snap8/../vmlinuz","initrd":["/snap8/initramfs.img"]}]' \
    '[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"vmlinuz","initrd":["/snap8/initramfs.img"]}]' \
    '[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"/snap8/vmlinuz"}]' \
    '[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"/snap8/vmlinuz","initrd":[]}]' \
    '[{"type":"type1","id":"snap8.conf","path":"/tmp/esp/loader/entries/snap8.conf","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot","linux":"/snap8/vmlinuz","initrd":["/snap8/initramfs.img",5]}]'; do
    type1
    printf '%s\n' "$bad" >"$STATE/bootctl-list.json"
    stopped "no usable kernel or initrd" || { echo "listing: $bad"; return 1; }
  done
}
c_p_cmdline() { # the running kernel's boot options are the reference
  local out rc line
  # no root= at all, or two of them: refuse
  for line in 'BOOT_IMAGE=/vmlinuz-linux-omarchy rw quiet' \
    'root=UUID=11112222 root=UUID=99990000 rw'; do
    scenario
    printf '%s\n' "$line" >/tmp/cmdline
    stopped "the kernel's boot options could not be read" || { echo "line: $line"; return 1; }
    has "$out" "a reboot may be needed" || return 1
  done
  # another root= than the running kernel booted with
  scenario
  printf 'BOOT_IMAGE=/vmlinuz-linux-omarchy root=UUID=99990000 rw\n' >/tmp/cmdline
  stopped "does not carry this system's boot options" || return 1
  has "$out" "a reboot may be needed" || return 1
  # a cryptdevice= the kernel booted with is missing from the entry
  scenario
  printf 'root=UUID=11112222 rd.luks.name=aaaa1111=cryptroot cryptdevice=UUID=aaaa1111:root rw\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw rd.luks.name=aaaa1111=cryptroot"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  # another rd.luks.name= than the running kernel booted with
  scenario
  printf 'cryptdevice=UUID=aaaa1111:root root=UUID=11112222 rd.luks.name=bbbb2222=cryptroot rw\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw rd.luks.name=aaaa1111=cryptroot cryptdevice=UUID=aaaa1111:root"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  # the same unlock options in another order: refused (order and repeats count)
  scenario
  printf 'BOOT_IMAGE=/vmlinuz-linux-omarchy cryptkey=/crypto_keyfile.bin root=UUID=11112222 rw rd.luks.name=aaaa1111=cryptroot quiet cryptdevice=UUID=aaaa1111:root loglevel=3\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw cryptdevice=UUID=aaaa1111:root cryptkey=/crypto_keyfile.bin rd.luks.name=aaaa1111=cryptroot"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  hasnot "$out" aaaa1111 || return 1
  hasnot "$(cat "$STUBLOG")" aaaa1111 || return 1
  # a repeated option present once fewer in the entry: refused
  scenario
  printf 'root=UUID=11112222 cryptdevice=UUID=aaaa1111:root cryptdevice=UUID=aaaa1111:root rw\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw cryptdevice=UUID=aaaa1111:root"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  # a changed luks.uuid= (a luks word the old check never looked at): refused
  scenario
  printf 'root=UUID=11112222 luks.uuid=aaaa1111 rw\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw luks.uuid=bbbb2222"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  # rd.luks=0 only in the entry: refused
  scenario
  printf 'root=UUID=11112222 rw\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw rd.luks=0"}]' >"$STATE/bootctl-list.json"
  stopped "does not carry this system's boot options" || return 1
  # the same unlock options, wider list, same order: passes
  scenario
  printf 'root=UUID=11112222 rw luks.uuid=aaaa1111 rd.luks.name=bbbb2222=cryptroot cryptdevice=UUID=aaaa1111:root cryptkey=/crypto_keyfile.bin\n' >/tmp/cmdline
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@1","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot rw luks.uuid=aaaa1111 rd.luks.name=bbbb2222=cryptroot cryptdevice=UUID=aaaa1111:root cryptkey=/crypto_keyfile.bin"}]' >"$STATE/bootctl-list.json"
  run
  [[ $rc == 0 ]] || { echo "$out"; return 1; }
  hasnot "$out" aaaa1111 || return 1
  hasnot "$(cat "$STUBLOG")" aaaa1111
}
c_h_cmdline() { # the update changed the root filesystem option
  local out rc
  scenario
  after 'sed -i s/root=UUID=11112222/root=UUID=99990000/ /tmp/cmdline'
  held "does not carry this system's boot options"
}
c_p_unit() {
  local out rc
  scenario
  mv /etc/systemd/system/multi-user.target.wants/statio-postboot.service /tmp/wants
  stopped "not enabled"; rc=$?
  mv /tmp/wants /etc/systemd/system/multi-user.target.wants/statio-postboot.service
  return $rc
}
c_p_record() { local out rc; scenario; : >"$STATE/helper-start-fails"; stopped "cannot write the run record"; }

after() { printf '%s\n' "$1" >"$STATE/after"; }
c_h_gone() { local out rc; scenario; after 'sed -i /^8,/d "$STATE/snapshots"'; held "snapshot 8 is not in the listing"; }
c_h_changed() {
  local out rc
  scenario; after 'sed -i "s/^8,.*/8,4.6.3/" "$STATE/snapshots"'; held "another description" || return 1
  scenario; after ': >/tmp/store/entries'; held "no boot entry" || return 1
  scenario; after ': >/tmp/esp/EFI/Linux/snap8.efi'; held "no boot image" || return 1
  scenario; after 'printf "snapshot-8\tsnap9.efi\tT\n" >/tmp/store/entries; echo x >/tmp/esp/EFI/Linux/snap9.efi'
  held "not in the boot loader's listing" || return 1
  # same image path, but the store row and the listing moved to another profile id
  scenario
  printf '%s\n' '[{"type":"type2","id":"snap8.efi@2","path":"/tmp/esp/EFI/Linux/snap8.efi","root":"/tmp/esp","options":"root=UUID=11112222 rootflags=subvol=@/.snapshots/8/snapshot"}]' >"$STATE/list-at2"
  after 'printf "snapshot-8\tsnap8.efi@2\tT\n" >/tmp/store/entries; cp "$STATE/list-at2" "$STATE/bootctl-list.json"'
  held "boot entry of snapshot 8 changed" || return 1
  # the update truncated the image: the entry is gone from the loader's listing
  scenario; after 'printf "[]\n" >"$STATE/bootctl-list.json"'; held "not in the boot loader's listing" || return 1
  scenario; after 'echo garbage >"$STATE/bootctl-list.json"'; held "listing is malformed" || return 1
  scenario; : >"$STATE/list-fails-after"; held "listing failed" || return 1
  scenario; : >"$STATE/sudo-v-fails"; held "sudo is needed"
}
c_h_limine() {
  local out rc
  scenario
  echo limine >"$STATE/backend"
  echo 'Limine 9.1.2' >"$STATE/product"
  held "loader (limine)" || return 1
  has "$(cat "$STUBLOG")" "sudo snapper -c root create" || return 1
  grep -qx snapshot=8 $VAR/run || return 1
  hasnot "$(cat "$STUBLOG")" "omarchy-boot-sync" || return 1
  hasnot "$out" "omarchy snapshot boot"
}
c_update_fail() {
  local out rc
  scenario
  : >"$STATE/update-fails"
  : >"$STATE/helper-finish-fails"
  run
  [[ $rc != 0 ]] || return 1
  has "$out" "omarchy snapshot boot 8" || return 1
  has "$out" "omarchy snapshot restore 8" || return 1
  has "$out" "could not be recorded" || return 1
  not_rebooted || return 1
  grep -qx status=started $VAR/run # so the next update refuses until resolved
}
c_arm_fails() {
  local out rc
  scenario; : >"$STATE/helper-arm-fails"; run
  [[ $rc != 0 ]] && has "$out" "not rebooting" && not_rebooted || return 1
  scenario; echo garbage >$STATIO_BOOT_ID_FILE; run
  [[ $rc != 0 ]] && has "$out" "not rebooting" && not_rebooted
}
c_reboot_fails() {
  local out rc
  scenario
  : >"$STATE/reboot-fails"
  run
  [[ $rc != 0 && -e $VAR/pending ]] && has "$out" "stays armed"
}
c_pending_refuses() {
  local out rc
  scenario
  run
  [[ $rc == 0 ]] || return 1
  : >"$STUBLOG"
  run
  [[ $rc != 0 ]] && has "$out" "unresolved" && hasnot "$(cat "$STUBLOG")" "omarchy update" || return 1
  out=$("$I" status --resolve) && return 1 # not cleared by hand
  has "$out" "systemctl start statio-postboot.service" && [[ -e $VAR/pending ]]
}

c_update_locked() {
  local out rc
  scenario
  exec 8<$VAR/lock
  flock -n 8 || return 1
  run
  [[ $rc != 0 ]] && has "$out" "is running" && hasnot "$(cat "$STUBLOG")" "omarchy update"
}
c_public_flock() { # an unprivileged reader can lock what it can open: it must not matter
  local out rc f i=20
  scenario
  run && [[ $rc == 0 ]] || return 1
  for f in $PUB $PUB/*; do
    exec {i}<"$f" && flock -n "$i" || return 1
  done
  echo $BOOT2 >$STATIO_BOOT_ID_FILE
  as_root timeout 20 $POSTBOOT || return 1
  for f in $PUB/*; do exec {i}<"$f" && flock -n "$i" || return 1; done
  printf '7,4.6.2\n' >"$STATE/snapshots"
  out=$(TMUX=x timeout 20 "$I" update 2>&1) || { echo "$out"; return 1; }
  as_root timeout 20 "$I" uninstall || return 1
  reboot_tmp
  as_root timeout 20 "$S" install --user tester
}
c_orphan_updater() { # kill the wrapper: the updater still holds the lock
  local out rc wrapper i
  scenario
  : >"$STATE/hang"
  TMUX=x "$I" update >/dev/null 2>&1 &
  wrapper=$!
  for ((i = 0; i < 100; i++)); do [[ ! -s $STATE/updater ]] || break; sleep 0.1; done
  [[ -s $STATE/updater ]] || return 1
  kill -9 $wrapper
  wait $wrapper 2>/dev/null
  out=$("$I" status --resolve 2>&1) && return 1
  has "$out" "is running" || return 1
  out=$(as_root "$I" uninstall 2>&1) && return 1
  has "$out" "is running" || return 1
  rm "${STATE:?}/hang"
  for ((i = 0; i < 100; i++)); do kill -0 "$(cat "$STATE/updater")" 2>/dev/null || break; sleep 0.1; done
  sleep 0.2
  : >"$STUBLOG"
  run
  [[ $rc != 0 ]] && has "$out" "was interrupted" && hasnot "$(cat "$STUBLOG")" "omarchy update" || return 1
  out=$("$I" status --resolve) || return 1
  has "$out" "omarchy snapshot restore 8" || return 1
  has "$("$I" check || true)" "FAIL  last-update-boot" || return 1
  printf '7,4.6.2\n' >"$STATE/snapshots"
  run
  [[ $rc == 0 ]]
}

c_update_leaves_limit() { # the updater must not run under an agent's limit
  local s
  for s in tmux-spawn-0a-1b t3code-codex-0a1b; do
    scenario
    echo "0::/user.slice/user-1000.slice/user@1000.service/app.slice/$s.scope" >$STATIO_PROC_CGROUP
    : >"$STATE/scope-fails"
    ! TMUX=x "$I" update || return 1
    hasnot "$(cat "$STUBLOG")" "snapper" || return 1
    rm "${STATE:?}/scope-fails"
    : >"$STUBLOG"
    TMUX=x "$I" update || return 1
    [[ $(line "systemd-run --user --scope") -lt $(line "sudo -v") && $(line "sudo -v") -lt $(line "omarchy update -y") ]] || return 1
    [[ $(grep -c '^systemd-run' "$STUBLOG") == 1 ]] || return 1
  done
  scenario # outside such a scope nothing moves
  TMUX=x "$I" update || return 1
  hasnot "$(cat "$STUBLOG")" "systemd-run"
}

c_pane() { # run the command the tmux session would get
  local out cmd=()
  scenario
  out=$("$I" update </dev/null) || return 1
  has "$out" "tmux attach -t statio-update" || return 1
  hasnot "$(cat "$STUBLOG")" "omarchy update" || return 1
  mapfile -d '' -t cmd <"$STATE/pane"
  TMUX=x "${cmd[@]}" </dev/null >/dev/null 2>&1 || true
  has "$(cat "$STUBLOG")" "omarchy update -y" && has "$(cat "$STUBLOG")" "sudo systemctl reboot"
}
c_attach() { # from a terminal, new session and existing session
  scenario
  script -qec "$I update" /dev/null </dev/null || return 1
  has "$(cat "$STUBLOG")" "tmux new-session" || return 1
  has "$(cat "$STUBLOG")" "tmux attach -t =statio-update" || return 1
  scenario
  : >"$STATE/session"
  script -qec "$I update" /dev/null </dev/null || return 1
  hasnot "$(cat "$STUBLOG")" "tmux new-session" && has "$(cat "$STUBLOG")" "tmux attach -t =statio-update"
}

armed() { # a real update, waiting for its check, box rebooted
  local out rc
  scenario
  run
  [[ $rc == 0 ]] || { echo "$out"; return 1; }
  echo $BOOT2 >$STATIO_BOOT_ID_FILE
}
c_postboot_ok() {
  armed || return 1
  as_root $POSTBOOT || return 1
  [[ ! -e $VAR/pending ]] || return 1
  grep -qx boot=passed $VAR/run && grep -qx status=checked $VAR/run || return 1
  python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
assert d["schema_version"] == 1 and d["boot_id"] == sys.argv[2] and d["run_id"] and d["checked_at"]' $PUB/last-boot-check.json $BOOT2 || return 1
  "$I" check >/dev/null || return 1
  # stopped just before clearing the flag: the next run only clears it
  sed -n 's/^id=//p' $VAR/run >$VAR/pending
  as_root $POSTBOOT && [[ ! -e $VAR/pending ]]
}
c_postboot_fail() {
  local out
  armed || return 1
  echo 0 >"$STATE/panic"
  as_root $POSTBOOT || return 1
  echo 10 >"$STATE/panic"
  [[ ! -e $VAR/pending ]] || return 1
  grep -qx boot=failed $VAR/run || return 1
  out=$("$I" status) || return 1
  has "$out" "FAIL  last-update-boot" || return 1
  has "$out" "omarchy snapshot restore 8"
}
c_postboot_same_boot() {
  local out
  armed || return 1
  echo $BOOT1 >$STATIO_BOOT_ID_FILE
  out=$(as_root $POSTBOOT 2>&1) && return 1
  has "$out" "has not rebooted" || return 1
  [[ -e $VAR/pending && ! -e $PUB/last-boot-check.json ]] || return 1
  # and a result that claims the arming boot does not pass either
  echo $BOOT2 >$STATIO_BOOT_ID_FILE
  as_root $POSTBOOT || return 1
  "$I" check >/dev/null || return 1
  sed -i "s/$BOOT2/$BOOT1/" $PUB/last-boot-check.json
  out=$("$I" check --json) && return 1
  fails_only "$out" last-update-boot && has "$out" "does not belong"
}
c_old_result() { # a passing result from an earlier run says nothing about a later one
  local out rc
  armed && as_root $POSTBOOT || return 1
  cp $PUB/last-boot-check.json /tmp/old
  printf '7,4.6.2\n' >"$STATE/snapshots"
  sleep 1 # a new run id
  echo 33333333-3333-3333-3333-333333333333 >$STATIO_BOOT_ID_FILE
  run
  [[ $rc == 0 && ! -e $PUB/last-boot-check.json ]] || return 1
  cp /tmp/old $PUB/last-boot-check.json
  out=$("$I" check --json) && return 1
  fails_only "$out" last-update-boot || return 1
  echo 44444444-4444-4444-4444-444444444444 >$STATIO_BOOT_ID_FILE
  as_root $POSTBOOT || return 1
  "$I" check >/dev/null || return 1
  cp /tmp/old $PUB/last-boot-check.json
  out=$("$I" check --json) && return 1
  fails_only "$out" last-update-boot && has "$out" "does not belong"
}
c_postboot_locked() {
  armed || return 1
  exec 8<$VAR/lock
  flock -n 8 || return 1
  sed 's/take_lock 60/take_lock 1/' $POSTBOOT >/usr/local/lib/statio/lib/postboot-short
  ! as_root bash /usr/local/lib/statio/lib/postboot-short || return 1
  rm /usr/local/lib/statio/lib/postboot-short
  [[ -e $VAR/pending ]]
}
c_postboot_truncated() {
  local out body fx
  fx=$(mktemp -d /tmp/fx.XXXXXX)
  mkdir "$fx/bin" && cp -r /usr/local/lib/statio/lib "$fx/"
  for body in '{\n "schema_version": 1,\n "ok": true,\n' '{"schema_version": 1, "ok": true, "checks": []}' ''; do
    armed || return 1
    printf '#!/bin/sh\nprintf '"'$body'"'\n' >"$fx/bin/statio"
    chmod +x "$fx/bin/statio"
    ! as_root "$fx/lib/postboot" || return 1
    [[ -e $VAR/pending && ! -e $PUB/last-boot-check.json ]] || return 1
    grep -qx boot=invalid $VAR/run || return 1
    out=$("$I" check --json) && return 1
    fails_only "$out" last-update-boot || return 1
  done
  as_root $POSTBOOT || return 1 # a later good run still counts
  "$I" check >/dev/null || return 1
  printf '{\n "schema_version": 1,\n "ok": true,\n' >$PUB/last-boot-check.json
  out=$("$I" check --json) && return 1
  fails_only "$out" last-update-boot || return 1
  echo '{"schema_version": 1' >$PUB/status.json
  out=$("$I" check) && return 1
  has "$out" "FAIL  last-update-boot: the status summary"
}

crash_common() { # installed copy: kill -9 just before the CRASHW-th replace
  local lib=/usr/local/lib/statio/lib
  sed 's/^    mv -T "$tmp"/    { [[ -z ${CRASHW:-} ]] || { WN=$((${WN:-0} + 1)); [[ $WN != "$CRASHW" ]] || kill -9 $$; }; } \&\&\n&/' /tmp/common.good >$lib/common.sh
  ! cmp -s /tmp/common.good $lib/common.sh || exit 1
}

# Kill the arming helper, then the post-boot program, at every write in turn.
# The check may pass only once a run is really complete, and the box recovers.
c_crash_state() {
  local out rc i lib=/usr/local/lib/statio/lib prog died
  cp $lib/common.sh /tmp/common.good
  crash_common
  for ((i = 1; ; i++)); do # arming, with the result of an earlier good run in place
    armed && as_root $POSTBOOT && "$I" check >/dev/null || return 1
    cp $VAR/run /tmp/run.checked
    sed 's/^id=.*/id=20200101T000000Z-1/; s/^status=.*/status=started/; /^boot=/d; /^armed_boot=/d' /tmp/run.checked >$VAR/run
    died=1
    CRASHW=$i as_root $HELPER arm 20200101T000000Z-1 >/dev/null 2>&1 && died=0
    grep -q '"started"\|"armed"\|"checked"' $PUB/status.json || return 1
    # the summary may still be the older run's; what must never happen is the
    # new run counted as good
    if grep -q 20200101T000000Z-1 $PUB/status.json; then ! "$I" check >/dev/null || return 1; fi
    run
    [[ $rc != 0 ]] || { echo "arm $i: a new update started"; return 1; }
    if grep -qx status=started $VAR/run; then # stopped before the record changed
      "$I" status --resolve >/dev/null || return 1
      printf '7,4.6.2\n' >"$STATE/snapshots"
      run
      [[ $rc == 0 ]] || { echo "arm $i: stuck: $out"; return 1; }
    fi
    ((died)) || break
  done
  ((i > 3)) || return 1
  for ((i = 1; ; i++)); do
    armed || return 1
    died=1
    CRASHW=$i as_root $POSTBOOT >/dev/null 2>&1 && died=0
    ((died)) || break
    [[ -e $VAR/pending ]] || { echo "post-boot $i: flag lost"; return 1; }
    ! "$I" check >/dev/null || return 1
    as_root $POSTBOOT || { echo "post-boot $i: no recovery"; return 1; }
    [[ ! -e $VAR/pending ]] || return 1
    # stopped between the record and the summary: the flag is cleared and the summary caught up
    "$I" check >/dev/null || { echo "post-boot $i: summary left behind"; return 1; }
  done
  cp /tmp/common.good $lib/common.sh
  rm -f $VAR/.statio.* $PUB/.statio.* # half-written temp files may stay after a crash
  ((i > 3))
}

# Kill the start helper at every write, with a good earlier run on show. Once a
# write has happened, neither check nor status may show that run as the last one.
c_crash_start() {
  local out rc i lib=/usr/local/lib/statio/lib died new=20200101T000000Z-1 record old
  record=$(printf '%s\n' id=$new version=4.6.3 loader=systemd-boot snapshot=9 "rollback=go back to 9")
  cp $lib/common.sh /tmp/common.good
  for old in checked none; do
    for ((i = 1; ; i++)); do
      if [[ $old == checked ]]; then
        armed && as_root $POSTBOOT && "$I" check >/dev/null || return 1
      else
        scenario
      fi
      crash_common
      died=1
      CRASHW=$i as_root $HELPER start <<<"$record" >/dev/null 2>&1 && died=0
      cp /tmp/common.good $lib/common.sh
      if grep -q $new $VAR/run $PUB/status.json 2>/dev/null; then
        out=$("$I" check --json) && { echo "$old $i: check passes"; return 1; }
        fails_only "$out" last-update-boot || return 1
        out=$("$I" status || true)
        has "$out" "4.6.3, started" && hasnot "$out" "passed its post-boot check" || return 1
      fi
      ((died)) || break
      "$I" status --resolve >/dev/null || { echo "$old $i: resolve"; return 1; }
      if ! grep -q $new $VAR/run 2>/dev/null; then # nothing was started: the older state again
        "$I" check >/dev/null || { echo "$old $i: older state not restored"; return 1; }
      fi
      printf '7,4.6.2\n' >"$STATE/snapshots"
      run
      [[ $rc == 0 ]] || { echo "$old $i: stuck: $out"; return 1; }
    done
    ((i > 2)) || return 1
  done
  rm -f $VAR/.statio.* $PUB/.statio.*
}

c_late_state_file() { # not ours: kept by uninstall, and never overwritten by an update
  local out rc
  scenario
  echo mine >$PUB/last-boot-check.json
  run
  [[ $rc != 0 ]] && has "$out" "did not write it" && not_rebooted || return 1
  as_root "$I" uninstall || return 1
  [[ $(cat $PUB/last-boot-check.json) == mine && ! -e $VAR/run && ! -e $VAR/manifest ]] || return 1
  rm "${PUB:?}/last-boot-check.json"
  rmdir $PUB # it was kept with the file in it
  reboot_tmp
  as_root "$S" install --user tester
}

c_state_occupant() { # recorded before a crash, never written by us, then someone else's file
  local out rc
  scenario
  printf 'state\t%s\n' $PUB/last-boot-check.json >>$VAR/manifest
  echo mine >$PUB/last-boot-check.json
  run
  [[ $rc != 0 ]] && has "$out" "did not write it" && not_rebooted || return 1
  [[ $(cat $PUB/last-boot-check.json) == mine ]] || return 1
  out=$(as_root "$I" uninstall 2>&1) && return 1
  has "$out" "CONFLICT: $PUB/last-boot-check.json does not look like a file statio wrote; keeping it" || return 1
  [[ $(cat $PUB/last-boot-check.json) == mine && -f $VAR/manifest ]] || return 1
  rm "${PUB:?}/last-boot-check.json" # moved away by its owner
  as_root "$S" uninstall >/dev/null || return 1
  [[ ! -e $VAR/manifest && ! -e $PUB ]] || return 1
  reboot_tmp
  as_root "$S" install --user tester
}

c_uninstall() {
  local out t
  scenario
  echo active >"$STATE/service"
  echo 30 >"$STATE/panic" # changed by someone else after install
  mkdir -p /run/statio
  echo "1 0 0" >/run/statio/net-repair
  sed -i 's/tester/other/' $PUB/status.json # public file: not what decides whose linger is undone
  out=$(as_root "$I" uninstall) || return 1
  has "$out" "leaving it" || return 1
  [[ $(cat "$STATE/panic") == 30 ]] || return 1
  hasnot "$(cat "$STUBLOG")" "systemctl stop" || return 1
  hasnot "$(cat "$STUBLOG")" "systemctl start" || return 1
  [[ $(grep systemctl "$STUBLOG" | tail -1) == "systemctl daemon-reload" ]] || return 1
  [[ ! -e $I && ! -e $PUB && ! -e /usr/local/lib/statio ]] || return 1
  [[ $(cat /run/statio/net-repair) == "1 0 0" ]] && has "$out" "/run/statio stays until the next boot" || return 1
  rm -r /run/statio # what a reboot does
  [[ $(find $VAR -mindepth 1) == $VAR/lock ]] || return 1
  for t in sleep suspend hibernate hybrid-sleep suspend-then-hibernate; do
    [[ ! -L /etc/systemd/system/$t.target ]] || return 1
  done
  [[ ! -e /var/lib/systemd/linger/tester ]]
}
c_uninstall_panic() {
  echo 5 >"$STATE/panic"
  as_root "$S" install --user tester >/dev/null || return 1
  as_root "$I" uninstall >/dev/null || return 1
  [[ $(cat "$STATE/panic") == 5 ]]
}
c_taken_names() { # install refuses a unit name or the runtime directory already taken
  local out u v
  for u in statio-net-repair.service statio-net-repair.timer statio-postboot.service; do
    case $u in
    statio-net-repair.service) v=ls-service ;;
    statio-net-repair.timer) v=ls-timer ;;
    *) v=ls-postboot ;;
    esac
    echo "# foreign" >/etc/systemd/system/$u # the file is there
    out=$(as_root "$S" install --user tester 2>&1) && return 1
    has "$out" "/etc/systemd/system/$u already exists" && has "$out" "nothing was changed" || return 1
    rm /etc/systemd/system/$u
    echo loaded >"$STATE/$v" # systemd knows the name, no file of ours needed
    out=$(as_root "$S" install --user tester 2>&1) && return 1
    has "$out" "a unit named $u already exists" && has "$out" "nothing was changed" || return 1
    echo garbage >"$STATE/$v" # an odd answer refuses too
    out=$(as_root "$S" install --user tester 2>&1) && return 1
    has "$out" "a unit named $u already exists" || return 1
    rm "${STATE:?}/$v"
    # only the lock and its directory were made
    [[ $(find /var/lib/* /usr/local -type f) == $VAR/lock && -z $(find /etc -newer $VAR/lock -type f) ]] || return 1
  done
  : >"$STATE/loadstate-fails" # a failing answer refuses
  out=$(as_root "$S" install --user tester 2>&1) && return 1
  rm "${STATE:?}/loadstate-fails"
  has "$out" "cannot read the state of statio-net-repair.service" || return 1
  mkdir -m 700 /run/statio # an adopted runtime directory refuses
  out=$(as_root "$S" install --user tester 2>&1) && return 1
  has "$out" "/run/statio already exists" && has "$out" "nothing was changed" || return 1
  rmdir /run/statio
  [[ $(find /var/lib/* /usr/local -type f) == $VAR/lock && -z $(find /etc -newer $VAR/lock -type f) ]]
}

c_program_dir_not_owned() { # an existing /usr/local owned by someone else: refused
  local out bin before
  bin=$(mktemp -d /tmp/stat.XXXXXX)
  printf '#!/bin/bash\n[[ $1 == -c && $2 == %%u && $3 == /usr/local ]] && { echo 1001; exit 0; }\nexec /usr/bin/stat "$@"\n' >"$bin/stat"
  chmod +x "$bin/stat"
  before=$(all)
  out=$(PATH="$bin:$PATH" as_root "$S" install --user tester 2>&1) && return 1
  has "$out" "/usr/local is not owned by the installer" || return 1
  has "$out" "nothing was changed" || return 1
  [[ $(all) == "$before" ]]
}

c_program_dirs_writable() { # any of our directories writable by group or others: refused
  local out before rc d m made=/usr/local/lib/statio
  mkdir -p $made/bin $made/lib /usr/local/bin
  before=$(all)
  for d in /usr/local /usr/local/bin /usr/local/lib $made $made/bin $made/lib; do
    for m in 775 757; do
      chmod $m $d
      out=$(as_root "$S" install --user tester 2>&1) && rc=0 || rc=1
      chmod 755 $d
      ((rc == 1)) || return 1
      has "$out" "$d is writable by group or others; nothing was changed" || return 1
      [[ $(all) == "$before" ]] || return 1
    done
  done
}

c_program_dir_odd_mode() { # a stat that succeeds with nonsense is not a pass
  local out bin before
  bin=$(mktemp -d /tmp/stat.XXXXXX)
  printf '#!/bin/bash\n[[ $1 == -c && $2 == %%a && $3 == /usr/local/lib/statio/lib ]] && { echo 7x5; exit 0; }\nexec /usr/bin/stat "$@"\n' >"$bin/stat"
  chmod +x "$bin/stat"
  mkdir -p /usr/local/lib/statio/{bin,lib}
  before=$(all)
  out=$(PATH="$bin:$PATH" as_root "$S" install --user tester 2>&1) && return 1
  [[ $(all) == "$before" ]] || return 1
  rmdir /usr/local/lib/statio/{bin,lib} /usr/local/lib/statio
  has "$out" "cannot read the mode of /usr/local/lib/statio/lib; nothing was changed"
}

c_first_manifest_only() { # install cut off right after the first manifest: uninstall stops nothing
  local out t
  mkdir -m 700 $VAR
  (umask 077 && : >$VAR/lock)
  printf 'linger\ttester\tno\npanic\t0\n' >$VAR/manifest
  for t in sleep suspend hibernate hybrid-sleep suspend-then-hibernate; do
    printf 'mask\t%s.target\tstatic\n' "$t" >>$VAR/manifest
  done
  chmod 600 $VAR/manifest
  : >"$STUBLOG"
  out=$(as_root "$S" uninstall 2>&1) || { echo "$out"; return 1; }
  hasnot "$(cat "$STUBLOG")" "systemctl stop" || return 1
  hasnot "$(cat "$STUBLOG")" "systemctl start" || return 1
  [[ $(cat "$STUBLOG") == "systemctl daemon-reload" ]] || { cat "$STUBLOG"; return 1; }
  [[ ! -e $VAR/manifest && ! -e /run/statio && $(find $VAR -mindepth 1) == $VAR/lock ]]
}

partial_timer_manifest() { # header plus the timer's file line, with the file never written
  local t
  mkdir -m 700 $VAR
  (umask 077 && : >$VAR/lock)
  printf 'linger\ttester\tno\npanic\t0\n' >$VAR/manifest
  for t in sleep suspend hibernate hybrid-sleep suspend-then-hibernate; do
    printf 'mask\t%s.target\tstatic\n' "$t" >>$VAR/manifest
  done
  printf 'file\t%s\t/etc/systemd/system/statio-net-repair.timer\n' \
    "$(printf x | sha256sum | cut -c1-64)" >>$VAR/manifest
  chmod 600 $VAR/manifest
}

c_uninstall_foreign_unit() { # manifest cut after the timer line; a same-named foreign unit stays running
  local out
  partial_timer_manifest
  echo active >"$STATE/timer" # a foreign unit of that name, loaded from another path, is running
  : >"$STUBLOG"
  out=$(as_root "$S" uninstall 2>&1) || { echo "$out"; return 1; }
  hasnot "$(cat "$STUBLOG")" "systemctl stop" || return 1
  hasnot "$(cat "$STUBLOG")" "systemctl start" || return 1
  has "$(cat "$STUBLOG")" "systemctl daemon-reload" || return 1
  [[ ! -e $VAR/manifest && $(find $VAR -mindepth 1) == $VAR/lock ]]
}

c_uninstall_changed_unit() { # the unit file was edited after install: not stopped, a CONFLICT
  local out
  as_root "$S" install --user tester >/dev/null || return 1
  echo active >"$STATE/service"
  sed -i 's/NetworkManager/SomethingElse/' /etc/systemd/system/statio-net-repair.service
  : >"$STUBLOG"
  out=$(as_root "$I" uninstall 2>&1) && return 1
  has "$out" "CONFLICT: /etc/systemd/system/statio-net-repair.service was changed after install; keeping it" || return 1
  hasnot "$(cat "$STUBLOG")" "systemctl stop statio-net-repair.service" || return 1
  [[ -f /etc/systemd/system/statio-net-repair.service && -f $VAR/manifest ]] || return 1
  # resolved by hand: uninstall finishes, still without a stop (from the
  # checkout: the first, incomplete uninstall removed the installed command)
  sed -i 's/SomethingElse/NetworkManager/' /etc/systemd/system/statio-net-repair.service
  : >"$STUBLOG"
  out=$(as_root "$S" uninstall 2>&1) || { echo "$out"; return 1; }
  hasnot "$(cat "$STUBLOG")" "systemctl stop" || return 1
  [[ ! -e /etc/systemd/system/statio-net-repair.service && ! -e $VAR/manifest ]]
}

c_uninstall_deleted_unit_file() { # the file was removed by hand while the unit is still loaded: left running
  local out
  as_root "$S" install --user tester >/dev/null || return 1
  echo active >"$STATE/service"
  rm /etc/systemd/system/statio-net-repair.service
  : >"$STUBLOG"
  out=$(as_root "$I" uninstall 2>&1) || { echo "$out"; return 1; }
  hasnot "$(cat "$STUBLOG")" "systemctl stop" || return 1
  [[ ! -e $VAR/manifest && ! -e /run/statio ]]
}

c_runtime_dir_kept() { # install cut off after the service file, then someone else's /run/statio: kept
  local out n
  as_root "$S" install --user tester >/dev/null || return 1
  n=$(grep -n 'statio-net-repair.service$' $VAR/manifest | cut -d: -f1)
  sed -i "$((n + 1)),\$d" $VAR/manifest # as if it had stopped there
  rm /etc/systemd/system/statio-{net-repair.timer,postboot.service} \
    /etc/systemd/system/{timers,multi-user}.target.wants/statio-* /var/lib/systemd/linger/tester
  mkdir /run/statio
  echo foreign >/run/statio/net-repair
  out=$(as_root "$I" uninstall 2>&1) || { echo "$out"; return 1; }
  [[ $(cat /run/statio/net-repair) == foreign ]] || return 1
  rm -r /run/statio
  [[ ! -e /etc/systemd/system/statio-net-repair.service && ! -e $VAR/manifest ]]
}

c_runtime_symlink_untouched() { # /run/statio as a link: its target is never touched
  local out target
  as_root "$S" install --user tester >/dev/null || return 1
  target=$(mktemp -d /tmp/rt.XXXXXX)
  echo keep >"$target/net-repair"
  ln -s "$target" /run/statio
  out=$(as_root "$I" uninstall 2>&1) || { echo "$out"; return 1; }
  [[ $(cat "$target/net-repair") == keep && -L /run/statio ]] || return 1
  rm /run/statio
}

c_reinstall() { # install, uninstall, install again
  as_root "$S" install --user tester >/dev/null || return 1
  as_root "$I" uninstall >/dev/null || return 1
  [[ ! -e /run/statio ]] || return 1
  reboot_tmp
  as_root "$S" install --user tester >/dev/null || return 1
  "$I" check >/dev/null || return 1
  as_root "$I" uninstall >/dev/null
}
c_two_installs() { # at once: exactly one wins
  local a b ra=0 rb=0
  as_root "$S" install --user tester >/tmp/a 2>&1 & a=$!
  as_root "$S" install --user tester >/tmp/b 2>&1 & b=$!
  wait $a || ra=1
  wait $b || rb=1
  ((ra + rb == 1)) || { cat /tmp/a /tmp/b; return 1; }
  "$I" check >/dev/null && as_root "$I" uninstall
}

c_postboot_advisory() {
  local out
  armed || return 1
  echo 'tmpfs 8000000000' >"$STATE/mnt-tmp"
  printf '[Scope]\nMemoryMax=infinity\n' >/etc/systemd/user/t3code-.scope.d/95-test.conf
  cpu acpi-cpufreq powersave 1000000 2000000
  as_root "$POSTBOOT" || return 1
  grep -qx boot=passed "$VAR/run"
  local verdict=$?
  out=$("$I" check --json) && return 1
  rm /etc/systemd/user/t3code-.scope.d/95-test.conf "$STATE/mnt-tmp"
  rm -rf "$STATIO_CPU_DIR"
  ((verdict == 0)) || return 1
  python3 -I -c 'import json, sys
d = json.load(sys.stdin)
assert not d["ok"]
assert {c["id"] for c in d["checks"] if not c["ok"]} == {"agent-memory", "temp-on-disk", "cpu-speed"}' <<<"$out"
}

c_memory_linked_dropin() {
  local out rc=0 l=/etc/systemd/user/tmux-spawn-.scope.d/95-link.conf
  printf '[Scope]\nMemoryMax=1G\n' >/tmp/linked.conf
  ln -s /tmp/linked.conf "$l"
  "$I" check >/dev/null || rc=1
  printf '[Scope]\nMemoryMax=infinity\n' >/tmp/linked.conf
  out=$("$I" check --json) && rc=1
  rm "$l" /tmp/linked.conf
  ((rc == 0)) && fails_only "$out" agent-memory
}

c_memory_helper_dies() {
  local out rc=0 d=/tmp/dying
  mkdir "$d"
  # A limit check killed without a word must not pass.
  printf '#!/bin/sh\nkill -9 $PPID\n' >"$d/busctl"
  chmod +x "$d/busctl"
  out=$(PATH=$d:$PATH "$I" check --json 2>/dev/null) && rc=1
  fails_only "$out" agent-memory || rc=1
  rm "$d/busctl"
  # Neither must a cgroup search that keeps failing; one failure is retried.
  cat >"$d/find" <<'STUB'
#!/bin/sh
case "$*" in *tmux-spawn-*) [ -e /tmp/dying/retry ] || exit 1
  [ -e /tmp/dying/failed ] || { : >/tmp/dying/failed; exit 1; } ;;
esac
exec /usr/bin/find "$@"
STUB
  chmod +x "$d/find"
  out=$(PATH=$d:$PATH "$I" check --json) && rc=1
  fails_only "$out" agent-memory || rc=1
  : >"$d/retry"
  PATH=$d:$PATH "$I" check >/dev/null || rc=1
  [[ -e $d/failed ]] || rc=1
  rm -r "$d"
  return $rc
}

c_acp_coverage() {
  local out d=$STATIO_CGROUP_DIR/user.slice/x/app.slice/t3code.service
  mkdir -p "$d"/{t3-acp-one,t3-acp-two}
  out=$("$I" check) || return 1
  rm -r "$d"
  has "$out" "2 running t3-acp-* cgroups not covered"
}

c_nested_agent_scope() {
  local out rc
  scenario
  printf '0::/user.slice/x/t3code-codex-1.scope/child/deeper\n' >"$STATIO_PROC_CGROUP"
  run
  [[ $rc == 0 ]] && has "$(cat "$STUBLOG")" "systemd-run --user --scope"
}

c_cpu_userspace() {
  local out rc=0 c
  scenario
  cpu intel_pstate userspace 4000000 4000000
  mkdir "$STATIO_CPU_DIR/intel_pstate"
  echo 1 >"$STATIO_CPU_DIR/intel_pstate/no_turbo"
  echo 0 >"$STATIO_CPU_DIR/intel_pstate/turbo_pct"
  for c in "$STATIO_CPU_DIR"/cpu*/cpufreq; do echo 800000 >"$c/scaling_setspeed"; done
  out=$("$I" check --json) && rc=1
  rm -rf "$STATIO_CPU_DIR"
  ((rc == 0)) && fails_only "$out" cpu-speed && has "$out" "limited to 800 of 4000 MHz" &&
    hasnot "$out" "turbo is off"
}

c_saved_subset() {
  local out mode f=$PUB/last-boot-check.json
  armed && as_root "$POSTBOOT" || return 1
  cp "$f" /tmp/complete-boot-result
  for mode in subset advisory duplicate unknown; do
    python3 -I - "$mode" "$f" <<'PYCODE' || return 1
import json, sys
mode, path = sys.argv[1:]
with open("/tmp/complete-boot-result") as f:
    d = json.load(f)
if mode == "subset":
    d["checks"] = [x for x in d["checks"] if x["id"] not in ("agent-memory", "temp-on-disk", "cpu-speed")]
elif mode == "advisory":
    d["checks"] = [x for x in d["checks"] if x["id"] in ("agent-memory", "temp-on-disk", "cpu-speed")]
elif mode == "duplicate":
    d["checks"].append(d["checks"][0])
else:
    d["checks"][0]["id"] = "unrecognized"
with open(path, "w") as f:
    json.dump(d, f, indent=1)
PYCODE
    if [[ $mode == subset ]]; then
      "$I" check >/dev/null || return 1
    else
      out=$("$I" check --json) && return 1
      fails_only "$out" last-update-boot && has "$out" "cannot be read" || return 1
    fi
  done
  cp /tmp/complete-boot-result "$f"
}

c_runtime_tmp_mask() {
  local out before p=/run/systemd/system/tmp.mount l=/etc/systemd/system/tmp.mount
  local rc=0
  : >"$STUBLOG"
  out=$(as_root "$S" uninstall --dry-run) || return 1
  has "$out" "mask tmp.mount at runtime" &&
    [[ ! -L $p && -L $l ]] || return 1
  : >"$STATE/tmp-mask-fails"
  out=$(as_root "$S" uninstall 2>&1) && rc=1
  rm "$STATE/tmp-mask-fails"
  ((rc == 0)) && has "$out" "reboot now" && [[ -L $l && ! -L $p ]] &&
    hasnot "$(cat "$STUBLOG")" "systemctl daemon-reload" || return 1
  : >"$STATE/tmp-mask-kill"
  FAKE_UID=0 "$S" uninstall >/tmp/interrupted-uninstall 2>&1 && return 1
  rm "$STATE/tmp-mask-kill"
  [[ -L $p && -L $l && -f $VAR/manifest ]] || return 1
  : >"$STATE/tmp-reload-kill"
  FAKE_UID=0 "$S" uninstall >/tmp/interrupted-reload 2>&1 && return 1
  rm "$STATE/tmp-reload-kill"
  [[ -L $p && ! -L $l && -f $VAR/manifest ]] || return 1
  as_root "$S" uninstall || return 1
  [[ -L $p && ! -L $l && ! -e $VAR/manifest ]] || return 1
  [[ $(line "mask --runtime tmp.mount") -lt $(line "systemctl daemon-reload") ]] || return 1
  before=$(all)
  out=$(as_root "$S" install --user tester 2>&1) && return 1
  has "$out" "reboot first" && [[ $(all) == "$before" ]] || return 1
  reboot_tmp
  # A pre-existing permanent mask must survive without a runtime replacement.
  mkdir -p "${l%/*}"
  ln -s /dev/null "$l"
  as_root "$S" install --user tester >/dev/null && as_root "$S" uninstall >/dev/null &&
    [[ -L $l && ! -L $p ]] || return 1
  rm "$l"
  as_root "$S" install --user tester >/dev/null
}

c_owner_tmp_live() {
  local out rc=0
  as_root "$S" uninstall >/dev/null || return 1
  reboot_tmp
  echo 'tmpfs /tmp tmpfs rw 0 0' >/etc/fstab
  as_root "$S" install --user tester >/dev/null || return 1
  echo 'tmpfs 8000000000' >"$STATE/mnt-tmp"
  out=$("$I" check) || rc=$?
  as_root "$S" uninstall >/dev/null || return 1
  rm /etc/fstab "$STATE/mnt-tmp"
  as_root "$S" install --user tester >/dev/null || return 1
  ((rc == 0)) && has "$out" "set up by the owner; not managed"
}

t "live: unreadable or contradictory prior state aborts before any change" c_lookup_error
t "live: no room on disk for /tmp aborts before any change; fstab is left alone" c_temp_preflight
t "live --dry-run writes nothing, needs root, calls nothing that changes" c_live_dry
t "live install matches its dry run; private and public modes" c_install
t "live status and check" c_status
t "check: failed commands with good-looking output do not pass" c_live_reads
t "check: a running agent without a limit fails" c_agent_memory_live
t "check: /tmp in RAM, a full disk or no answer fails" c_temp_live
t "check: each way to hold the CPU back is named; turbo is not mistaken for one" c_cpu_live
t "unprivileged polkit check asks logind" c_polkit_unprivileged
t "update refuses root" c_update_root
t "clean update: snapshot, record, update, sudo -v, arm, reboot, in that order" c_update_clean
t "preflight: unknown loader" c_p_backend
t "preflight: loader helper fails while printing a value" c_p_backend_fails
t "preflight: bootctl fails while printing a matching product" c_p_bootctl_fails
t "preflight: product must match exactly, not as a substring" c_p_product
t "preflight: snapshot creation fails or returns no usable number" c_p_create
t "preflight: failed listing and malformed CSV rows" c_p_csv
t "preflight: duplicate snapshot number" c_p_duplicate
t "preflight: snapshot description mismatch" c_p_description
t "preflight: boot sync fails" c_p_sync
t "preflight: no boot entry, with and without the snapper plugin" c_p_no_entry
t "preflight: two boot entries" c_p_two_entries
t "preflight: two boot partitions" c_p_two_partitions
t "preflight: malformed boot entry, repeated row, undelimited partition" c_p_entry_shape
t "preflight: a directory is not a boot image" c_p_image_dir
t "preflight: empty or missing image, and the .conf case" c_p_image
t "preflight: the boot loader's listing is checked" c_p_bootctl_list
t "preflight: bootctl's stderr noise does not bury the reason" c_p_bootctl_stderr
t "preflight: a type1 entry needs its kernel and initrd" c_p_bootctl_files
t "preflight: the entry must carry the running kernel's boot options" c_p_cmdline
t "held: the update changed the root filesystem option" c_h_cmdline
t "preflight: disabled post-boot unit" c_p_unit
t "preflight: run record cannot be written" c_p_record
t "held: snapshot gone after the update" c_h_gone
t "held: description, entry, image, listing or sudo lost after the update" c_h_changed
t "held: Limine, snapshot created and recorded" c_h_limine
t "failed update prints rollback even when it cannot be recorded" c_update_fail
t "failed arming never reboots" c_arm_fails
t "failed reboot keeps the check armed" c_reboot_fails
t "unresolved pending check refuses a new update" c_pending_refuses
t "a held lock refuses update" c_update_locked
t "a lock on any public file blocks nothing" c_public_flock
t "wrapper killed: updater keeps the lock, then interrupted until resolved" c_orphan_updater
t "tmux pane command runs the update" c_pane
t "update leaves the agent limit before it starts, or stops" c_update_leaves_limit
t "attach path, new and existing session" c_attach
t "post-boot pass publishes and clears the flag" c_postboot_ok
t "post-boot negative result is recorded and shows the saved rollback" c_postboot_fail
t "post-boot on the same boot id fails" c_postboot_same_boot
t "an old passing result does not satisfy a new run" c_old_result
t "post-boot takes the shared lock" c_postboot_locked
t "post-boot truncated or incomplete output keeps the flag" c_postboot_truncated
t "killed at any write while arming or checking: never a false pass" c_crash_state
t "killed at any write while starting: the previous pass is not shown" c_crash_start
t "a state file that appears after install is kept" c_late_state_file
t "someone else's file at a recorded state path is kept, by update and uninstall" c_state_occupant
t "advisory failures do not fail the update" c_postboot_advisory
t "a linked drop-in is followed on the live system" c_memory_linked_dropin
t "a limit check or cgroup search that dies does not pass" c_memory_helper_dies
t "ACP cgroups are counted without failing" c_acp_coverage
t "updater leaves a scope from a descendant cgroup" c_nested_agent_scope
t "userspace set speed and CPU without turbo" c_cpu_userspace
t "saved subset passes; duplicate and unknown fail" c_saved_subset
t "runtime mask survives interrupted uninstall and blocks reinstall" c_runtime_tmp_mask
t "owner /tmp passes live even in RAM" c_owner_tmp_live
t "live uninstall: masks, linger, no stop, changed panic left" c_uninstall
t "live uninstall restores kernel.panic when unchanged" c_uninstall_panic
t "install refuses a taken unit name or runtime directory" c_taken_names
t "install refuses a /usr/local owned by someone else" c_program_dir_not_owned
t "install refuses a program directory others can write" c_program_dirs_writable
t "install refuses a directory mode it cannot read" c_program_dir_odd_mode
t "install cut off after the first manifest: uninstall stops nothing" c_first_manifest_only
t "uninstall leaves a foreign unit of a taken name running" c_uninstall_foreign_unit
t "uninstall: a unit file changed after install is not stopped, a CONFLICT" c_uninstall_changed_unit
t "uninstall stops nothing when a unit file was removed by hand" c_uninstall_deleted_unit_file
t "uninstall never deletes in /run/statio" c_runtime_dir_kept
t "uninstall never cleans the runtime directory through a link" c_runtime_symlink_untouched
t "install, uninstall, install again" c_reinstall
t "two installs at once: one wins" c_two_installs
echo "live cases: $count"
exit $fails
