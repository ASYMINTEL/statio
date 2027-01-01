# install / uninstall. Every step goes through act(): it prints the step and,
# unless --dry-run, performs it. So the preview is the execution's own list.
#
# The manifest is kept in memory (MAN) and rewritten in one step whenever a line
# is added, just BEFORE the change it describes. A crash can therefore leave a
# line whose change never happened; uninstall treats that as already undone.
#
#   linger USER yes|no   prior state   mask TARGET STATE   prior state
#   panic N|none         prior value   tmp stock|masked|own   install-time setup
#   dir/state PATH       we created it
#   file SHA PATH, link TARGET PATH    we created it, with this content
#   backup IDENT PATH    the original from PATH is in $BACKUP
#   did linger|panic                   we changed it
MAN=()

act() { # DESCRIPTION COMMAND...
  echo "  $1"
  ((!DRY)) || return 0
  "${@:2}" || die "failed: $1"
}

save_manifest() { atomic_write "$MANIFEST" 600 "$(printf '%s\n' "${MAN[@]}")"; }

record() { # fields...
  local IFS=$'\t'
  MAN+=("$*")
  save_manifest
}

backup_name() { echo "$BACKUP/${1//\//%}"; }

ident() { # REAL-PATH: what a file or symlink is, without following it
  local s
  # Type first, before any read: a FIFO would block the read for good.
  if [[ -L $1 ]]; then s=l$(readlink -n "$1" | sha256sum) || return 1
  elif [[ -f $1 ]]; then s=f$(sha256sum <"$1") || return 1
  else return 1
  fi
  echo "${s%% *}"
}

declare -A PLANNED=()
make_dir() { # DIR MODE
  safe_path "$1" dir
  record dir "$1" && mkdir -m "$2" "$ROOT$1"
}
need_dirs() { # DIR MODE: create missing parents one by one so uninstall removes only those
  local d=$1 missing=() i
  while [[ ! -d $ROOT$d && -z ${PLANNED[$d]:-} ]]; do
    missing+=("$d")
    d=$(dirname "$d")
  done
  for ((i = ${#missing[@]} - 1; i >= 0; i--)); do
    d=${missing[i]}
    PLANNED[$d]=1
    act "make directory $d" make_dir "$d" "$([[ $d == "$1" ]] && echo "$2" || echo 755)"
  done
}

do_backup() { # PATH
  local b id
  b=$(backup_name "$1")
  safe_path "$1" link
  ! present "$b" || die "backup already exists: $b"
  safe_path "$b"
  id=$(ident "$ROOT$1") && record backup "$id" "$1" && mv --no-copy -T "$ROOT$1" "$ROOT$b" && sync "$ROOT$BACKUP"
}
backup() { # PATH: keep whatever already sits where we are about to write
  present "$1" || return 0
  need_dirs "$BACKUP" 700
  act "back up existing $1" do_backup "$1"
}

do_write() { # PATH MODE CONTENT
  local sum
  sum=$(sha256sum <<<"$3") && record file "${sum%% *}" "$1" && atomic_write "$@"
}

put() { # PATH MODE  (content on stdin)
  local content
  content=$(cat) || die "cannot read the content of $1"
  need_dirs "$(dirname "$1")" 755
  backup "$1"
  act "write $1 (mode $2)" do_write "$1" "$2" "$content"
  ((!DRY)) || [[ $2 != 644 ]] || sed 's/^/      | /' <<<"$content"
}

do_link() { # TARGET PATH
  local tmp
  tmp=$ROOT$(dirname "$2")/.$NAME.link.$$
  safe_path "$2" link
  record link "$1" "$2" && ln -sT "$1" "$tmp" && mv -T "$tmp" "$ROOT$2"
}
link() { # PATH
  local target
  target=$(link_target "$1") || die "not a managed link: $1"
  need_dirs "$(dirname "$1")" 755
  backup "$1"
  act "symlink $1 -> $target" do_link "$target" "$1"
}

# The prior state of a target, as `systemctl is-enabled` spells it. Its exit
# status must fit the word, or the answer is not trusted.
KNOWN_STATES="masked masked-runtime enabled enabled-runtime disabled static indirect generated transient alias linked linked-runtime not-found"
target_state() {
  local out rc=0
  if live; then
    out=$(systemctl is-enabled "$1" 2>/dev/null) || rc=$?
    case $rc:$out in
    0:enabled | 0:enabled-runtime | 0:static | 0:alias | 0:indirect | 0:generated) ;;
    [14]:masked | [14]:masked-runtime | [14]:disabled | [14]:linked | [14]:linked-runtime | \
      [14]:transient | [14]:not-found) ;;
    *) return 1 ;;
    esac
    echo "$out"
  else
    safe "$U/$1" link || return 1
    if [[ $(readlink "$ROOT$U/$1") == /dev/null ]]; then echo masked
    elif present "$U/$1"; then echo linked
    else echo static; fi
  fi
}

# Only a permanent mask counts: a masked-runtime one is gone after a reboot.
masked() { [[ $(target_state "$1" || true) == masked ]]; }

# Who decides where /tmp lives. Only systemd's own default is ever changed.
#   stock   systemd's tmp.mount, which keeps /tmp in RAM
#   masked  already switched off, so /tmp is a plain directory
#   own     set in /etc/fstab or by another unit
tmp_setup() {
  local state
  state=$(target_state tmp.mount) || return 1
  if [[ $state == masked-runtime ]]; then echo masked-runtime
  elif [[ $state == masked ]]; then echo masked
  elif ! live && present /run/systemd/system/tmp.mount; then
    safe /run/systemd/system/tmp.mount link || return 1
    if [[ $(readlink "$ROOT/run/systemd/system/tmp.mount") == /dev/null ]]; then echo masked-runtime
    else echo own; fi
  elif [[ $state != static ]] || present "$L_TMP" || present "$L_TMP.d"; then echo own
  elif present /etc/fstab; then
    safe /etc/fstab && awk '$1 !~ /^#/ && $2 ~ /^\/tmp\/*$/ { own = 1 } END { print (own ? "own" : "stock") }' "$ROOT/etc/fstab"
  else echo stock; fi
}

# Shape only, so nothing outside the root is ever followed: the managed files,
# our private files and the linger marker must be real files or absent; managed
# links and state files are only ever renamed, removed or replaced.
check_paths() { # USER KIND-FOR-MANAGED-FILES
  local p
  safe_state_dir "$VAR" 700
  safe_state_dir "$PUB" 755
  safe_path "$BACKUP" dir
  safe_path "$MANIFEST"
  safe_path "$LOCK"
  [[ -z $1 ]] || safe_path "$LINGER/$1"
  for p in $(managed_files) $STATE_FILES; do safe_path "$p" "$2"; done
  for p in $(managed_links); do safe_path "$p" link; done
}

make_private_dir() { mkdir -p "$ROOT${VAR%/*}" && { mkdir -m 700 "$ROOT$VAR" 2>/dev/null || [[ -d $ROOT$VAR ]]; }; }
make_lock() { (umask 077 && : >>"$ROOT$LOCK") && sync "$ROOT$VAR"; }
get_lock() { # the lock file is created once and stays for good
  [[ -d $ROOT$VAR ]] || act "make directory $VAR (stays, with its lock file, after uninstall)" make_private_dir
  present "$LOCK" || act "create $LOCK" make_lock
  safe_state_dir "$VAR" 700
  ! present "$LOCK" || take_lock
}

first_manifest() { MAN=("$@") && save_manifest; }

# Everything install would save moves into $BACKUP by rename; rename cannot
# cross filesystems, and a mv that falls back to copy plus delete can lose
# the original on a crash. Refuse before anything is changed. $VAR may not
# exist yet: its nearest existing parent decides what its filesystem is.
# Unit files are not in the list: one that is present is refused as a taken
# name before anything would be saved. Device numbers are compared, which also
# refuses a bind mount of another filesystem and a different Btrfs subvolume;
# the kernel renames across neither.
save_targets_same_fs() { # initial /tmp setup, if known
  local p dev fdev base
  base=$VAR
  while [[ ! -d $ROOT$base ]]; do base=$(dirname "$base"); done
  dev=$(stat -c %d "$ROOT$base") ||
    die "cannot read the filesystem of $base; nothing was changed"
  for p in $STATE_FILES $(managed_files) $(managed_links); do
    # Taken unit names are refused, and an existing tmp.mount is left alone.
    case $p in
    "$F_NET" | "$F_TIMER" | "$F_POSTBOOT" | "$L_TMP") continue ;;
    "$F_TMP") [[ $1 == own || $1 == masked ]] && continue ;;
    esac
    present "$p" || continue
    fdev=$(stat -c %d "$ROOT$p" 2>/dev/null) ||
      die "cannot read the filesystem of $p; nothing was changed"
    [[ $fdev == "$dev" ]] ||
      die "$p is on another filesystem than $base; saving it could lose the original; nothing was changed"
  done
}

# Our root services execute what is in these directories, so on a live system
# each one that is already there must be the installer's own and must not be
# writable by group or others: whoever can write a directory can replace the
# files in it, whoever owns those. / and /usr are taken on trust: whoever can
# write there already owns the machine.
program_dirs_safe() {
  local d owner mode
  for d in /usr/local /usr/local/bin /usr/local/lib "$LIBDIR" "$LIBDIR/bin" "$LIBDIR/lib"; do
    [[ -e $d ]] || continue
    owner=$(stat -c %u "$d" 2>/dev/null) && [[ $owner == "$EUID" ]] ||
      die "$d is not owned by the installer; nothing was changed"
    mode=$(stat -c %a "$d" 2>/dev/null) && [[ $mode =~ ^[0-7]{1,4}$ ]] ||
      die "cannot read the mode of $d; nothing was changed"
    ! ((8#$mode & 8#022)) ||
      die "$d is writable by group or others; nothing was changed"
  done
}

cmd_install() {
  local user=${SUDO_USER:-} t f linger panic=none state head tmp type free
  declare -A prior
  while (($#)); do
    case $1 in
    --user) user=${2:?--user needs a name}; shift 2 ;;
    --root) set_root "${2:?--root needs a directory}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) die "install: unknown argument: $1" ;;
    esac
  done
  valid_user "$user" || die "install: need --user <name> (a normal user, not root)"
  if live; then
    is_root || die "install must run as root, --dry-run too: sudo $NAME install --user $user"
    getent passwd "$user" >/dev/null || die "no such user: $user"
  fi

  tmp=$(tmp_setup || true)
  [[ $tmp != masked-runtime ]] || die "tmp.mount is masked at runtime; reboot first"

  # Preflight: read everything before changing anything. Only the lock file and
  # its directory may be made on the way; a refusal can leave them.
  check_paths "$user" file
  save_targets_same_fs "$tmp"
  if live; then
    program_dirs_safe
  fi
  get_lock
  ! present "$MANIFEST" || die "already installed; run '$NAME uninstall' first"
  [[ ! -d $ROOT$BACKUP || -z $(ls -A "$ROOT$BACKUP") ]] ||
    die "$BACKUP still holds saved originals; resolve them first"
  # Our three unit names and the runtime directory must be free: whatever
  # already holds one is not ours, and we never stop or take over someone
  # else's unit or adopt a directory we did not create.
  for f in "$F_NET" "$F_TIMER" "$F_POSTBOOT"; do
    ! present "$f" || die "$f already exists; nothing was changed"
    if live; then
      state=$(systemctl show -p LoadState --value "${f##*/}") ||
        die "cannot read the state of ${f##*/}; nothing was changed"
      [[ $state == not-found ]] ||
        die "a unit named ${f##*/} already exists (LoadState: $state); nothing was changed"
    fi
  done
  if live; then
    ! present "$RUNTIME" ||
      die "$RUNTIME already exists; nothing was changed. If an earlier install left it, reboot first"
  fi
  for t in $TARGETS; do
    prior[$t]=$(target_state "$t.target") || die "cannot read the state of $t.target; nothing was changed"
  done
  # Recheck under the lock in case an uninstall finished while we waited.
  tmp=$(tmp_setup) || die "cannot read how /tmp is set up; nothing was changed"
  [[ $tmp != masked-runtime ]] || die "tmp.mount is masked at runtime; reboot first"
  if live && [[ $tmp == stock ]]; then
    read -r type free < <(mount_info /) && is_bytes "$free" ||
      die "cannot read the free space on /; nothing was changed"
    ((free >= TMP_MIN_GIB << 30)) ||
      die "less than $TMP_MIN_GIB GiB free on /, where /tmp would move; nothing was changed"
  fi
  if present "$LINGER/$user"; then linger=yes; else linger=no; fi
  if live; then
    panic=$(sysctl -n kernel.panic) || die "cannot read kernel.panic; nothing was changed"
    [[ $panic =~ ^-?[0-9]+$ ]] || die "unexpected kernel.panic value; nothing was changed"
  fi

  head=("linger"$'\t'"$user"$'\t'"$linger" "panic"$'\t'"$panic" "tmp"$'\t'"$tmp")
  for t in $TARGETS; do head+=("mask"$'\t'"$t.target"$'\t'"${prior[$t]}"); done
  act "create $MANIFEST" first_manifest "${head[@]}"
  printf '  prior state: %s\n' "${head[@]//$'\t'/ }"

  # state files: move anything already there out of the way, restore on uninstall
  need_dirs "$PUB" 755
  for f in $STATE_FILES; do backup "$f"; done
  act "own state file $SUMMARY" record state "$SUMMARY"
  act "write $SUMMARY" atomic_write "$SUMMARY" 644 "$(summary_json "$user" "$tmp")"

  # program: a fixed file list
  put "$LIBDIR/bin/$NAME" 755 <"$SELF"
  for f in $PROGRAM; do put "$LIBDIR/$f" 755 <"$BASE/$f"; done
  link "$L_BIN"

  # awake
  put "$F_SLEEP" 644 <<C
[Sleep]
AllowSuspend=no
AllowHibernation=no
AllowSuspendThenHibernate=no
AllowHybridSleep=no
C
  put "$F_AWAKE" 644 <<C
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
C
  for t in $TARGETS; do
    [[ ${prior[$t]} == masked ]] || link "$U/$t.target"
  done

  # power: sorts after Omarchy's 10-ignore-power-button.conf
  put "$F_POWER" 644 <<C
[Login]
HandlePowerKey=poweroff
C
  put "$F_POLKIT" 644 <<<"$(polkit_rule "$user")" # not a pipe: put must run in this shell

  # Agents and panes in their own matching scopes get these limits.
  # continue: the kernel stops one process, systemd leaves the rest running.
  for f in "$F_MEM_T3" "$F_MEM_TMUX"; do
    put "$f" 644 <<C
[Scope]
$(memory_limits)
OOMPolicy=continue
C
  done

  # temp: a plain directory on disk instead of RAM. The disk keeps files over a
  # reboot and RAM does not, so D! empties it at boot; the system's own rule
  # still removes files older than 10 days.
  case $tmp in
  stock)
    link "$L_TMP"
    put "$F_TMP" 644 <<<"D! /tmp 1777 root root 10d"
    ;;
  masked) echo "  /tmp is already kept out of RAM; left as it is" ;;
  own) echo "  /tmp is set up in /etc/fstab or by another unit; left as it is" ;;
  esac

  # recovery
  if has_watchdog; then
    put "$F_WATCHDOG" 644 <<C
[Manager]
RuntimeWatchdogSec=30s
RebootWatchdogSec=2min
C
  else
    echo "  no hardware watchdog found; watchdog settings skipped"
  fi
  put "$F_PANIC" 644 <<<"kernel.panic=10"
  # ProtectSystem=strict still allows talking to systemd and tailscaled sockets.
  # Preserve: a oneshot stops after every run, and the counter must outlive it.
  put "$F_NET" 644 <<C
[Unit]
Description=Recover a lost network (NetworkManager, then Tailscale)

[Service]
Type=oneshot
ExecStart=$LIBDIR/lib/net-repair
TimeoutStartSec=90
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
RuntimeDirectory=$NAME
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes
C
  put "$F_TIMER" 644 <<C
[Unit]
Description=Check the network every 2 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
C
  link "$L_TIMER"
  put "$F_POSTBOOT" 644 <<C
[Unit]
Description=Check the box on the first boot after an update
ConditionPathExists=$PENDING
Wants=network-online.target
After=network-online.target tailscaled.service systemd-user-sessions.service

[Service]
Type=oneshot
ExecStart=$LIBDIR/lib/postboot
TimeoutStartSec=300
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=read-only
ProtectSystem=strict
ReadWritePaths=$VAR $PUB

[Install]
WantedBy=multi-user.target
C
  link "$L_POSTBOOT"

  # linger
  if [[ $linger == no ]]; then
    live || need_dirs "$LINGER" 755
    act "record the linger change" record did linger
    if live; then
      act "enable linger for $user" loginctl enable-linger "$user"
    else
      act "enable linger for $user" set_marker "$user"
    fi
  fi

  if live; then
    # /run is gone after a boot; RuntimeDirectory= in the service makes
    # $RUNTIME (0700) when the service first runs, so install does not.
    act "record the kernel.panic change" record did panic
    act "set kernel.panic=10" sysctl -q -p "$F_PANIC"
    act "reload systemd" systemctl daemon-reload
    act "start ${F_TIMER##*/}" systemctl restart "${F_TIMER##*/}"
  fi
  if ((DRY)); then
    echo "dry run: nothing was written"
  else
    echo "installed. Reboot for the power button, watchdog, agent memory and /tmp settings to take effect."
  fi
}

set_marker() { safe_path "$LINGER/$1" && : >"$ROOT$LINGER/$1"; }
clear_marker() { safe_path "$LINGER/$1" && rm -f "$ROOT$LINGER/$1"; }

# Read the manifest once into MAN and refuse it whole unless every line is one
# we could have written.
load_manifest() {
  local text line kind a b extra p d files links dirs
  declare -A seen=()
  text=$(cat "$ROOT$MANIFEST" && echo x) || die "cannot read $MANIFEST"
  [[ $text == *$'\n'x ]] || die "the manifest is cut off; refusing to touch anything"
  mapfile -t MAN <<<"${text%$'\n'x}"
  files=$(managed_files)
  links=$(managed_links)
  dirs=$({
    printf '%s\n' "$files" "$links" $STATE_FILES "$BACKUP/x" "$LINGER/x"
  } | while read -r p; do
    d=$(dirname "$p")
    while [[ $d != / ]]; do echo "$d"; d=$(dirname "$d"); done
  done)
  one_of() { grep -qxF -- "$1" <<<"$2"; }
  for line in "${MAN[@]}"; do
    IFS=$'\t' read -r kind a b extra <<<"$line"
    # the round trip also catches empty fields and stray tabs
    [[ -z $extra && $line == "$kind"$'\t'"$a${b:+$'\t'$b}" ]] && case $kind in
    linger) valid_user "$a" && [[ $b == yes || $b == no ]] && p=linger ;;
    panic) [[ -z $b && $a =~ ^(none|-?[0-9]+)$ ]] && p=panic ;;
    tmp) [[ -z $b && $a =~ ^(stock|masked|own)$ ]] && p=tmp ;;
    mask) one_of "$a" "$(printf '%s.target\n' $TARGETS)" && one_of "$b" "${KNOWN_STATES// /$'\n'}" && p="mask $a" ;;
    did) [[ -z $b && $a =~ ^(linger|panic)$ ]] && p="did $a" ;;
    dir) [[ -z $b ]] && one_of "$a" "$dirs" && p="dir $a" ;;
    state) [[ -z $b ]] && one_of "$a" "${STATE_FILES// /$'\n'}" && p="own $a" ;;
    file) [[ $a =~ ^[0-9a-f]{64}$ ]] && one_of "$b" "$files" && p="own $b" ;;
    link) one_of "$b" "$links" && [[ $a == "$(link_target "$b")" ]] && p="own $b" ;;
    backup) [[ $a =~ ^[fl][0-9a-f]{64}$ ]] && one_of "$b" "$files"$'\n'"$links"$'\n'"${STATE_FILES// /$'\n'}" && p="backup $b" ;;
    *) false ;;
    esac && [[ -z ${seen[$p]:-} ]] || die "unexpected manifest entry (${kind//[^a-z]/}); refusing to touch anything"
    seen[$p]=1
  done
  for p in linger panic $(printf 'mask|%s.target\n' $TARGETS); do
    [[ -n ${seen[${p/|/ }]:-} ]] || die "the manifest is incomplete; refusing to touch anything"
  done
}

rmdir_if_empty() { # PATH
  safe_path "$1" dir
  [[ ! -d $ROOT$1 ]] || rmdir --ignore-fail-on-non-empty "$ROOT$1"
}
remove() { safe_path "$1" link && rm "$ROOT$1"; } # PATH
restore() { # PATH: only onto an empty place; a rename, never a copy
  local b
  b=$(backup_name "$1")
  safe_path "$1" link
  safe_path "$b" link
  ! present "$1" || return 1
  mv --no-copy -T "$ROOT$b" "$ROOT$1" && sync "$ROOT$(dirname "$1")"
}

# Install the runtime mask before removing our persistent one. If interrupted,
# either the persistent link is still there or the runtime mask is already in place.
keep_tmp_off() {
  local info fs runtime=/run/systemd/system/tmp.mount
  info=$(mount_info /tmp) && read -r fs _ <<<"$info" && [[ $fs =~ ^[a-zA-Z0-9._+-]+$ ]] ||
    die "cannot tell where /tmp is mounted; run uninstall again from the source checkout"
  [[ $fs != tmpfs && $fs != ramfs ]] || return 0
  [[ $(readlink "$runtime") != /dev/null ]] || return 0
  echo "  mask tmp.mount at runtime until reboot"
  ((!DRY)) || return 0
  systemctl --no-reload mask --runtime tmp.mount && [[ $(readlink "$runtime") == /dev/null ]] ||
    die "the runtime mask of tmp.mount failed; reboot now before retrying uninstall"
}

cmd_uninstall() {
  local line kind a b user="" linger="" panic="" p now i dirs=() states=() backups=() head=() keep=()
  declare -A gone=() orig=()
  while (($#)); do
    case $1 in
    --root) set_root "${2:?--root needs a directory}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) die "uninstall: unknown argument: $1" ;;
    esac
  done
  if live; then
    is_root || die "uninstall must run as root, --dry-run too: sudo $NAME uninstall"
  fi
  check_paths "" link
  [[ -d $ROOT$VAR ]] || die "not installed (no $MANIFEST)"
  get_lock
  present "$MANIFEST" || die "not installed (no $MANIFEST)"
  load_manifest
  for line in "${MAN[@]}"; do
    IFS=$'\t' read -r kind a b <<<"$line"
    case $kind in
    linger) user=$a linger=$b head+=("$line") ;;
    panic) panic=$a head+=("$line") ;;
    mask | tmp) head+=("$line") ;;
    dir) dirs+=("$a") ;;
    state) states+=("$a") ;;
    backup) backups+=("$b") orig[$b]=$a ;;
    esac
  done
  check_paths "$user" link

  # A crash may have stopped us before a backup was made or after it was
  # restored. Either way the original is in place and must not be touched.
  original_in_place() { # PATH
    [[ -n ${orig[$1]:-} ]] && ! present "$(backup_name "$1")" && present "$1" &&
      [[ $(ident "$ROOT$1") == "${orig[$1]}" ]]
  }
  conflict() { # MESSAGE MANIFEST-LINE
    echo "  CONFLICT: $1"
    keep+=("$2")
  }

  # Nothing is stopped: a unit of our name may have been replaced since, and a
  # stop can spread to other units. Once the files are gone and systemd has
  # reloaded, the timer has no next run and the service cannot start.
  # /run/$NAME is left alone: nothing tells our counter from a file someone
  # else put there, and the next boot empties /run anyway.
  ! live || [[ ! -d $RUNTIME ]] || echo "  $RUNTIME stays until the next boot"

  for line in "${MAN[@]}"; do
    IFS=$'\t' read -r kind a b <<<"$line"
    case $kind in
    file | link)
      present "$b" && ! original_in_place "$b" || continue
      if [[ $kind == file ]]; then
        [[ ! -L $ROOT$b && $(ident "$ROOT$b") == "f$a" ]]
      else
        # byte for byte, trailing newline included: $(readlink) would
        # have stripped a newline someone added to the target
        [[ -L $ROOT$b ]] && cmp -s <(readlink -n "$ROOT$b") <(printf '%s' "$a")
      fi || { conflict "$b was changed after install; keeping it" "$line"; continue; }
      if live && [[ $b == "$L_TMP" ]]; then
        keep_tmp_off
      fi
      act "remove $b" remove "$b"
      gone[$b]=1
      ;;
    did)
      case $a in
      linger)
        [[ $linger == no ]] || continue
        if live; then
          act "disable linger for $user" loginctl disable-linger "$user"
        else
          act "disable linger for $user" clear_marker "$user"
        fi
        ;;
      panic)
        now=$(probe sysctl -n kernel.panic)
        if [[ $now == 10 ]]; then
          act "set kernel.panic=$panic" sysctl -q -w "kernel.panic=$panic"
        else
          echo "  warning: kernel.panic is now ${now:-unreadable}, not what was set; leaving it"
        fi
        ;;
      esac
      ;;
    esac
  done

  for p in "${states[@]}"; do
    present "$p" && ! original_in_place "$p" || continue
    state_format "$p" || { conflict "$p does not look like a file $NAME wrote; keeping it" "state"$'\t'"$p"; continue; }
    act "remove state file $p" remove "$p"
    gone[$p]=1
  done

  for p in "${backups[@]}"; do
    line="backup"$'\t'"${orig[$p]}"$'\t'"$p"
    b=$(backup_name "$p")
    if original_in_place "$p"; then
      # an earlier run may have stopped between the rename and its sync
      ((DRY)) || sync "$ROOT$(dirname "$p")" || die "failed: sync the directory of $p"
    elif ! present "$b"; then
      conflict "the saved original of $p is missing from $b" "$line"
    elif [[ $(ident "$ROOT$b") != "${orig[$p]}" ]]; then
      conflict "the saved original of $p was changed after install; keeping it" "$line"
    elif present "$p" && [[ $DRY == 0 || -z ${gone[$p]:-} ]]; then
      conflict "$p is occupied; the original stays in $b" "$line"
    else
      act "restore $p" restore "$p"
    fi
  done

  if live; then
    act "reload systemd" systemctl daemon-reload
  fi

  if ((${#keep[@]})); then
    for p in "${dirs[@]}"; do keep+=("dir"$'\t'"$p"); done
    MAN=("${head[@]}" "${keep[@]}")
    act "keep $MANIFEST and the backups for the unresolved items" save_manifest
  else
    for ((i = ${#dirs[@]} - 1; i >= 0; i--)); do
      act "remove directory if empty: ${dirs[i]}" rmdir_if_empty "${dirs[i]}"
    done
    act "remove $MANIFEST" remove "$MANIFEST"
  fi

  if ((DRY)); then
    echo "dry run: nothing was changed"
  elif ((${#keep[@]})); then
    echo "uninstall is incomplete: resolve the CONFLICT lines, then run uninstall again (from the source checkout if the command is gone)."
    return 1
  else
    echo "uninstalled. Reboot to drop the power button, watchdog, agent memory and /tmp settings."
    echo "$ROOT$LOCK stays, so that two runs can never lock different files."
    [[ $(ls -A "$ROOT$VAR") == lock ]] ||
      echo "Its directory also holds files $NAME did not create. Look before removing it."
    printf 'To remove it by hand:  sudo rm %q && sudo rmdir %q\n' "$ROOT$LOCK" "$ROOT$VAR"
  fi
}
