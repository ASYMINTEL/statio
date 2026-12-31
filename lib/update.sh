# update: make our own rollback snapshot, run Omarchy's updater inside tmux,
# then reboot and check. Nothing is updated until the snapshot is proven, and
# nothing reboots unless it is still there afterwards.
NOT="nothing was updated"

# The helper's exact value, and bootctl must name the same loader as running.
detect_loader() {
  local backend status product want
  backend=$(omarchy-boot-backend 2>/dev/null) || die "cannot read the boot loader; $NOT"
  case $backend in
  systemd-boot) want=systemd-boot ;;
  limine) want=Limine ;;
  *) die "unknown boot loader; $NOT" ;;
  esac
  status=$(sudo bootctl status 2>/dev/null) || die "bootctl status failed; $NOT"
  product=$(awk '/^Current Boot Loader:/ { s = 1; next } /^[^ \t]/ { s = 0 }
    s && sub(/^[ \t]*Product:[ \t]*/, "") { print }' <<<"$status")
  [[ $product =~ ^$want\ [0-9][0-9A-Za-z.~+_-]*$ ]] || die "bootctl does not confirm $backend; $NOT"
  LOADER=$backend
}

# Whole output must be well-formed RFC 4180 with unique numbers, and snapshot N
# must carry our description.
check_listing() { # N DESCRIPTION
  local out
  # the trailing x keeps the last newline, so cut-off output shows
  out=$(sudo snapper --csvout -c root list --columns number,description && echo x) ||
    { WHY="the snapshot listing failed"; return 1; }
  WHY=$(python3 -I -c 'import re,sys
text, n, want = sys.argv[1:]
row = r"([0-9]+),(\"(?:[^\"]|\"\")*\"|[^\",\r\n]*)\n"
if not re.fullmatch(r"number,description\n(?:%s)*x" % row, text):
    sys.exit(print("the snapshot listing is malformed") or 1)
rows = re.findall(row, text[len("number,description\n"):])
if len({int(r[0]) for r in rows}) != len(rows):
    sys.exit(print("the snapshot listing repeats a number") or 1)
got = [d[1:-1].replace("\"\"", "\"") if d.startswith("\"") else d for k, d in rows if k == n]
if not got:
    sys.exit(print("snapshot %s is not in the listing" % n) or 1)
if got[0] != want:
    sys.exit(print("snapshot %s has another description" % n) or 1)' "$out" "$1" "$2")
}

# The same tests `omarchy snapshot boot` makes, but one answer only. Sets ENTRY.
check_bootable() { # N
  local entries boot path out f cmdline
  entries=$(sudo cat "${OMARCHY_BOOT_STORE:-/var/lib/omarchy/boot}/entries") ||
    { WHY="the boot entries cannot be read"; return 1; }
  # The new entry must keep the root filesystem and disk-unlock options this
  # kernel booted with; their values are never printed (they can hold disk ids)
  cmdline=$(cat "${STATIO_PROC_CMDLINE:-/proc/cmdline}") ||
    { WHY="the kernel's boot options cannot be read; a reboot may be needed if the boot options were just changed"; return 1; }
  # "*" for a repeated row; the name must not start with . or @, so that the
  # path below always names a file in its own directory
  ENTRY=$(awk -F'\t' -v p="snapshot-$1" '$1 == p { n++; e = $2 } END { print (n > 1 ? "*" : e) }' <<<"$entries")
  [[ -n $ENTRY ]] || { WHY="snapshot $1 has no boot entry"; return 1; }
  [[ $ENTRY =~ ^[A-Za-z0-9_][A-Za-z0-9._+@-]*$ ]] || { WHY="snapshot $1 does not have exactly one usable boot entry"; return 1; }
  boot=$(omarchy-boot-partitions) || { WHY="the boot partition could not be found"; return 1; }
  [[ $boot != *$'\n'* ]] && boot=$(cut -sf2 <<<"$boot") && [[ $boot == /* ]] ||
    { WHY="there is not exactly one boot partition"; return 1; }
  if [[ $ENTRY == *.conf ]]; then path=$boot/loader/entries/$ENTRY; else path=$boot/EFI/Linux/${ENTRY%%@*}; fi
  sudo test -f "$path" -a -s "$path" || { WHY="snapshot $1 has no boot image"; return 1; }
  # The boot loader's own listing must hold exactly one entry with this id, of
  # the right type, on this partition at this path, with options that select
  # the subvolume of snapshot N. A type1 entry must also name a kernel and at
  # least one initrd; every file it names is tested below (python prints them).
  # stderr is dropped: on a damaged image bootctl prints hundreds of lines
  # there, which would bury the reason this run is refused
  out=$(sudo bootctl list --json=short 2>/dev/null) || { WHY="the boot loader's entry listing failed"; return 1; }
  out=$(python3 -I -c 'import json, re, sys
text, entry, boot, path, n, cmdline = sys.argv[1:]
def die(msg):
    sys.exit(print(msg) or 1)
def unlocks(ws):
    # the words that unlock the disk, as an ordered list with repeats:
    # rd.luks and luks, each alone or followed by = or ., plus cryptdevice=
    # and cryptkey=; the values are never printed
    return [w for w in ws if re.match(r"^(rd\.luks|luks)([=.]|$)", w)
            or w.startswith(("cryptdevice=", "cryptkey="))]
try:
    data = json.loads(text)
except ValueError:
    die("the boot loader'"'"'s entry listing is malformed")
if not isinstance(data, list) or not all(isinstance(o, dict) for o in data):
    die("the boot loader'"'"'s entry listing is malformed")
found = [o for o in data if o.get("id") == entry]
if not found:
    die("snapshot %s is not in the boot loader'"'"'s listing" % n)
if len(found) > 1:
    die("the boot loader lists snapshot %s more than once" % n)
o = found[0]
if o.get("type") != ("type1" if entry.endswith(".conf") else "type2"):
    die("the boot entry of snapshot %s has the wrong type" % n)
if o.get("root") != boot or o.get("path") != path:
    die("the boot entry of snapshot %s does not match the file on disk" % n)
opts = o.get("options")
words = opts.split() if isinstance(opts, str) else []
rf = [w[len("rootflags="):] for w in words if w.startswith("rootflags=")]
if len(rf) != 1:
    die("the boot entry of snapshot %s does not select its subvolume" % n)
items = rf[0].split(",")
if ([i for i in items if i.startswith("subvol=")] != ["subvol=@/.snapshots/%s/snapshot" % n]
        or any(i.startswith("subvolid=") for i in items)):
    die("the boot entry of snapshot %s does not select its subvolume" % n)
# The running kernel is the reference for the root filesystem and for the
# options that unlock the disk: the entry must carry the same unlock options
# in the same order, repeats included; never print them (they can hold disk
# ids)
cw = cmdline.split()
croot = [w for w in cw if w.startswith("root=")]
if len(croot) != 1:
    die("the kernel'"'"'s boot options could not be read; a reboot may be needed if the boot options were just changed")
eroot = [w for w in words if w.startswith("root=")]
if len(eroot) != 1 or eroot[0] != croot[0] or unlocks(words) != unlocks(cw):
    die("the boot entry of snapshot %s does not carry this system'"'"'s boot options; a reboot may be needed if the boot options were just changed" % n)
if o["type"] == "type1":
    def bad(f):
        return (not isinstance(f, str) or not f.startswith("/") or ".." in f.split("/")
                or any(ord(c) < 32 or ord(c) == 127 for c in f))
    initrd = o.get("initrd")
    files = [o.get("linux")] + (initrd if isinstance(initrd, list) else [])
    if len(files) < 2 or any(bad(f) for f in files):
        die("the boot entry of snapshot %s has no usable kernel or initrd" % n)
    for f in files:
        print(f)' "$out" "$ENTRY" "$boot" "$path" "$1" "$cmdline") || { WHY=$out; return 1; }
  while IFS= read -r f; do
    [[ -n $f ]] || continue
    sudo test -f "$boot$f" -a -s "$boot$f" || { WHY="snapshot $1 has no kernel or initrd"; return 1; }
  done <<<"$out"
}

make_snapshot() { # DESCRIPTION: sets SNAP and ENTRY, or stops
  SNAP=$(sudo snapper -c root create -c number -d "$1" -p) || die "could not create a snapshot; $NOT"
  [[ $SNAP =~ ^[1-9][0-9]{0,8}$ ]] || die "snapper did not return a snapshot number; $NOT"
  check_listing "$SNAP" "$1" || die "${WHY:-the snapshot could not be verified}; $NOT"
  [[ $LOADER == systemd-boot ]] || return 0
  # Same condition as `omarchy snapshot create`: without the plugin nothing ties
  # a snapshot to a boot image, and the entry test below stops us.
  if [[ -f ${OMARCHY_BOOT_SYSTEMD_MARKER:-/usr/lib/snapper/plugins/20-omarchy-boot} ]]; then
    sudo omarchy-boot-sync sync >/dev/null || die "the snapshot's boot entry could not be built; $NOT"
  fi
  check_bootable "$SNAP" || die "$WHY; $NOT"
}

rollback_help() { # exact commands for LOADER and SNAP; saved in the run record
  if [[ $LOADER == systemd-boot ]]; then
    echo "Try snapshot $SNAP once:  omarchy snapshot boot $SNAP"
    echo "Make it permanent:    omarchy snapshot restore $SNAP"
  else
    echo "Booting a snapshot from the terminal is not supported with this loader ($LOADER)."
    echo "Restore (interactive): omarchy snapshot restore   (pick snapshot $SNAP)"
    echo "Or pick snapshot $SNAP in the boot menu at the console."
  fi
}

start_in_tmux() {
  local s=$NAME-update
  command -v tmux >/dev/null || die "tmux is required"
  if ! tmux has-session -t "=$s" 2>/dev/null; then
    tmux new-session -d -s "$s" bash -c \
      '"$0" update; echo; read -r -p "update finished; press Enter to close "' "$SELF"
  fi
  echo "The update runs in tmux. If the connection drops, reattach with:  tmux attach -t $s"
  [[ ! -t 0 ]] || exec tmux attach -t "=$s"
}

# Installed limits apply to every tmux pane, and an updater stopped halfway for
# want of memory can leave a broken system. So leave the pane's scope for one of
# our own, which has no limit. Same process and terminal; only the cgroup moves.
leave_limited_scope() {
  local cg
  cg=$(cat "${STATIO_PROC_CGROUP:-/proc/self/cgroup}") || die "cannot read our own cgroup; $NOT"
  [[ ${cg##*/} == tmux-spawn-*.scope || ${cg##*/} == t3code-*.scope ]] || return 0
  exec systemd-run --user --scope --quiet --unit="$NAME-update-$$" "$SELF" update
}

# The lock file is root's. A root helper opens and locks it and passes the open
# file back over a socket; we restart with it as fd 9. Every child inherits it,
# so the lock lasts until this program and the updater are both gone.
restart_with_lock() {
  exec python3 -I -c 'import os, socket, subprocess, sys
ours, theirs = socket.socketpair()
rc = subprocess.run(["sudo", sys.argv[1], "lock"], stdin=theirs).returncode
theirs.close()
if rc:
    sys.exit(1)
fds = socket.recv_fds(ours, 1, 1)[1]
if len(fds) != 1:
    sys.exit("no lock received")
if fds[0] != 9:
    os.dup2(fds[0], 9)
    os.close(fds[0])
os.set_inheritable(9, True)
os.execv(sys.argv[2], [sys.argv[2], "update"])' "$LIBDIR/lib/state" "$SELF"
}

cmd_update() {
  (($# == 0)) || die "update takes no arguments"
  is_root && die "run update as your normal user, not root"
  [[ -f $F_POSTBOOT && -x $LIBDIR/lib/state ]] || die "not installed; run '$NAME install' first"
  if [[ -z ${TMUX:-} ]]; then
    start_in_tmux
    return 0
  fi
  leave_limited_scope
  [[ $(readlink "/proc/$$/fd/9" 2>/dev/null) == "$LOCK" ]] || restart_with_lock

  local version run_id desc help entry rc=0
  LOADER="" SNAP="" ENTRY="" WHY=""

  # preflight: nothing is updated unless all of this works
  [[ $(readlink "$L_POSTBOOT" 2>/dev/null) == "$F_POSTBOOT" ]] || die "the post-boot unit is not enabled; $NOT"
  [[ -x $LIBDIR/lib/postboot ]] || die "the post-boot program is missing; $NOT"
  # A bare SSH session may lack what the desktop session exports.
  [[ -n ${OMARCHY_PATH:-} || ! -d /usr/share/omarchy ]] || export OMARCHY_PATH=/usr/share/omarchy
  version=$(omarchy-version) && [[ $version =~ ^[0-9A-Za-z][0-9A-Za-z.:~+_-]*$ ]] || die "cannot read the Omarchy version; $NOT"
  detect_loader
  run_id=$(date -u +%Y%m%dT%H%M%SZ)-$$
  desc="$NAME pre-update $run_id"
  sudo -v || die "sudo is needed; $NOT"
  make_snapshot "$desc"
  entry=$ENTRY
  help=$(rollback_help)
  {
    printf 'id=%s\nversion=%s\nloader=%s\nsnapshot=%s\n' "$run_id" "$version" "$LOADER" "$SNAP"
    sed 's/^/rollback=/' <<<"$help"
  } | sudo "$LIBDIR/lib/state" start || die "cannot write the run record; $NOT"

  OMARCHY_UPDATE_UNATTENDED=1 omarchy update -y || rc=$? # keeps fd 9: see restart_with_lock

  # print before any write: a failed write must not hide this
  echo
  if ((rc != 0)); then
    echo "UPDATE FAILED (exit $rc). Not rebooting."
    echo "$help"
    sudo "$LIBDIR/lib/state" finish failed "$run_id" || echo "warning: the failure could not be recorded"
    exit 1
  fi
  echo "$help"
  if [[ $LOADER != systemd-boot ]]; then
    WHY="a snapshot cannot be verified as bootable with this loader ($LOADER)"
  elif ! sudo -v; then
    WHY="sudo is needed to verify the snapshot"
  elif ! { check_listing "$SNAP" "$desc" && check_bootable "$SNAP"; }; then
    WHY=${WHY:-the snapshot could not be verified}
  elif [[ $ENTRY != "$entry" ]]; then
    WHY="the boot entry of snapshot $SNAP changed during the update"
  fi
  if [[ -n $WHY ]]; then
    echo "The update finished. NOT REBOOTING: $WHY"
    echo "Check: omarchy snapshot list"
    sudo "$LIBDIR/lib/state" finish held "$run_id" || echo "warning: this could not be recorded"
    exit 1
  fi
  sudo -v && sudo "$LIBDIR/lib/state" arm "$run_id" || die "could not arm the post-boot check; not rebooting"
  echo "update done; rebooting. After reconnecting, run: $NAME status"
  sudo systemctl reboot || die "reboot failed; the check stays armed. Reboot when ready."
}
