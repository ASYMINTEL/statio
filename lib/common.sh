# Shared paths, the fixed list of managed paths, and safety helpers. Paths are
# written without the fake-root prefix; "$ROOT$path" is where they really are.
ROOT=""
DRY=0
VAR=/var/lib/$NAME        # 0700 root: lock, manifest, backups, run record, pending flag
PUB=/var/lib/$NAME-status # 0755 root: summary and post-boot result for unprivileged readers
LIBDIR=/usr/local/lib/$NAME
LOCK=$VAR/lock # never unlinked, not even by uninstall
MANIFEST=$VAR/manifest
BACKUP=$VAR/backup
RUN=$VAR/run
PENDING=$VAR/pending
SUMMARY=$PUB/status.json
RESULT=$PUB/last-boot-check.json
RUNTIME=/run/$NAME # network repair counter
LINGER=/var/lib/systemd/linger
TARGETS="sleep suspend hibernate hybrid-sleep suspend-then-hibernate"

# Everything install may create. Manifest entries outside these lists are refused.
PROGRAM="lib/name.sh lib/common.sh lib/install.sh lib/check.sh lib/state.sh lib/update.sh lib/unit.sh lib/state lib/net-repair lib/postboot"
U=/etc/systemd/system
F_SLEEP=/etc/systemd/sleep.conf.d/90-$NAME-awake.conf
F_AWAKE=/etc/systemd/logind.conf.d/90-$NAME-awake.conf
F_POWER=/etc/systemd/logind.conf.d/91-$NAME-power.conf
F_POLKIT=/etc/polkit-1/rules.d/50-$NAME-power.rules
F_WATCHDOG=/etc/systemd/system.conf.d/90-$NAME-watchdog.conf
F_PANIC=/etc/sysctl.d/90-$NAME-panic.conf
F_MEM_T3=/etc/systemd/user/t3code-.scope.d/90-$NAME-memory.conf
F_MEM_TMUX=/etc/systemd/user/tmux-spawn-.scope.d/90-$NAME-memory.conf
F_TMP=/etc/tmpfiles.d/90-$NAME-tmp.conf # sorts before the system's tmp.conf, so its /tmp line wins
F_NET=$U/$NAME-net-repair.service
F_TIMER=$U/$NAME-net-repair.timer
F_POSTBOOT=$U/$NAME-postboot.service
L_BIN=/usr/local/bin/$NAME
L_TIMER=$U/timers.target.wants/$NAME-net-repair.timer
L_POSTBOOT=$U/multi-user.target.wants/$NAME-postboot.service
L_TMP=$U/tmp.mount
STATE_FILES="$SUMMARY $RESULT $RUN $PENDING"

# Limits for one agent. Both are shares of the RAM: systemd 261 takes the swap
# percentage from the RAM too, whatever its manual says.
AGENT_MEMORY=40%
AGENT_SWAP=20%
TMP_MIN_GIB=5 # free space wanted on the disk that holds /tmp

managed_files() {
  local f
  echo "$LIBDIR/bin/$NAME"
  for f in $PROGRAM; do echo "$LIBDIR/$f"; done
  printf '%s\n' "$F_SLEEP" "$F_AWAKE" "$F_POWER" "$F_POLKIT" "$F_WATCHDOG" "$F_PANIC" \
    "$F_MEM_T3" "$F_MEM_TMUX" "$F_TMP" "$F_NET" "$F_TIMER" "$F_POSTBOOT"
}

link_target() { # managed link path -> the only target it may have
  local t
  case $1 in
  "$L_BIN") echo "$LIBDIR/bin/$NAME" ;;
  "$L_TIMER") echo "$F_TIMER" ;;
  "$L_POSTBOOT") echo "$F_POSTBOOT" ;;
  "$L_TMP") echo /dev/null ;;
  *)
    for t in $TARGETS; do
      [[ $1 != "$U/$t.target" ]] || { echo /dev/null; return 0; }
    done
    return 1
    ;;
  esac
}

managed_links() {
  local t
  printf '%s\n' "$L_BIN" "$L_TIMER" "$L_POSTBOOT" "$L_TMP"
  for t in $TARGETS; do echo "$U/$t.target"; done
}

die() { echo "$NAME: $*" >&2; exit 1; }
is_root() { [[ $(id -u) == 0 ]]; }
live() { [[ -z $ROOT ]]; }

set_root() {
  [[ -d $1 ]] || die "--root: not a directory: $1"
  ROOT=$(realpath "$1")
  [[ $ROOT != / ]] || die "--root / is the live system; leave --root out"
}

valid_user() { [[ $1 =~ ^[a-z_][a-z0-9_-]*$ && $1 != root ]]; }

# The one path check. Every directory on the way must be a real directory (or
# absent), and the last part must be absent or a real KIND:
#   file  a regular file (default)
#   dir   a directory
#   link  a regular file or a symlink; only for paths that are renamed,
#         removed or read with readlink, none of which follow the link
UNSAFE=""
safe() { # PATH [KIND]
  local cur=$ROOT parts i kind=${2:-file}
  UNSAFE="refusing: symlink in the path of $1"
  IFS=/ read -ra parts <<<"${1#/}"
  for ((i = 0; i < ${#parts[@]} - 1; i++)); do
    cur+=/${parts[i]}
    [[ ! -L $cur ]] || return 1
    [[ ! -e $cur || -d $cur ]] || { UNSAFE="refusing: not a directory in the path of $1"; return 1; }
  done
  cur+=/${parts[i]}
  if [[ -L $cur ]]; then
    UNSAFE="refusing: $1 is a symlink"
    [[ $kind == link ]]
  else
    UNSAFE="refusing: unexpected file type at $1"
    [[ ! -e $cur ]] || if [[ $kind == dir ]]; then [[ -d $cur ]]; else [[ -f $cur ]]; fi
  fi
}
safe_path() { safe "$@" || die "$UNSAFE"; }

present() { [[ -L $ROOT$1 || -e $ROOT$1 ]]; } # -L first: -e would look through a planted link

# Does a status file have the form we write there? The manifest line comes before
# the first write, so after a crash it does not prove that the file is ours.
state_format() { # PATH
  local re text id='[0-9]{8}T[0-9]{6}Z-[0-9]+' f=$ROOT$1
  [[ ! -L $f && -f $f ]] || return 1
  case $1 in
  "$SUMMARY") re='^\{"schema_version": [0-9]+, "user": "[a-z_][a-z0-9_-]*", ("tmp_setup": "(stock|masked|own|)", )?"run": (null\}|\{)' ;;
  "$RESULT") re=$'^\\{\n "schema_version": [0-9]+,\n "' ;;
  "$RUN") re="^id=$id"$'(\n|$)' ;;
  "$PENDING") re="^$id\$" ;;
  *) return 1 ;;
  esac
  text=$(head -c 300 "$f" | tr '\0' '?') && [[ $text =~ $re ]]
}

safe_state_dir() { # DIR MODE: absent, or a real directory we own with that mode
  safe_path "$1" dir
  present "$1" || return 0
  [[ -O $ROOT$1 && $(stat -c %a "$ROOT$1") == "$2" ]] ||
    die "refusing: $1 must be a directory owned by the installer with mode $2"
}

# Replace a file in one step, on disk before we go on. Returns non-zero on failure.
atomic_write() { # PATH MODE CONTENT
  local dir=$ROOT${1%/*} tmp
  safe_path "$1"
  tmp=$(mktemp "$dir/.$NAME.XXXXXX") || return 1
  printf '%s\n' "$3" >"$tmp" && chmod "$2" "$tmp" && sync "$tmp" &&
    mv -T "$tmp" "$ROOT$1" && sync "$dir" || { rm -f "$tmp"; return 1; }
}

# The one source of the polkit rule text: install writes it, check compares
# against it word for word.
polkit_rule() {
  cat <<R
// $NAME: let one user power off and reboot without a password (also over SSH,
// so it does not depend on subject.local or subject.active).
polkit.addRule(function(action, subject) {
  var actions = [
    "org.freedesktop.login1.power-off",
    "org.freedesktop.login1.power-off-multiple-sessions",
    "org.freedesktop.login1.reboot",
    "org.freedesktop.login1.reboot-multiple-sessions"
  ];
  if (subject.user == "$1" && actions.indexOf(action.id) >= 0) {
    return polkit.Result.YES;
  }
});
R
}

# Two lines for a unit: the most RAM and swap it may use.
memory_limits() { printf 'MemoryMax=%s\nMemorySwapMax=%s\n' "$AGENT_MEMORY" "$AGENT_SWAP"; }

mount_info() { # PATH -> filesystem type and free bytes of the mount that holds it
  findmnt -bnro FSTYPE,AVAIL -T "$1" 2>/dev/null
}
is_bytes() { [[ $1 =~ ^[0-9]{1,18}$ ]]; }

take_lock() { # [SECONDS]: held on fd 9 until every process that inherited it is gone
  safe_path "$LOCK"
  exec 9<"$ROOT$LOCK" || die "cannot open $LOCK"
  flock -w "${1:-0}" 9 || die "another install, uninstall or update is running"
}

boot_id() {
  local id
  id=$(cat "${STATIO_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}") || return 1
  [[ $id =~ ^[0-9a-f-]{36}$ ]] && echo "$id"
}

has_watchdog() {
  local d=${STATIO_WATCHDOG_DEV:-$ROOT/dev/watchdog0}
  safe /dev dir && [[ ! -L $d && -e $d ]]
}
