#!/bin/bash
# --root mode, unit printing, net repair, private scan.
source "$(dirname "$0")/lib.sh"
echo "env: WAYLAND_DISPLAY=${WAYLAND_DISPLAY-unset} DISPLAY=${DISPLAY-unset} XDG_SESSION_TYPE=${XDG_SESSION_TYPE-unset}"
U=tester

mkroot() { # fresh|box
  local r
  r=$(mktemp -d /tmp/root.XXXXXX)
  mkdir -p "$r"/{etc/systemd/{system,logind.conf.d},etc/polkit-1/rules.d,etc/sysctl.d,var/lib,usr/local/bin,dev}
  printf '[Manager]\n' >"$r/etc/systemd/system.conf"
  : >"$r/dev/watchdog0"
  printf '[Login]\nHandlePowerKey=ignore\n' >"$r/etc/systemd/logind.conf.d/10-ignore-power-button.conf"
  if [[ $1 == box ]]; then # sleep targets already masked, linger already on
    for t in sleep suspend hibernate hybrid-sleep suspend-then-hibernate; do
      ln -s /dev/null "$r/etc/systemd/system/$t.target"
    done
    mkdir -p "$r/var/lib/systemd/linger"
    : >"$r/var/lib/systemd/linger/$U"
  fi
  echo "$r"
}

roundtrip() { # fresh|box
  local r before out
  r=$(mkroot "$1")
  before=$(tree "$r")
  "$S" install --user $U --root "$r" || return 1
  [[ $(tree "$r") != "$before" ]] || return 1
  out=$("$S" check --root "$r") || { echo "$out"; return 1; }
  out=$("$S" uninstall --root "$r") || return 1
  has "$out" "$r/var/lib/statio/lock stays" || return 1
  has "$out" "sudo rm $r/var/lib/statio/lock && sudo rmdir $r/var/lib/statio" || return 1
  [[ $(tree_kept_lock "$r" fresh) == "$before" ]] || { echo "tree differs"; find "$r"; return 1; }
  # with the lock file already there, a second round is exact
  before=$(tree "$r")
  "$S" install --user $U --root "$r" >/dev/null && "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(tree "$r") == "$before" ]]
}
c_box() { roundtrip box; }
c_fresh() { roundtrip fresh; }

c_nothing_live() {
  : >"$STUBLOG"
  roundtrip fresh || return 1
  [[ ! -s $STUBLOG ]] || { cat "$STUBLOG"; return 1; }
}

actions() { grep '^  ' <<<"$1" | grep -v '^      |'; }
dry_matches() { # fresh|box
  local r before dry real
  r=$(mkroot "$1")
  before=$(tree "$r")
  dry=$("$S" install --user $U --root "$r" --dry-run) || return 1
  [[ $(tree "$r") == "$before" ]] || { echo "install dry run wrote"; return 1; }
  real=$("$S" install --user $U --root "$r") || return 1
  diff <(actions "$dry") <(actions "$real") || return 1
  has "$dry" "HandlePowerKey=poweroff" || return 1
  echo "# edited" >>"$r/etc/sysctl.d/90-statio-panic.conf" # a conflict must show too
  before=$(tree "$r")
  dry=$("$S" uninstall --root "$r" --dry-run) || return 1
  [[ $(tree "$r") == "$before" ]] || { echo "uninstall dry run wrote"; return 1; }
  has "$dry" "CONFLICT: /etc/sysctl.d/90-statio-panic.conf" || return 1
  has "$dry" "remove state file /var/lib/statio-status/status.json" || return 1
  real=$("$S" uninstall --root "$r") && return 1
  diff <(actions "$dry") <(actions "$real")
}
c_dry() { dry_matches fresh && dry_matches box; }

c_two_cycles() { # the same path: saved original A, edited replacement B
  local r p out
  r=$(mkroot fresh)
  p=$r/etc/sysctl.d/90-statio-panic.conf
  echo "# A" >"$p"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  echo "# B" >"$p"
  out=$("$S" uninstall --root "$r" 2>&1) && return 1
  has "$out" "uninstall is incomplete" || return 1
  [[ $(cat "$p") == "# B" ]] || return 1
  [[ -f $r/var/lib/statio/manifest ]] || return 1
  grep -qx "# A" "$r/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf" || return 1
  ! "$S" install --user $U --root "$r" || return 1 # cannot overwrite the saved A
  ! "$S" uninstall --root "$r" || return 1         # still unresolved, A still held
  rm "${p:?}"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$p") == "# A" && ! -e $r/var/lib/statio/manifest && ! -e $r/var/lib/statio/backup && ! -e $r/var/lib/statio-status ]] || return 1
  "$S" install --user $U --root "$r" >/dev/null || return 1
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$p") == "# A" ]]
}

c_retained_backup_blocks_install() {
  local r
  r=$(mkroot fresh)
  mkdir -m 700 "$r/var/lib/statio" "$r/var/lib/statio/backup"
  echo old >"$r/var/lib/statio/backup/kept"
  ! "$S" install --user $U --root "$r" || return 1
  [[ $(cat "$r/var/lib/statio/backup/kept") == old ]]
}

c_seeded_state() {
  local r before f
  r=$(mkroot fresh)
  mkdir -m 700 "$r/var/lib/statio"
  mkdir -m 755 "$r/var/lib/statio-status"
  for f in -status/status.json -status/last-boot-check.json -status/other /run /pending /lock; do
    echo "seed $f" >"$r/var/lib/statio$f"
  done
  before=$(tree "$r")
  "$S" install --user $U --root "$r" >/dev/null || return 1
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(tree "$r") == "$before" ]] || { find "$r/var"; return 1; }
}

c_state_dir_refused() {
  local r side
  r=$(mkroot fresh)
  side=$(mktemp -d /tmp/elsewhere.XXXXXX)
  ln -s "$side" "$r/var/lib/statio"
  ! "$S" install --user $U --root "$r" || return 1
  [[ -z $(ls -A "$side") ]] || return 1
  rm "${r:?}/var/lib/statio"
  mkdir -m 777 "$r/var/lib/statio"
  ! "$S" install --user $U --root "$r"
}

c_symlink_escape() {
  local r out side before
  r=$(mkroot fresh)
  side=$(mktemp -d /tmp/side.XXXXXX)
  mkdir "$side/bin"
  echo sentinel >"$side/bin/keep"
  before=$(tree "$side")
  rmdir "$r/usr/local/bin" "$r/usr/local"
  ln -s "$side" "$r/usr/local"
  out=$("$S" install --user $U --root "$r" 2>&1) && return 1
  has "$out" "refusing: symlink in the path" || return 1
  [[ $(tree "$side") == "$before" && ! -e $r/var/lib/statio ]]
}

refused_unchanged() { # ROOT OUTSIDE COMMAND...: fails, and neither tree changes
  local r=$1 o=$2 before
  before=$(tree "$r")$(tree "$o")
  ! "${@:3}" --root "$r" || { echo "not refused: ${*:3}"; return 1; }
  [[ $(tree "$r")$(tree "$o") == "$before" ]] || { echo "changed: ${*:3}"; return 1; }
}

c_leaf_symlinks() { # planted leaf links, dangling and not, before install
  local r o leaf target
  for leaf in var/lib/statio/lock var/lib/statio/manifest var/lib/systemd/linger/$U \
    var/lib/statio-status/status.json etc/sysctl.d/90-statio-panic.conf usr/local/lib/statio/bin/statio; do
    for target in sentinel absent; do
      r=$(mkroot fresh)
      o=$(mktemp -d /tmp/outside.XXXXXX)
      echo sentinel >"$o/sentinel"
      [[ $leaf != var/lib/statio/* ]] || mkdir -m 700 "$r/var/lib/statio"
      mkdir -p "$r/$(dirname "$leaf")"
      ln -s "$o/$target" "$r/$leaf"
      refused_unchanged "$r" "$o" "$S" install --user $U || { echo "leaf $leaf -> $target"; return 1; }
    done
  done
}
c_leaf_symlinks_uninstall() { # the same, planted after install
  local r o leaf target
  for leaf in var/lib/statio/lock var/lib/statio/manifest var/lib/systemd/linger/$U; do
    for target in sentinel absent; do
      r=$(mkroot fresh)
      o=$(mktemp -d /tmp/outside.XXXXXX)
      "$S" install --user $U --root "$r" >/dev/null || return 1
      cp "$r/var/lib/statio/manifest" "$o/sentinel"
      rm "${r:?}/$leaf"
      ln -s "$o/$target" "$r/$leaf"
      refused_unchanged "$r" "$o" "$S" uninstall || { echo "leaf $leaf -> $target"; return 1; }
    done
  done
}
c_linger_parent() {
  local r o
  r=$(mkroot fresh)
  o=$(mktemp -d /tmp/outside.XXXXXX)
  : >"$o/$U"
  mkdir -p "$r/var/lib/systemd"
  ln -s "$o" "$r/var/lib/systemd/linger"
  refused_unchanged "$r" "$o" "$S" install --user $U || return 1
  rm "${r:?}/var/lib/systemd/linger"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  rm -r "${r:?}/var/lib/systemd/linger"
  ln -s "$o" "$r/var/lib/systemd/linger"
  refused_unchanged "$r" "$o" "$S" uninstall && [[ -e $o/$U ]]
}
c_check_follows_nothing() { # check --root does not read through a planted link either
  local r o out
  r=$(mkroot fresh)
  o=$(mktemp -d /tmp/outside.XXXXXX)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  mv "$r/etc/sysctl.d/90-statio-panic.conf" "$o/"
  ln -s "$o/90-statio-panic.conf" "$r/etc/sysctl.d/90-statio-panic.conf"
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" panic
}
c_edited_to_symlink() { # an installed file replaced by a link: kept, not followed
  local r o out
  r=$(mkroot fresh)
  o=$(mktemp -d /tmp/outside.XXXXXX)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  mv "$r/etc/sysctl.d/90-statio-panic.conf" "$o/keep"
  ln -s "$o/keep" "$r/etc/sysctl.d/90-statio-panic.conf"
  out=$("$S" uninstall --root "$r") && return 1
  has "$out" "CONFLICT: /etc/sysctl.d/90-statio-panic.conf" && [[ -s $o/keep && -L $r/etc/sysctl.d/90-statio-panic.conf ]]
}

bad_manifest() { # ROOT: the current manifest must be refused with nothing changed
  refused_unchanged "$1" /tmp/stubs "$S" uninstall
}
c_tampered_manifest() {
  local r m line
  r=$(mkroot fresh)
  echo precious >"$r/etc/precious"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  m=$r/var/lib/statio/manifest
  cp "$m" /tmp/manifest.good
  for line in "file	$(sha256sum <"$r/etc/precious" | cut -c1-64)	/etc/precious" \
    "state	/etc/precious" "link	/etc/precious	/usr/local/bin/statio" "dir	/etc/../tmp" "bogus	x" "" \
    "state	/var/lib/statio-status/status.json	" "did	reboot" \
    "file	$(printf x | sha256sum | cut -c1-64)	/etc/sysctl.d/90-statio-panic.conf"; do
    cp /tmp/manifest.good "$m"
    echo "$line" >>"$m"
    bad_manifest "$r" || { echo "line: $line"; return 1; }
  done
}
c_manifest_unterminated() {
  local r m
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  m=$r/var/lib/statio/manifest
  truncate -s -1 "$m"
  bad_manifest "$r" || return 1
  : >"$m"
  bad_manifest "$r"
}
c_manifest_mask() {
  local r m
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  m=$r/var/lib/statio/manifest
  cp "$m" /tmp/manifest.good
  sed -i 's/^mask\tsleep.target/mask\tgraphical.target/' "$m"
  bad_manifest "$r" || return 1
  sed '/^mask\tsleep.target/d' /tmp/manifest.good >"$m" # incomplete
  bad_manifest "$r"
}
c_manifest_linger() {
  local r m
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  m=$r/var/lib/statio/manifest
  cp "$m" /tmp/manifest.good
  printf 'linger\tother\tno\n' >>"$m"
  bad_manifest "$r" || return 1
  { cat /tmp/manifest.good; printf 'panic\t5\n'; } >"$m"
  bad_manifest "$r"
}

c_late_state_file() { # appears after install: not ours, kept
  local r
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  echo theirs >"$r/var/lib/statio/run"
  echo theirs >"$r/var/lib/statio-status/last-boot-check.json"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$r/var/lib/statio/run" "$r/var/lib/statio-status/last-boot-check.json") == $'theirs\ntheirs' ]]
}
c_state_occupant() { # stopped between the state line and the write, then someone else's file: kept
  local r out f
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  f=$r/var/lib/statio-status/status.json
  sed -i '/^state\t/q' "$r/var/lib/statio/manifest" # as if it had stopped there
  for body in mine '{"schema_version": 1, "mine": true}' ''; do
    printf '%s' "$body" >"$f"
    out=$("$S" uninstall --root "$r") && return 1
    has "$out" "CONFLICT: /var/lib/statio-status/status.json does not look like" || return 1
    [[ $(cat "$f") == "$body" && -f $f && -f $r/var/lib/statio/manifest ]] || return 1
  done
  rm "${f:?}"
  "$S" uninstall --root "$r" >/dev/null && [[ ! -e $r/var/lib/statio/manifest ]]
}
c_new_occupant() { # the saved original is never put on top of something new
  local r out p b
  r=$(mkroot fresh)
  p=$r/var/lib/statio/pending
  b=$r/var/lib/statio/backup/%var%lib%statio%pending
  mkdir -m 700 "$r/var/lib/statio"
  echo original >"$p"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  echo occupant >"$p"
  out=$("$S" uninstall --root "$r") && return 1
  has "$out" "is occupied" || return 1
  [[ $(cat "$p") == occupant && $(cat "$b") == original && -f $r/var/lib/statio/manifest ]] || return 1
  rm "${p:?}"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$p") == original && ! -e $r/var/lib/statio/manifest ]]
}
c_changed_backup() { # a saved original changed after install is a conflict, file and link
  local r out p b
  r=$(mkroot fresh)
  p=etc/sysctl.d/90-statio-panic.conf
  echo original >"$r/$p"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  b=$r/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf
  echo tampered >"$b"
  out=$("$S" uninstall --root "$r") && return 1
  has "$out" "CONFLICT: the saved original of /$p was changed after install; keeping it" || return 1
  [[ $(cat "$b") == tampered && -f $r/var/lib/statio/manifest ]] || return 1
  echo original >"$b" # put right by hand: the restore goes through
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$r/$p") == original && ! -e $r/var/lib/statio/manifest ]] || return 1
  # the same for a saved link
  r=$(mkroot fresh)
  ln -s /usr/lib/x "$r/etc/systemd/system/sleep.target"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  b=$r/var/lib/statio/backup/%etc%systemd%system%sleep.target
  [[ -L $b && $(readlink "$b") == /usr/lib/x ]] || return 1
  ln -sfn /usr/lib/y "$b"
  out=$("$S" uninstall --root "$r") && return 1
  has "$out" "CONFLICT: the saved original of /etc/systemd/system/sleep.target was changed after install; keeping it" || return 1
  [[ -L $b && $(readlink "$b") == /usr/lib/y && -f $r/var/lib/statio/manifest ]] || return 1
  ln -sfn /usr/lib/x "$b"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ -L $r/etc/systemd/system/sleep.target && $(readlink "$r/etc/systemd/system/sleep.target") == /usr/lib/x && ! -e $r/var/lib/statio/manifest ]]
}
c_link_target_newline() { # a link target with an added trailing newline is a conflict
  local r out
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  ln -sfn $'/usr/local/lib/statio/bin/statio\n' "$r/usr/local/bin/statio" # edited: the target gains a newline
  out=$("$S" uninstall --root "$r" 2>&1) && return 1
  has "$out" "CONFLICT: /usr/local/bin/statio was changed after install; keeping it" || return 1
  [[ -L $r/usr/local/bin/statio && $(readlink "$r/usr/local/bin/statio") == /usr/local/lib/statio/bin/statio ]] || return 1
  [[ -f $r/var/lib/statio/manifest ]] || return 1
  # put right by hand: the exact target again, uninstall finishes
  ln -sfn /usr/local/lib/statio/bin/statio "$r/usr/local/bin/statio"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ ! -e $r/usr/local/bin/statio && ! -e $r/var/lib/statio/manifest ]]
}

c_backup_across_fs_refused() { # a file to save on another filesystem: refused, nothing changed
  local r out bin before
  r=$(mkroot fresh)
  echo original >"$r/etc/sysctl.d/90-statio-panic.conf"
  bin=$(mktemp -d /tmp/stat.XXXXXX)
  printf '#!/bin/bash\n[[ $1 == -c && $2 == %%d && $3 == "%s" ]] && { echo 99; exit 0; }\nexec /usr/bin/stat "$@"\n' \
    "$r/etc/sysctl.d/90-statio-panic.conf" >"$bin/stat"
  chmod +x "$bin/stat"
  before=$(tree "$r")
  out=$(PATH="$bin:$PATH" "$S" install --user $U --root "$r" 2>&1) && return 1
  has "$out" "/etc/sysctl.d/90-statio-panic.conf is on another filesystem" || return 1
  has "$out" "nothing was changed" || return 1
  [[ $(tree "$r") == "$before" && ! -e $r/var/lib/statio ]]
}

c_link_force_target() { # the temporary link is never treated as a directory: ln -sT
  local r bindir
  r=$(mkroot fresh)
  bindir=$(mktemp -d /tmp/lnbin.XXXXXX)
  # an ln that refuses to run without -T: install must still succeed
  printf '#!/bin/sh\n[ "$1" = "-s" ] && exit 1\nexec /usr/bin/ln "$@"\n' >"$bindir/ln"
  chmod +x "$bindir/ln"
  PATH="$bindir:$PATH" "$S" install --user $U --root "$r" >/dev/null || return 1
  [[ -L $r/usr/local/bin/statio ]] || return 1
  "$S" uninstall --root "$r" >/dev/null
}
c_missing_backup() {
  local r out p
  r=$(mkroot fresh)
  p=etc/sysctl.d/90-statio-panic.conf
  echo original >"$r/$p"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  rm "${r:?}/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf"
  out=$("$S" uninstall --root "$r") && return 1
  has "$out" "is missing" && [[ -f $r/var/lib/statio/manifest ]] || return 1
  echo original >"$r/$p" # put back by hand
  "$S" uninstall --root "$r" >/dev/null && [[ $(cat "$r/$p") == original && ! -e $r/var/lib/statio/manifest ]]
}
c_fifo_backup() { # a FIFO where a saved original was: conflict, never a blocking read
  local r out p
  r=$(mkroot fresh)
  p=etc/sysctl.d/90-statio-panic.conf
  echo original >"$r/$p"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  rm "${r:?}/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf"
  mkfifo "$r/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf"
  out=$(timeout 30 "$S" uninstall --root "$r") && return 1
  has "$out" "CONFLICT: the saved original of /$p was changed after install; keeping it" || return 1
  has "$out" "uninstall is incomplete" || return 1
  [[ -p $r/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf && -f $r/var/lib/statio/manifest ]] || return 1
  rm "${r:?}/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf"
  echo original >"$r/var/lib/statio/backup/%etc%sysctl.d%90-statio-panic.conf" # put right by hand
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(cat "$r/$p") == original && ! -e $r/var/lib/statio/manifest ]]
}

# Kill install or uninstall at every step in turn; uninstall must then finish
# and give back the starting tree.
c_crash_anywhere() {
  local r before i which first steps done_ok copy
  copy=$(mktemp -d /tmp/crash.XXXXXX)
  cp -r "$REPO/bin" "$REPO/lib" "$copy/"
  # die without cleanup right before (even) or right after (odd) step CRASH/2
  python3 -I - "$copy/lib/install.sh" <<'PY' || return 1
import sys
p = sys.argv[1]
s = open(p).read()
old = '  "${@:2}" || die "failed: $1"\n'
assert s.count(old) == 1
s = s.replace(old, '  [[ ${CRASH:-} != $((STEP * 2)) ]] || kill -9 $$\n' + old +
              '  [[ ${CRASH:-} != $((STEP * 2 + 1)) ]] || kill -9 $$\n  STEP=$((STEP + 1))\n')
old = '    mv -T "$tmp" "$ROOT$1" && sync'
c = open(p.replace("install", "common")).read()
assert c.count(old) == 1
open(p.replace("install", "common"), "w").write(c.replace(old, '    { [[ -z ${CRASHW:-} ]] || { WN=$((${WN:-0} + 1)); [[ $WN != "$CRASHW" ]] || kill -9 $$; }; } &&\n' + old))
open(p, "w").write("STEP=0\n" + s)
PY
  for which in CRASH CRASHW; do
    [[ $which == CRASH ]] && first=0 || first=1 # writes are counted from 1
    for ((i = first; ; i++)); do
      r=$(mkroot fresh)
      echo original >"$r/etc/sysctl.d/90-statio-panic.conf"
      ln -s /usr/lib/x "$r/etc/systemd/system/sleep.target"
      before=$(tree "$r")
      done_ok=1
      { env $which=$i "$copy/bin/statio" install --user $U --root "$r" >/dev/null 2>&1 || done_ok=0; } 2>/dev/null
      if [[ -e $r/var/lib/statio/manifest ]]; then
        "$S" uninstall --root "$r" >/tmp/out 2>&1 || { echo "$which=$i install"; cat /tmp/out; return 1; }
      fi
      # stopped inside a write, a hidden temp file may stay, and so its directory
      find "$r" -name '.statio.*' -delete
      find "$r/var/lib/statio-status" "$r/usr/local/lib" "$r"/etc/systemd/{sleep,system}.conf.d \
        "$r"/etc/systemd/{user,system/*.wants} "$r/etc/tmpfiles.d" "$r/var/lib/statio/backup" -type d -empty -delete 2>/dev/null
      if [[ -e $r/var/lib/statio/lock ]]; then
        [[ $(tree_kept_lock "$r" fresh) == "$before" ]]
      else
        rmdir "$r/var/lib/statio" 2>/dev/null; [[ $(tree "$r") == "$before" ]]
      fi || { echo "$which=$i install: tree differs"; find "$r"; return 1; }
      ((!done_ok)) || break
    done
    steps=$i
    ((steps > 20)) || { echo "only $steps steps"; return 1; }
  done
  for ((i = 0; ; i++)); do
    r=$(mkroot fresh)
    echo original >"$r/etc/sysctl.d/90-statio-panic.conf"
    ln -s /usr/lib/x "$r/etc/systemd/system/sleep.target"
    before=$(tree "$r")
    "$S" install --user $U --root "$r" >/dev/null || return 1
    ! CRASH=$i "$copy/bin/statio" uninstall --root "$r" >/dev/null 2>&1 || break
    if [[ -e $r/var/lib/statio/manifest ]]; then
      "$S" uninstall --root "$r" >/tmp/out 2>&1 || { echo "uninstall $i"; cat /tmp/out; return 1; }
    fi
    [[ $(tree_kept_lock "$r" fresh) == "$before" ]] || { echo "uninstall $i: tree differs"; find "$r"; return 1; }
  done
  ((i > 20))
}

c_locked() {
  local r
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  has "$(flock "$r/var/lib/statio/lock" "$S" uninstall --root "$r" 2>&1)" "is running" || return 1
  [[ -f $r/var/lib/statio/manifest ]] || return 1
  "$S" uninstall --root "$r" >/dev/null || return 1
  has "$(flock "$r/var/lib/statio/lock" "$S" install --user $U --root "$r" 2>&1)" "is running" || return 1
  [[ ! -e $r/var/lib/statio/manifest ]]
}

c_renamed() {
  local r copy
  r=$(mkroot fresh)
  copy=$(mktemp -d /tmp/renamed.XXXXXX)
  cp -r "$REPO/bin" "$REPO/lib" "$copy/"
  sed -i 's/^NAME=.*/NAME=otter/' "$copy/lib/name.sh"
  "$copy/bin/statio" install --user $U --root "$r" >/dev/null || return 1
  [[ -x $r/usr/local/lib/otter/bin/otter && $(readlink "$r/usr/local/bin/otter") == /usr/local/lib/otter/bin/otter ]] || return 1
  [[ -z $(find "$r" -name '*statio*') ]] || return 1
  "$copy/bin/statio" uninstall --root "$r" >/dev/null
}

c_unit_text() {
  local r net post k
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  net=$(cat "$r/etc/systemd/system/statio-net-repair.service")
  post=$(cat "$r/etc/systemd/system/statio-postboot.service")
  for k in NoNewPrivileges=yes PrivateTmp=yes ProtectSystem=strict; do
    has "$net" "$k" || return 1
    has "$post" "$k" || return 1
  done
  has "$net" ProtectHome=yes && has "$post" ProtectHome=read-only || return 1
  has "$net" TimeoutStartSec=90 || return 1
  # ss must still see every process: nothing hides /proc or the PIDs
  hasnot "$net" PrivatePIDs && hasnot "$net" ProtectProc || return 1
  has "$post" TimeoutStartSec=300 || return 1
  hasnot "$net" ReadWritePaths || return 1
  has "$net" RuntimeDirectory=statio && has "$net" RuntimeDirectoryMode=0700 && has "$net" RuntimeDirectoryPreserve=yes || return 1
  has "$post" ConditionPathExists=/var/lib/statio/pending || return 1
  grep -qx "ReadWritePaths=/var/lib/statio /var/lib/statio-status" <<<"$post"
}

put_logind() { printf "$2" >"$1/etc/systemd/logind.conf.d/99-x.conf"; }
c_parsing() { # each broken input: valid JSON and exactly the right failed id
  local r out f
  json() { "$S" check --json --root "$r" || true; }
  fresh_install() { r=$(mkroot fresh) && "$S" install --user $U --root "$r" >/dev/null; }

  fresh_install || return 1
  put_logind "$r" '[Login]\r\nHandlePowerKey = ignore\r\n'
  out=$(json); fails_only "$out" power-key || return 1
  put_logind "$r" '[Login]\r\nHandlePowerKey = poweroff\r\n'
  "$S" check --root "$r" >/dev/null || return 1
  put_logind "$r" '[Login]\nHandlePowerKey=a\001b\n'
  out=$(json); fails_only "$out" power-key || return 1

  fresh_install || return 1
  rm "${r:?}/etc/sysctl.d/90-statio-panic.conf"
  out=$(json); fails_only "$out" panic || return 1

  fresh_install || return 1
  printf '// subject.user == "tester"\n' >"$r/etc/polkit-1/rules.d/50-statio-power.rules"
  out=$(json); fails_only "$out" polkit-rule || return 1
  printf 'x(); // subject.user == "tester"\n/* subject.user ==\n subject.user == "tester" */ y();\n' \
    >"$r/etc/polkit-1/rules.d/50-statio-power.rules"
  out=$(json); fails_only "$out" polkit-rule || return 1

  fresh_install || return 1 # the right key in the wrong section, or in no section
  put_logind "$r" '[Login]\nHandlePowerKey=ignore\n[Other]\nHandlePowerKey=poweroff\n'
  out=$(json); fails_only "$out" power-key || return 1
  put_logind "$r" 'HandlePowerKey=ignore\n'
  "$S" check --root "$r" >/dev/null || return 1

  fresh_install || return 1
  f=$r/etc/systemd/system.conf.d/90-statio-watchdog.conf
  sed -i 's/RebootWatchdogSec=2min/RebootWatchdogSec=10min/' "$f"
  out=$(json); fails_only "$out" watchdog || return 1
  sed -i 's/RebootWatchdogSec=10min/RebootWatchdogSec = 120/' "$f"
  "$S" check --root "$r" >/dev/null
}

c_refusals() {
  local r
  r=$(mkroot fresh)
  ! "$S" install --root "$r" || return 1
  ! "$S" install --root "$r" --user 'a";x' || return 1
  ! "$S" install --root / --user $U || return 1
  ! "$S" install --user $U || return 1 # live, not root
  "$S" install --user $U --root "$r" >/dev/null || return 1
  ! "$S" install --user $U --root "$r" # twice
}

c_polkit() {
  local r f
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  f=$(cat "$r/etc/polkit-1/rules.d/50-statio-power.rules")
  [[ $(grep -c '"org\.freedesktop\.login1\.' <<<"$f") == 4 ]] || return 1
  has "$f" 'subject.user == "tester"' || return 1
  hasnot "$f" ignore-inhibit || return 1
  hasnot "$(grep -v '^//' <<<"$f")" subject.local
}

c_polkit_exact() { # check passes only against the exact rule install writes
  local r out f good
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  f=$r/etc/polkit-1/rules.d/50-statio-power.rules
  "$S" check --root "$r" >/dev/null || return 1
  good=$(cat "$f")
  # names the user but lists no actions: not our rule
  cat >"$f" <<'R'
polkit.addRule(function(action, subject) {
  if (subject.user == "tester") {
    return polkit.Result.YES;
  }
});
R
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" polkit-rule || return 1
  # one extra line at the end already differs
  printf '%s\n// mine\n' "$good" >"$f"
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" polkit-rule || return 1
  # the exact rule passes again
  printf '%s\n' "$good" >"$f"
  "$S" check --root "$r" >/dev/null
}

c_polkit_bytes() { # the readable polkit check compares bytes, not text
  local r out f good
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  f=$r/etc/polkit-1/rules.d/50-statio-power.rules
  "$S" check --root "$r" >/dev/null || return 1
  good=$(cat "$f")
  printf '%s\n\n' "$good" >"$f" # one extra blank line at the end
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" polkit-rule || return 1
  printf '%s' "$good" >"$f" # the final newline missing
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" polkit-rule || return 1
  printf '%s\n' "$good" >"$f" # exact again
  "$S" check --root "$r" >/dev/null
}

c_check_fails_named() {
  local r out
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  printf '[Login]\nHandlePowerKey=ignore\n' >"$r/etc/systemd/logind.conf.d/99-later.conf"
  rm "$r/etc/systemd/system/suspend.target"
  out=$("$S" check --root "$r") && return 1
  has "$out" "FAIL  power-key" || return 1
  has "$out" "FAIL  sleep-targets-masked" || return 1
  has "$out" "ok    linger"
}

c_agent_memory() {
  local r out d f v
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  for d in t3code tmux-spawn; do
    f=$r/etc/systemd/user/$d-.scope.d/90-statio-memory.conf
    [[ $(cat "$f") == $'[Scope]\nMemoryMax=40%\nMemorySwapMax=20%\nOOMPolicy=continue' ]] || { cat "$f"; return 1; }
    for v in infinity 100% ''; do # a later file that lifts the limit
      printf '[Scope]\nMemoryMax=%s\n' "$v" >"${f%/*}/95-mine.conf"
      out=$("$S" check --json --root "$r") && { echo "passed: $v"; return 1; }
      fails_only "$out" agent-memory && has "$out" "$d-.scope: MemoryMax=${v:-infinity}" || return 1
    done
    for v in 60% 2.5G 3221225472 08G 0 0% 400% -1 lots; do # another limit is fine
      printf '[Scope]\nMemoryMax=%s\n' "$v" >"${f%/*}/95-mine.conf"
      "$S" check --root "$r" >/dev/null || { echo "refused: $v"; return 1; }
    done
    rm "${f%/*}/95-mine.conf"
    mv "$f" "$r/saved"
    out=$("$S" check --json --root "$r") && return 1
    fails_only "$out" agent-memory || return 1
    mv "$r/saved" "$f"
  done
  # a limit for the user's own tmux panes stays after uninstall
  printf '[Scope]\nMemoryMax=60%%\n' >"$r/etc/systemd/user/tmux-spawn-.scope.d/95-mine.conf"
  "$S" uninstall --root "$r" >/dev/null || return 1
  [[ $(ls "$r/etc/systemd/user/tmux-spawn-.scope.d") == 95-mine.conf && ! -e $r/etc/systemd/user/t3code-.scope.d ]]
}

c_temp() {
  local r out before k
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  [[ $(readlink "$r/etc/systemd/system/tmp.mount") == /dev/null ]] || return 1
  [[ $(cat "$r/etc/tmpfiles.d/90-statio-tmp.conf") == "D! /tmp 1777 root root 10d" ]] || return 1
  rm "$r/etc/systemd/system/tmp.mount"
  out=$("$S" check --json --root "$r") && return 1
  fails_only "$out" temp-on-disk || return 1
  # a setup that is not systemd's default is never touched, and never emptied at boot
  for k in fstab fstab-slash unit masked; do
    r=$(mkroot fresh)
    case $k in
    fstab) printf '# /tmp x\nUUID=1 / btrfs rw 0 0\nUUID=2\t/tmp\text4 rw 0 0\n' >"$r/etc/fstab" ;;
    fstab-slash) echo 'tmpfs /tmp/ tmpfs size=1G 0 0' >"$r/etc/fstab" ;;
    unit) echo '[Mount]' >"$r/etc/systemd/system/tmp.mount" ;;
    masked) ln -s /dev/null "$r/etc/systemd/system/tmp.mount" ;;
    esac
    before=$(tree "$r")
    out=$("$S" install --user $U --root "$r") || return 1
    has "$out" "left as it is" && [[ ! -e $r/etc/tmpfiles.d ]] || { echo "$k: touched"; return 1; }
    "$S" uninstall --root "$r" >/dev/null || return 1
    [[ $(tree_kept_lock "$r" fresh) == "$before" ]] || { echo "$k: tree differs"; return 1; }
  done
  # a comment or another mount point is not a /tmp line
  r=$(mkroot fresh)
  printf '#tmpfs /tmp tmpfs rw 0 0\n # tmpfs /tmp tmpfs\nUUID=1 /tmp2 ext4 rw 0 0\n' >"$r/etc/fstab"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  [[ -L $r/etc/systemd/system/tmp.mount ]]
}

c_memory_dropin_precedence() {
  local r f d out
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  d=$r/etc/systemd/user/t3code-.scope.d
  ok() { "$S" check --root "$r" >/dev/null; }
  bad() { out=$("$S" check --json --root "$r") && return 1; fails_only "$out" agent-memory; }
  # Absolute values above RAM, byte ordering, and a removed swap cap.
  printf '[Scope]\nMemoryMax=999T\n' >"$d/90_a.conf"
  LC_ALL=C bad || return 1
  printf '[Scope]\nMemoryMax=infinity\n' >"$d/90_a.conf"
  LC_ALL=C bad || return 1
  printf '[Scope]\nMemoryMax=0.5G\nMemoryMax=0\nMemoryMax=8GiB\nMemoryMax=60%% # note\n' >"$d/90_a.conf"
  ok || return 1
  printf 'MemorySwapMax=infinity\n' >>"$d/90_a.conf"
  bad || return 1
  rm "$d/90_a.conf"
  # For one basename the earlier lookup path wins, then the longer name.
  # Different basenames apply in byte order.
  local etc=$r/etc/systemd/user usr=$r/usr/lib/systemd/user
  local home=$r/home/tester/.config/systemd/user runtime=$r/run/user/1000/systemd/user.control
  mkdir -p "$etc"/{scope.d,tmux-.scope.d} "$home/t3code-.scope.d" "$runtime/t3code-.scope.d" "$usr/t3code-claude-.scope.d"
  printf 'tester:x:1000:1000::/home/tester:/bin/sh\n' >"$r/etc/passwd"
  mkdir -p "$home"/{tmux-.scope.d,scope.d} "$etc/t3code-claude-.scope.d"
  for f in "$etc/scope.d/95-all.conf" "$etc/tmux-.scope.d/95-tmux.conf" \
    "$home/t3code-.scope.d/90-statio-memory.conf" "$runtime/t3code-.scope.d/90-statio-memory.conf" \
    "$home/tmux-.scope.d/90-statio-memory.conf" "$etc/t3code-claude-.scope.d/90-statio-memory.conf"; do
    printf '[Scope]\nMemoryMax=infinity\nMemorySwapMax=infinity\n' >"$f"
    bad || { echo "passed with $f"; return 1; }
    rm "$f"
  done
  # Same basename, but statio's file ranks first.
  for f in "$usr/t3code-claude-.scope.d/90-statio-memory.conf" "$home/scope.d/90-statio-memory.conf"; do
    printf '[Scope]\nMemoryMax=infinity\nMemorySwapMax=infinity\n' >"$f"
    ok || { echo "failed with $f"; return 1; }
    rm "$f"
  done
  ln -s /dev/null "$home/t3code-.scope.d/90-statio-memory.conf"
  bad || return 1
  rm "$home/t3code-.scope.d/90-statio-memory.conf"
  ln -s /missing "$etc/scope.d/95-unreadable.conf"
  bad || return 1
  rm "$etc/scope.d/95-unreadable.conf"
  ok
}

c_memory_rejected_lines() {
  local r f v
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  f=$r/etc/systemd/user/tmux-spawn-.scope.d/95-test.conf
  for v in 0.5G lots '60% # note' 0 8g 8GiB; do
    printf '[Scope]\nMemoryMax=%s\n' "$v" >"$f"
    "$S" check --root "$r" >/dev/null || { echo "did not accept effective limit with MemoryMax=$v"; return 1; }
  done
  for v in +100% 1000‰ 10000‱ '999999999999999B 1' $'infinity\n[Bad\nMemoryMax=40%'; do
    printf '[Scope]\nMemoryMax=%s\n' "$v" >"$f"
    "$S" check --root "$r" >/dev/null && { echo "passed without a limit: MemoryMax=$v"; return 1; }
  done
  for v in +40% 400‰ 4000‱ '1G 1B 1'; do
    printf '[Scope]\nMemoryMax=infinity\nMemoryMax=%s\n' "$v" >"$f"
    "$S" check --root "$r" >/dev/null || { echo "did not read MemoryMax=$v"; return 1; }
  done
}

c_owner_tmp_offline() {
  local r out
  r=$(mkroot fresh)
  printf 'tmpfs /tmp tmpfs rw 0 0\n' >"$r/etc/fstab"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  rm "$r/etc/fstab" # ownership was decided at install
  out=$("$S" check --root "$r") || { echo "$out"; return 1; }
  has "$out" "set up by the owner; not managed"
}

c_tmp_owner_dropin() {
  local r out
  r=$(mkroot fresh)
  mkdir "$r/etc/systemd/system/tmp.mount.d"
  printf '[Mount]\nOptions=mode=1777,size=2G\n' >"$r/etc/systemd/system/tmp.mount.d/size.conf"
  out=$("$S" install --user $U --root "$r") || return 1
  has "$out" "left as it is" &&
    [[ ! -e $r/etc/tmpfiles.d && ! -L $r/etc/systemd/system/tmp.mount ]] || return 1
  local fresh before
  fresh=$(mkroot fresh)
  mkdir -p "$fresh/run/systemd/system"
  ln -s /dev/null "$fresh/run/systemd/system/tmp.mount"
  before=$(tree "$fresh")
  out=$("$S" install --user $U --root "$fresh" 2>&1) && return 1
  has "$out" "reboot first" && [[ $(tree "$fresh") == "$before" ]]
}

c_no_watchdog() {
  local r
  r=$(mkroot fresh)
  rm "$r/dev/watchdog0"
  "$S" install --user $U --root "$r" >/dev/null || return 1
  [[ ! -e $r/etc/systemd/system.conf.d ]] || return 1
  has "$("$S" check --root "$r")" "ok    watchdog"
}

c_json() {
  local r out doc got
  r=$(mkroot fresh)
  "$S" install --user $U --root "$r" >/dev/null || return 1
  out=$("$S" check --json --root "$r") || return 1
  got=$(python3 -I -c 'import json,sys
d=json.load(sys.stdin)
assert d["schema_version"]==1 and type(d["schema_version"]) is int and d["ok"] is True
print("\n".join(sorted(c["id"] for c in d["checks"])))' <<<"$out") || return 1
  doc=$(sed -n '/^## Check ids/,/^## Exit/s/^| `\([a-z-]*\)` .*/\1/p' "$REPO/docs/check-json.md" | sort)
  [[ -n $doc && $doc == "$got" ]] || { diff <(echo "$doc") <(echo "$got"); return 1; }
  # a failing, multi-line detail must still be valid JSON
  echo '{"schema_version": 1, "user": "tester", "run": {"status": "failed", "rollback": "a\nb"}}' >"$r/var/lib/statio-status/status.json"
  out=$("$S" check --json --root "$r") && return 1
  python3 -I -c 'import json,sys; assert json.load(sys.stdin)["ok"] is False' <<<"$out"
}

c_status() { has "$("$S" status)" "not installed"; }

c_unit() {
  local u s
  u=$("$S" unit --user agent -- my-agent --msg 'a "b" 50% $x') || return 1
  has "$u" 'Environment=PATH=%h/.local/bin:%h/.cargo/bin:' || return 1
  has "$u" 'ExecStart=/usr/bin/env "my-agent" "--msg" "a \"b\" 50%% $$x"' || return 1
  has "$u" Restart=on-failure || return 1
  has "$u" StartLimitBurst= || return 1
  has "$u" MemoryMax=40% && has "$u" MemorySwapMax=20% && has "$u" OOMPolicy=continue || return 1
  has "$u" WantedBy=default.target || return 1
  s=$(SUDO_USER=root "$S" unit --system agent -- /usr/bin/true) || return 1
  has "$s" User=root || return 1
  has "$s" 'ExecStart="/usr/bin/true"' || return 1
  has "$s" /.cargo/bin || return 1
  ! "$S" unit --user '../x' -- true || return 1
  ! "$S" unit --user agent true
}

c_unit_refusals() {
  local out c
  # a relative command that starts with - or contains = is refused
  for c in -i A=b foo=bar; do
    out=$("$S" unit --user agent -- "$c" 2>&1) && { echo "accepted: $c"; return 1; }
    has "$out" "must not start with '-'" || return 1
    [[ $out != *'[Service]'* ]] || return 1
  done
  # an absolute path may still contain =
  out=$("$S" unit --user agent -- /opt/a=b/run) || return 1
  has "$out" 'ExecStart="/opt/a=b/run"' || return 1
  # a home path with characters outside the allow list is refused
  out=$(SUDO_USER=badhome "$S" unit --system agent -- /usr/bin/true 2>&1) && return 1
  has "$out" "unsafe characters in the home directory" || return 1
  # newlines in the command or in an argument: non-zero, no unit on stdout
  out=$("$S" unit --user agent -- $'a\nb') && return 1
  [[ -z $out ]] || { echo "printed: $out"; return 1; }
  out=$("$S" unit --user agent -- cmd $'a\nb') && return 1
  [[ -z $out ]] || { echo "printed: $out"; return 1; }
}

c_unit_empty_and_relative_home() {
  local out
  out=$("$S" unit --user agent -- "" 2>&1) && return 1
  has "$out" "command is empty" || return 1
  [[ $out != *'[Service]'* ]] || return 1
  out=$(SUDO_USER=relhome "$S" unit --system agent -- /usr/bin/true 2>&1) && return 1
  has "$out" "not absolute" || return 1
  [[ $out != *'[Service]'* ]]
}

ST=/run/statio/net-repair
net_reset() { # as on a box that has been healthy
  chmod 700 /run/statio 2>/dev/null
  rm -rf /run/statio
  rm -f "${STATE:?}"/{offline,ts,ts-fails,ts-garbage,tsd,ss,ss-fails}
  mkdir -m 700 /run/statio
  : >"$STUBLOG"
  NOW=1000
  tick 1
}
NR=$REPO/lib/net-repair
tick() { # N: N runs, two minutes apart
  local i
  for ((i = 0; i < $1; i++)); do
    STATIO_NOW=$NOW "$NR" || return 1
    NOW=$((NOW + 120))
  done
}
restarts() { grep -c "^systemctl restart ${1:-}" "$STUBLOG" || true; }
no_power() { ! grep -Ei '^(reboot|poweroff|shutdown|halt|nmcli)|systemctl .*(reboot|poweroff|halt|kexec|isolate)' "$STUBLOG"; }
quiet() { # N ticks with zero restarts
  tick "$1" || return 1
  [[ $(restarts) == 0 ]] || { echo "restarts: $(restarts)"; return 1; }
  no_power
}

c_net_healthy_tailscale() { net_reset; : >"$STATE/offline"; quiet 50; }
c_net_status_fails() { # exits non-zero with JSON that names a bad state
  net_reset
  : >"$STATE/ts-fails"
  echo NoState >"$STATE/ts"
  quiet 16 || return 1
  : >"$STATE/offline"
  quiet 16
}
c_net_garbage() { net_reset; : >"$STATE/ts-garbage"; quiet 5 && : >"$STATE/offline" && quiet 16; }
c_net_human_states() {
  local st
  for st in NeedsLogin NeedsMachineAuth Stopped SomethingNew 'No State'; do
    net_reset
    echo "$st" >"$STATE/ts"
    quiet 5 && : >"$STATE/offline" && quiet 16 || { echo "in $st"; return 1; }
  done
}
c_net_daemon_down() { # stopped on purpose: never started, but the network may be repaired
  net_reset
  echo inactive >"$STATE/tsd"
  : >"$STATE/ts-fails"
  quiet 5 || return 1
  : >"$STATE/offline"
  tick 16 || return 1
  [[ $(restarts tailscaled) == 0 ]] && (($(restarts NetworkManager) > 0)) && no_power || return 1
  net_reset # systemd gives no answer: treat tailscaled as up
  echo noanswer >"$STATE/tsd"
  : >"$STATE/ts-fails"
  : >"$STATE/offline"
  quiet 16
}
c_net_absent() {
  mkdir -p /tmp/no-tailscale
  ln -sf /usr/bin/* /tmp/stubs/* /tmp/no-tailscale/
  rm /tmp/no-tailscale/tailscale
  local PATH=/tmp/no-tailscale
  net_reset
  : >"$STATE/offline"
  tick 16 || return 1
  [[ $(restarts tailscaled) == 0 ]] && (($(restarts NetworkManager) > 0)) && no_power
}
c_net_known_bad() { # online, but Tailscale is stuck
  net_reset
  echo NoState >"$STATE/ts"
  quiet 1 || return 1 # once may be a normal start
  tick 1 || return 1
  [[ $(restarts tailscaled) == 1 && $(restarts NetworkManager) == 0 ]] || return 1
  tick 3 || return 1 # inside the cooldown
  [[ $(restarts) == 1 ]] || return 1
  tick 5 || return 1
  [[ $(restarts tailscaled) == 2 && $(restarts NetworkManager) == 0 ]]
}
c_net_budget() {
  local i prev=0 last=-1000 n
  net_reset
  echo NoState >"$STATE/ts"
  : >"$STATE/offline"
  for ((i = 0; i < 50; i++)); do
    tick 1 || return 1
    n=$(restarts)
    ((n - prev <= 1)) || return 1
    if ((n > prev)); then
      ((NOW - 120 - last >= 600)) || { echo "cooldown broken at tick $i"; return 1; }
      last=$((NOW - 120))
    fi
    prev=$n
  done
  [[ $(restarts) == 6 ]] || { echo "actions: $(restarts)"; return 1; }
  no_power || return 1
  # probes pass but Tailscale is unreadable: not a recovery, no new budget
  rm "${STATE:?}/offline"
  : >"$STATE/ts-fails"
  tick 3 || return 1
  rm "${STATE:?}/ts-fails"
  : >"$STATE/offline"
  tick 16 || return 1
  [[ $(restarts) == 6 ]] || { echo "budget came back"; return 1; }
  # a confirmed recovery gives it back
  rm "${STATE:?}/offline" "${STATE:?}/ts"
  tick 1 || return 1
  : >"$STATE/offline"
  echo NoState >"$STATE/ts"
  tick 8 || return 1
  (($(restarts) > 6))
}
c_net_save_fails() {
  net_reset
  echo NoState >"$STATE/ts"
  : >"$STATE/offline"
  chmod 500 /run/statio
  quiet 50 || return 1
  chmod 700 /run/statio # the same right after a boot, with no file yet
  rm "${ST:?}"
  chmod 500 /run/statio
  quiet 50 || return 1
  [[ ! -e $ST ]] || return 1
  # only the reservation itself fails: the failed-tick count is saved, the action is not
  net_reset
  echo NoState >"$STATE/ts"
  : >"$STATE/offline"
  sed 's/^  save || { log "cannot save state; not/  false || { log "cannot save state; not/; s#^\. .*#NAME=statio#' "$REPO/lib/net-repair" >/tmp/nr
  ! cmp -s /tmp/nr "$REPO/lib/net-repair" || return 1
  grep -q 'false || { log' /tmp/nr || return 1
  chmod +x /tmp/nr
  NR=/tmp/nr quiet 50
}
c_net_fresh_boot() { # /run is empty and the network never came up
  net_reset
  rm "${ST:?}"
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  quiet 1 || return 1
  tick 1 || return 1
  [[ $(restarts NetworkManager) == 1 && $(restarts) == 1 ]] || return 1
  tick 48 || return 1
  [[ $(restarts) == 6 ]] && no_power
}
c_net_reset_states() { # probes pass on a spent budget: which states give it back
  local st want
  for st in Running:0 Stopped:0 NeedsLogin:0 NeedsMachineAuth:0 unknown:6 garbage:6 SomethingNew:6 NoState:6 Starting:6; do
    want=${st#*:} st=${st%:*}
    net_reset
    echo "3 6 100" >$ST
    case $st in
    unknown) : >"$STATE/ts-fails" ;; # fails while printing Running
    garbage) : >"$STATE/ts-garbage" ;;
    *) echo "$st" >"$STATE/ts" ;;
    esac
    quiet 1 || return 1
    [[ $(cut -d' ' -f2 $ST) == "$want" ]] || { echo "$st: $(cat $ST), wanted $want"; return 1; }
  done
}
c_net_corrupt() {
  local bad
  for bad in garbage '' '1 2' '1 2 3 4' '1 -2 3' '08 0 0' $'1 0 0\n1 0 0' EMPTY; do
    net_reset
    if [[ $bad == EMPTY ]]; then : >$ST; else printf '%s\n' "$bad" >$ST; fi
    echo NoState >"$STATE/ts"
    : >"$STATE/offline"
    quiet 20 || { echo "state: $bad"; return 1; }
    rm "${STATE:?}/ts" "${STATE:?}/offline" # confirmed recovery, then it may act again
    tick 1 || return 1
    echo NoState >"$STATE/ts"
    : >"$STATE/offline"
    tick 8 || return 1
    (($(restarts) > 0)) || { echo "no recovery after: $bad"; return 1; }
  done
}

c_net_ssh_defers() { # an SSH connection to this box defers the NetworkManager restart; a client does not
  local sess
  # every established sshd connection defers, however long it has been idle
  for sess in 'users:(("sshd",pid=321,fd=4)) lastrcv:42' \
    'users:(("sshd-session",pid=321,fd=4)) lastrcv:599999' \
    'users:(("sshd",pid=321,fd=4)) lastrcv:600000' \
    'users:(("sshd-session",pid=321,fd=4)) lastrcv:3600000' \
    'users:(("sshd-auth",pid=321,fd=4))'; do # no lastrcv: ss hides a zero, that reads as "just now"
    net_reset
    echo Starting >"$STATE/ts"
    : >"$STATE/offline"
    echo "0 0 192.0.2.5:22 198.51.100.9:51000 $sess" >"$STATE/ss"
    tick 2 || return 1
    [[ $(restarts) == 0 ]] || { echo "restarted under: $sess"; return 1; }
    # the deferral spent nothing: restart count and last restart time unchanged
    [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
    has "$(cat "$STUBLOG")" "SSH\\ connection\\ to\\ this\\ box" || return 1
    # a tailscaled restart at n=4 is allowed; NetworkManager stays deferred
    tick 6 || return 1
    [[ $(restarts NetworkManager) == 0 ]] || { echo "NM restarted under: $sess"; return 1; }
    no_power || return 1
  done
  # an outgoing client must not block repair
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:51000 198.51.100.9:22 users:(("ssh",pid=322,fd=4)) lastrcv:1' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts NetworkManager) == 1 ]] || return 1
  tick 3 || return 1
  [[ $(restarts) == 1 ]] || { echo "cooldown broken under the client"; return 1; }
  no_power
}
c_net_ssh_garbage() { # a line that is not the shape real ss prints defers
  local bad
  for bad in 'garbage' \
    'tcp ESTAB 0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321,fd=4)) lastrcv:42' \
    '0 0' \
    '0 0 192.0.2.5:22' \
    '0 0 192.0.2.5:22 198.51.100.9' \
    'x 0 192.0.2.5:22 198.51.100.9:51000 lastrcv:1'; do
    net_reset
    echo Starting >"$STATE/ts"
    : >"$STATE/offline"
    printf '%s\n' "$bad" >"$STATE/ss"
    tick 2 || return 1
    [[ $(restarts) == 0 ]] || { echo "restarted under: $bad"; return 1; }
    # the deferral spent nothing: restart count and last restart time unchanged
    [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
    has "$(cat "$STUBLOG")" "ss\\ output\\ could\\ not\\ be\\ read" || { echo "line: $bad"; return 1; }
    no_power || return 1
  done
}
c_net_ssh_bad_owners() { # a line with users:(( but no complete owner list defers
  local bad
  for bad in '0 0 192.0.2.5:22 198.51.100.9:51000 users:((' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321,fd=4),("sshd-ses' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321))' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=abc,fd=4))'; do
    net_reset
    echo Starting >"$STATE/ts"
    : >"$STATE/offline"
    printf '%s\n' "$bad" >"$STATE/ss"
    tick 2 || return 1
    [[ $(restarts) == 0 ]] || { echo "restarted under: $bad"; return 1; }
    # the deferral spent nothing: restart count and last restart time unchanged
    [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
    has "$(cat "$STUBLOG")" "ss\\ output\\ could\\ not\\ be\\ read" || { echo "line: $bad"; return 1; }
    no_power || return 1
  done
  # a complete list with only an outgoing ssh client still does not defer
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:51000 198.51.100.9:22 users:(("ssh",pid=322,fd=4)) lastrcv:1' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts NetworkManager) == 1 ]] && no_power
}

c_net_ssh_bad_fields() { # users:/lastrcv: that are not whole fields are unreadable
  local bad
  for bad in \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321,fd=4))junk lastrcv:42' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9))junk lastrcv:900000' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 lastrcv:9000000xyz' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321,fd=4)) lastrcv:9000000xyz' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 xusers:(("systemd",pid=1,fd=9)) lastrcv:900000' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9)) users:(("sshd",pid=321,fd=4)) lastrcv:900000' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9)) users:( lastrcv:900000' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 lastrcv:900000 lastrcv:5'; do
    net_reset
    echo Starting >"$STATE/ts"
    : >"$STATE/offline"
    printf '%s\n' "$bad" >"$STATE/ss"
    tick 2 || return 1
    [[ $(restarts) == 0 ]] || { echo "restarted under: $bad"; return 1; }
    # the deferral spent nothing: restart count and last restart time unchanged
    [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
    has "$(cat "$STUBLOG")" "ss\\ output\\ could\\ not\\ be\\ read" || { echo "line: $bad"; return 1; }
    no_power || return 1
  done
  # real-shaped lines, with the socket info fields ss prints around the
  # owner list, still read: an owned non-sshd line and an old unowned
  # line do not defer
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  printf '%s\n' \
    '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("httpd",pid=5,fd=2)) cubic wscale:7,0 lastrcv:900000' \
    '0 0 192.0.2.5:22 198.51.100.9:51001 timer:(keepalive,10sec,0) lastrcv:900001' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts NetworkManager) == 1 ]] || return 1
  tick 3 || return 1
  [[ $(restarts) == 1 ]] || { echo "cooldown broken"; return 1; }
  no_power
}

c_net_ssh_unreadable() { # ss failing defers; an active unowned line defers
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  : >"$STATE/ss-fails"
  tick 8 || return 1
  [[ $(restarts NetworkManager) == 0 ]] || return 1
  has "$(cat "$STUBLOG")" "ss\\ could\\ not\\ be\\ read" || return 1
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:22 198.51.100.9:51000' >"$STATE/ss" # no users:((, no lastrcv: active, owner hidden
  tick 8 || return 1
  [[ $(restarts NetworkManager) == 0 ]] || return 1
  has "$(cat "$STUBLOG")" "SSH\\ connection\\ to\\ this\\ box" || return 1
  no_power
}
c_net_ssh_no_ss() { # without ss on the box, defer too
  mkdir -p /tmp/no-ss
  ln -sf /usr/bin/* /tmp/stubs/* /tmp/no-ss/
  rm /tmp/no-ss/ss
  local PATH=/tmp/no-ss
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  tick 8 || return 1
  [[ $(restarts NetworkManager) == 0 ]] || return 1
  has "$(cat "$STUBLOG")" "ss\\ could\\ not\\ be\\ read" || return 1
  no_power
}

c_net_ssh_second_owner() { # sshd later in the owner list still counts as sshd
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9),("sshd-session",pid=3,fd=4)) lastrcv:42' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts) == 0 ]] || return 1
  # the deferral spent nothing: restart count and last restart time unchanged
  [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
  has "$(cat "$STUBLOG")" "SSH\\ connection\\ to\\ this\\ box" || return 1
  # a tailscaled restart at n=4 is allowed; NetworkManager stays deferred
  tick 6 || return 1
  [[ $(restarts NetworkManager) == 0 ]] || return 1
  no_power
}

c_net_ssh_unowned() { # an active line without an owner defers; an old one does not
  local lines
  for lines in \
    $'0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9)) lastrcv:900000\n0 0 192.0.2.5:22 198.51.100.9:51001 lastrcv:42' \
    $'0 0 192.0.2.5:22 198.51.100.9:51000 users:(("systemd",pid=1,fd=9)) lastrcv:900000\n0 0 192.0.2.5:22 198.51.100.9:51001'; do # second line: no owner, no lastrcv
    net_reset
    echo Starting >"$STATE/ts"
    : >"$STATE/offline"
    printf '%s\n' "$lines" >"$STATE/ss"
    tick 2 || return 1
    [[ $(restarts) == 0 ]] || { echo "restarted under: $lines"; return 1; }
    [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
    has "$(cat "$STUBLOG")" "SSH\\ connection\\ to\\ this\\ box" || return 1
    tick 6 || return 1
    [[ $(restarts NetworkManager) == 0 ]] || { echo "NM restarted under: $lines"; return 1; }
  done
  # an unowned line idle past the window must not hold repair back
  net_reset
  echo Starting >"$STATE/ts"
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:22 198.51.100.9:51000 lastrcv:900000' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts NetworkManager) == 1 ]] || return 1
  tick 3 || return 1
  [[ $(restarts) == 1 ]] || return 1
  no_power
}

c_net_ssh_broken_python() { # a parser crash defers: exit 1 must not read as "not in use"
  mkdir -p /tmp/no-python
  ln -sf /usr/bin/* /tmp/stubs/* /tmp/no-python/
  rm /tmp/no-python/tailscale # Tailscale absent: the restart is otherwise allowed
  rm /tmp/no-python/python3
  printf '#!/bin/sh\nexit 1\n' >/tmp/no-python/python3 # the parser crashes on any input
  chmod +x /tmp/no-python/python3
  local PATH=/tmp/no-python
  net_reset
  : >"$STATE/offline"
  echo '0 0 192.0.2.5:22 198.51.100.9:51000 users:(("sshd",pid=321,fd=4)) lastrcv:42' >"$STATE/ss"
  tick 2 || return 1
  [[ $(restarts) == 0 ]] || return 1
  [[ $(cut -d' ' -f2-3 $ST) == "0 0" ]] || { echo "budget moved: $(cat $ST)"; return 1; }
  has "$(cat "$STUBLOG")" "ss\\ output\\ could\\ not\\ be\\ read" || return 1
  tick 6 || return 1
  [[ $(restarts NetworkManager) == 0 ]] || return 1
  no_power
}

c_sysctl_sectionless() { # a [Section] line changes nothing: same result with and without it
  local r out v s
  r=$(mkroot fresh) && "$S" install --user $U --root "$r" >/dev/null || return 1
  for s in '' '[Login]\n' ' [x] \n'; do
    for v in "${s}kernel.panic=10\n" "kernel.panic=0\n${s}kernel.panic=10\n" "kernel.panic=10\n$s"; do
      printf "$v" >"$r/etc/sysctl.d/90-statio-panic.conf"
      "$S" check --root "$r" >/dev/null || { echo "value lost: $v"; return 1; }
    done
    for v in "${s}kernel.panic=0\n" "kernel.panic=10\n${s}kernel.panic=0\n"; do
      printf "$v" >"$r/etc/sysctl.d/90-statio-panic.conf"
      out=$("$S" check --json --root "$r") && { echo "false pass: $v"; return 1; }
      fails_only "$out" panic || return 1
    done
  done
}

# Looking through link -> hop -> file reads the link `hop`, which updates its
# access time. Looking at `link` itself does not.
c_nofollow_order() {
  local d=/tmp/nofollow r
  followed() { [[ $(stat -c %X $d/hop) != 86400 ]]; }
  reset() { touch -h -d @86400 $d/hop; }
  mkdir -p $d && : >$d/file && ln -s $d/file $d/hop || return 1
  reset
  [[ -e $d/hop ]]
  followed || { echo "access times are not kept here"; return 1; }
  source "$REPO/lib/name.sh"
  source "$REPO/lib/common.sh"
  source "$REPO/lib/check.sh"
  r=$(mkroot fresh)
  ROOT=$r
  unset STATIO_WATCHDOG_DEV
  ln -s $d/hop "$r/etc/planted"
  ln -sfn $d/hop "$r/dev/watchdog0"
  ln -s $d/hop "$r/etc/sysctl.d/99-x.conf"
  reset
  present /etc/planted || return 1
  ! followed || { echo "present followed the link"; return 1; }
  reset
  ! has_watchdog || return 1
  ! followed || { echo "has_watchdog followed the link"; return 1; }
  reset
  ! conf_text sysctl || return 1
  ! followed || { echo "conf_text followed the link"; return 1; }
  # the same order everywhere else
  ! grep -rnE -e '-e [^]]*(\]+ *)?(\|\||&&) *(\[+ )?(! )?-L' "$REPO/lib" "$REPO/bin"
}

scan_repo() { # a fresh synthetic repo, left as $PWD
  local g
  g=$(mktemp -d /tmp/scanrepo.XXXXXX) && git init -q "$g" && cd "$g" || return 1
  git config user.email t@users.noreply.invalid && git config user.name t
  export STATIO_PRIVATE_WORDS=/tmp/words
  echo zq-planted-word >/tmp/words
  echo hello >a && git add a && git commit -qm one
}
scan() { # expected exit code
  local rc=0
  out=$("$REPO/tools/scan-private" 2>&1) || rc=$?
  [[ $rc == "$1" ]] || { echo "scan exit $rc, wanted $1: $out"; return 1; }
  hasnot "${out,,}" zq-planted-word || return 1
  hasnot "$out" /home/
}
c_scan_positive() {
  local out
  scan_repo || return 1
  scan 0 || return 1
  echo "x ZQ-PLANTED-WORD y" >b
  scan 1 || return 1
  has "$out" "zq...(15 chars) at b:1" || return 1
  git add b && git commit -qm two && git rm -q b && git commit -qm three || return 1
  scan 1 || return 1
  has "$out" "at git-history:" || return 1
  scan_repo && : >zq-planted-word.txt || return 1
  scan 1 || return 1
  scan_repo && git commit -q --allow-empty -m "about zq-planted-word" || return 1
  scan 1 || return 1
  scan_repo && git -c user.email=zq-planted-word@users.noreply.invalid commit -q --allow-empty -m m || return 1
  scan 1 || return 1
  scan_repo && git commit -q --allow-empty -m m --author='zq-planted-word <p@users.noreply.invalid>' || return 1
  scan 1 || return 1
  scan_repo && git commit -q --allow-empty -m m --author='p <p@example.com>' || return 1
  scan 1 && has "$out" "not a no-reply"
}
c_scan_negative() {
  local out
  scan_repo || return 1
  echo "nothing to see" >b
  scan 0 && has "$out" "clean (1 private words checked)"
}
c_scan_unreadable() {
  local out
  scan_repo || return 1
  echo x >secret && chmod 000 secret
  scan 2 || return 1
  hasnot "$out" "ermission denied" || return 1 # no raw tool message with the file name
  chmod 600 secret
  STATIO_PRIVATE_WORDS=/tmp/none scan 2 || return 1
  scan_repo && echo garbage >.git/HEAD || return 1
  scan 2 || return 1
  scan_repo && rm a || return 1 # tracked but missing
  scan 2 && has "$out" "tracked file is missing" || return 1
  scan_repo && : >zq-planted-word && chmod 000 zq-planted-word || return 1
  scan 2
}
c_scan_producers() { # a failing helper is never a clean scan
  local out c bin
  for c in sort grep mktemp gitleaks; do
    scan_repo || return 1
    bin=$(mktemp -d /tmp/bin.XXXXXX)
    printf '#!/bin/sh\necho "zq-planted-word /home/x" >&2\nexit 3\n' >"$bin/$c"
    chmod +x "$bin/$c"
    PATH=$bin:$PATH scan 2 || { echo "producer: $c"; return 1; }
  done
}
c_scan_crash() { # a bug in the scanner itself is exit 2, not "private word found"
  local rc=0 out
  scan_repo || return 1
  sed 's/^bad=0$/bad=0; : "$no_such_variable"/' "$REPO/tools/scan-private" >/tmp/scan-crash || return 1
  ! cmp -s "$REPO/tools/scan-private" /tmp/scan-crash || { echo "nothing was injected"; return 1; }
  out=$(bash /tmp/scan-crash 2>&1) || rc=$?
  [[ $rc == 2 ]] && has "$out" "stopped before the end" && hasnot "$out" "no_such_variable" || { echo "exit $rc: $out"; return 1; }
}
c_scan_unborn() { # no commit yet is fine; not being able to tell is not
  local out g bin real cmd
  real=$(command -v git)
  export STATIO_PRIVATE_WORDS=/tmp/words
  echo zq-planted-word >/tmp/words
  g=$(mktemp -d /tmp/scanrepo.XXXXXX) && git init -q "$g" && cd "$g" && echo hello >a || return 1
  scan 0 || return 1
  for cmd in rev-parse rev-list; do # fails only for the history probe
    scan_repo || return 1
    bin=$(mktemp -d /tmp/bin.XXXXXX)
    cat >"$bin/git" <<EOF
#!/bin/sh
case "\$1 \$*" in
"$cmd rev-parse -q --verify HEAD" | "$cmd rev-list"*) echo "fatal: zq-planted-word" >&2; exit 128 ;;
esac
exec $real "\$@"
EOF
    chmod +x "$bin/git"
    PATH=$bin:$PATH scan 2 || { echo "git $cmd"; return 1; }
  done
}
c_scan_reads() { # an input that has become unreadable by the time it is read
  local out bin real c
  for c in sort git mktemp cat; do
    scan_repo || return 1
    bin=$(mktemp -d /tmp/bin.XXXXXX)
    real=$(command -v $c)
    case $c in # each helper works, then locks a file the scanner reads next
    sort) printf '#!/bin/sh\n%s "$@"\nchmod 000 "$(readlink /proc/$$/fd/1)"\n' "$real" ;;
    git) printf '#!/bin/sh\n%s "$@" || exit\n[ "$*" != "ls-files -z -c" ] || chmod 000 "$(readlink /proc/$$/fd/1)"\n' "$real" ;;
    mktemp) printf '#!/bin/sh\nchmod 000 /tmp/words\nexec %s "$@"\n' "$real" ;;
    cat) printf '#!/bin/sh\necho "cat: zq-planted-word: Input/output error" >&2\nexit 1\n' ;;
    esac >"$bin/$c"
    chmod +x "$bin/$c"
    PATH=$bin:$PATH scan 2 || { echo "after: $c"; return 1; }
    chmod 600 /tmp/words
    has "$out" "scan: cannot read" && hasnot "$out" "ermission denied" || { echo "after: $c"; return 1; }
  done
}

t "install+uninstall restores a box with targets masked and linger on" c_box
t "install+uninstall restores a fresh root" c_fresh
t "--root mode calls no system command" c_nothing_live
t "--dry-run writes nothing and lists changes" c_dry
t "same-path edit across two install/uninstall cycles keeps the original" c_two_cycles
t "retained backups block a new install" c_retained_backup_blocks_install
t "pre-seeded state files come back byte-identical" c_seeded_state
t "a symlinked or wrong-mode state dir is refused" c_state_dir_refused
t "symlink in the fake root: refused, sibling untouched" c_symlink_escape
t "planted leaf symlinks (lock, manifest, linger, files): install refuses" c_leaf_symlinks
t "planted leaf symlinks after install: uninstall refuses" c_leaf_symlinks_uninstall
t "symlink as linger parent: refused both ways, sibling untouched" c_linger_parent
t "check --root does not follow a planted symlink" c_check_follows_nothing
t "a planted link is tested before anything looks through it" c_nofollow_order
t "an installed file replaced by a symlink is a conflict, not followed" c_edited_to_symlink
t "a tampered manifest is refused before any change" c_tampered_manifest
t "unterminated or empty manifest is refused" c_manifest_unterminated
t "unknown or missing mask target is refused" c_manifest_mask
t "duplicate linger or panic record is refused" c_manifest_linger
t "state files that appear after install are kept" c_late_state_file
t "a file put where a stopped install meant to write its summary is kept" c_state_occupant
t "restore onto a new occupant refuses and keeps the backup" c_new_occupant
t "a missing backup keeps the manifest" c_missing_backup
t "a FIFO in place of a saved original is a conflict, not a hang" c_fifo_backup
t "a changed saved original is a conflict, file and link" c_changed_backup
t "a link target with an added newline is a conflict" c_link_target_newline
t "a file to save on another filesystem is refused, nothing changed" c_backup_across_fs_refused
t "the temporary link is never treated as a directory" c_link_force_target
t "killed at any step of install or uninstall: uninstall finishes the job" c_crash_anywhere
t "install and uninstall refuse while the lock is held" c_locked
t "renamed NAME leaves no statio path" c_renamed
t "unit sandboxing and timeouts" c_unit_text
t "CRLF, comments, missing files, wrong watchdog: right id, valid JSON" c_parsing
t "sysctl: a section line does not change the parsed result" c_sysctl_sectionless
t "bad arguments and double install are refused" c_refusals
t "polkit rule: one user, four actions, no locality condition" c_polkit
t "polkit check passes only against the exact rule" c_polkit_exact
t "polkit check compares bytes, not text" c_polkit_bytes
t "check names each failure" c_check_fails_named
t "agent memory: limits per scope, a lifted one fails, the user's own stays" c_agent_memory
t "temp: moved only from systemd's default; other setups left alone" c_temp
t "no hardware watchdog: skipped" c_no_watchdog
t "check --json: schema_version 1, ids match the doc" c_json
t "status on a box without it" c_status
t "unit prints user and system units" c_unit
t "unit refuses bad commands, home paths and newlines" c_unit_refusals
t "unit refuses an empty command and a relative home" c_unit_empty_and_relative_home
t "net repair: Tailscale Running and probes failing: zero restarts" c_net_healthy_tailscale
t "net repair: status exits non-zero with valid JSON: zero restarts" c_net_status_fails
t "net repair: garbage status: zero restarts" c_net_garbage
t "net repair: human and unknown states: zero restarts" c_net_human_states
t "net repair: tailscaled down: NetworkManager only; no answer: nothing" c_net_daemon_down
t "net repair: tailscale not installed: NetworkManager only" c_net_absent
t "net repair: known bad state restarts tailscaled, with cooldown" c_net_known_bad
t "net repair: 50 ticks, at most 6 actions, budget needs a confirmed recovery" c_net_budget
t "net repair: state cannot be saved: zero actions over 50 ticks" c_net_save_fails
t "net repair: fresh boot, network down: first restart at tick 2, at most 6" c_net_fresh_boot
t "net repair: only a known, not stuck Tailscale gives the budget back" c_net_reset_states
t "net repair: malformed state: zero actions until recovery" c_net_corrupt
t "net repair: an sshd connection defers the NM restart, an outgoing client does not" c_net_ssh_defers
t "net repair: a line that is not the shape real ss prints defers" c_net_ssh_garbage
t "net repair: an owner list that does not parse defers" c_net_ssh_bad_owners
t "net repair: users:/lastrcv: fields that are not whole defer" c_net_ssh_bad_fields
t "net repair: a failing or unreadable ss defers" c_net_ssh_unreadable
t "net repair: without ss, defer as well" c_net_ssh_no_ss
t "net repair: sshd later in the owner list still defers" c_net_ssh_second_owner
t "net repair: an active unowned line defers, an old one does not" c_net_ssh_unowned
t "net repair: a parser crash defers, exit 1 is not all-clear" c_net_ssh_broken_python
t "scan: planted word in file, name, history, message, author, committer" c_scan_positive
t "scan: clean tree exits 0" c_scan_negative
t "scan: unreadable or missing file, missing list, broken git exit 2" c_scan_unreadable
t "scan: a crash of the scanner itself exits 2" c_scan_crash
t "scan: a failing producer exits 2 and its message is not shown" c_scan_producers
t "scan: a repo without commits passes; a failing history probe exits 2" c_scan_unborn
t "scan: an input that cannot be read exits 2, no raw message" c_scan_reads
t "effective memory and swap caps follow systemd drop-in order" c_memory_dropin_precedence
t "fractional sizes work and rejected lines preserve the earlier cap" c_memory_rejected_lines
t "owner /tmp passes under --root" c_owner_tmp_offline
t "tmp.mount drop-in is owner setup" c_tmp_owner_dropin
echo "root cases: $count"
exit $fails
