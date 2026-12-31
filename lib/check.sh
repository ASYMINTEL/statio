# check / status. JSON shape: docs/check-json.md
SCHEMA_VERSION=1
CHECK_IDS="sleep-targets-masked sleep-config logind-awake power-key polkit-rule linger watchdog panic net-repair-timer tailscale-running agent-memory temp-on-disk cpu-speed last-update-boot"
IDS=() OKS=() DETAILS=()

result() { # ID 0|nonzero DETAIL
  IDS+=("$1")
  if (($2 == 0)); then OKS+=(true); else OKS+=(false); fi
  DETAILS+=("$3")
}

# Output of a command, but only if it succeeded.
probe() {
  local out
  if out=$("$@" 2>/dev/null); then echo "$out"; fi
}

# Last value of KEY in the file's own section, across a config and its drop-ins.
# sysctl files have no sections: a [Section] line there is junk, not a scope.
# ponytail: root mode reads only $ROOT/etc, not vendor drop-ins in /usr/lib.
conf_text() { # sleep|logind|system|sysctl|PREFIX.scope
  local f files
  if live && [[ $1 != sysctl && $1 != *.scope ]]; then
    systemd-analyze cat-config "systemd/$1.conf" 2>/dev/null
    return
  fi
  case $1 in
  sysctl) files=(/etc/sysctl.d/) ;;
  *.scope) files=("/etc/systemd/user/$1.d/") ;;
  *) files=("/etc/systemd/$1.conf" "/etc/systemd/$1.conf.d/") ;;
  esac
  for f in "${files[@]}"; do
    if [[ $f != */ ]]; then
      set -- "$ROOT$f"
    else
      safe "${f%/}" dir || return 1
      set -- "$ROOT$f"*.conf
    fi
    for f; do
      safe "${f#"$ROOT"}" link || return 1
      [[ -L $f || -e $f ]] || continue
      [[ $(readlink "$f") != /dev/null ]] || continue # a masked drop-in
      safe "${f#"$ROOT"}" || return 1
      echo "# $f"
      cat "$f" || return 1
      echo
    done
  done
}
conf_get() { # sleep|logind|system|sysctl|PREFIX.scope KEY
  local text section=""
  case $1 in sleep) section=Sleep ;; logind) section=Login ;; system) section=Manager ;; *.scope) section=Scope ;; esac
  text=$(conf_text "$1") || { echo unreadable; return 0; }
  awk -v k="$2" -v want="$section" '
    function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
    /^# \/.*\.conf[ \t\r]*$/ { sec = ""; next }
    { line = trim($0) }
    want != "" && line ~ /^\[.*\]$/ { sec = substr(line, 2, length(line) - 2); next }
    sec == want { i = index(line, "="); if (i && trim(substr(line, 1, i - 1)) == k) v = trim(substr(line, i + 1)) }
    END { print v }' <<<"$text"
}

conf_expect() { # ID FILE KEY=VALUE...
  local id=$1 file=$2 kv got bad=""
  shift 2
  for kv; do
    got=$(conf_get "$file" "${kv%%=*}")
    [[ $got == "${kv#*=}" ]] || bad+="${kv%%=*}=${got:-unset} "
  done
  result "$id" ${#bad} "${bad:-as expected}"
}

seconds() { # "30s", "2min", "1min 30s", "120" -> seconds; fails on anything else
  local tok total=0
  [[ -n $1 ]] || return 1
  for tok in $1; do
    [[ $tok =~ ^([0-9]+)(s|sec|min|m|h)?$ ]] || return 1
    case ${BASH_REMATCH[2]} in
    h) total=$((total + 3600 * 10#${BASH_REMATCH[1]})) ;;
    min | m) total=$((total + 60 * 10#${BASH_REMATCH[1]})) ;;
    *) total=$((total + 10#${BASH_REMATCH[1]})) ;;
    esac
  done
  echo "$total"
}

check_watchdog() {
  local run reboot
  has_watchdog || { result watchdog 0 "no hardware watchdog on this box; skipped"; return; }
  if live; then
    run=$(probe systemctl show -p RuntimeWatchdogUSec --value)
    reboot=$(probe systemctl show -p RebootWatchdogUSec --value)
  else
    run=$(conf_get system RuntimeWatchdogSec)
    reboot=$(conf_get system RebootWatchdogSec)
  fi
  if [[ $(seconds "$run") == 30 && $(seconds "$reboot") == 120 ]]; then
    result watchdog 0 "runtime 30s, reboot 2min"
  else
    result watchdog 1 "runtime=${run:-unset} reboot=${reboot:-unset} (expected 30s and 2min; reboot after install)"
  fi
}

check_polkit() { # USER
  local f=$ROOT$F_POLKIT a
  [[ -n $1 ]] || { result polkit-rule 1 "not installed"; return; }
  safe "$F_POLKIT" || { result polkit-rule 1 "$UNSAFE"; return; }
  if [[ -r $f ]]; then
    # Pass only against the exact rule install writes for this user, byte for
    # byte: a rule that names the user but was edited (fewer actions, extra
    # conditions, a stray final newline) is not ours.
    if [[ -f $f ]] && polkit_rule "$1" | cmp -s - "$f"; then
      result polkit-rule 0 "rule present"
    else
      result polkit-rule 1 "rule differs from the one $NAME installs"
    fi
  elif live && [[ $(id -un) == "$1" ]]; then
    # rules.d is closed to normal users, so ask logind what this user may do.
    for a in CanPowerOff CanReboot; do
      [[ $(probe busctl call org.freedesktop.login1 /org/freedesktop/login1 \
        org.freedesktop.login1.Manager "$a") == 's "yes"' ]] ||
        { result polkit-rule 1 "logind $a is not yes"; return; }
    done
    result polkit-rule 0 "logind allows power-off and reboot"
  else
    result polkit-rule 1 "rule missing or unreadable; run check as $1 or root"
  fi
}

backend_state() { # -> Tailscale BackendState, empty if unreadable
  local json
  json=$(timeout 10 tailscale status --json 2>/dev/null) || return 0
  python3 -I -c 'import json,sys; print(json.load(sys.stdin)["BackendState"])' <<<"$json" 2>/dev/null || true
}

check_tailscale() {
  local s i
  live || { result tailscale-running 0 "not checked under --root"; return; }
  command -v tailscale >/dev/null || { result tailscale-running 0 "tailscale not installed"; return; }
  s=$(backend_state)
  # Right after boot it may still be starting.
  if [[ ${STATIO_POSTBOOT:-} == 1 ]]; then
    for ((i = 0; i < 12; i++)); do
      [[ $s != Running ]] || break
      sleep "${STATIO_WAIT:-5}"
      s=$(backend_state)
    done
  fi
  [[ $s == Running ]] && result tailscale-running 0 Running ||
    result tailscale-running 1 "BackendState is ${s:-unreadable}"
}

is_limit() { # a MemoryMax= value that limits anything
  local n
  [[ $1 =~ ^([0-9]{1,15})(\.[0-9]+)?([KMGT%]?)$ ]] || return 1
  n=$((10#${BASH_REMATCH[1]}))
  ((n > 0)) && { [[ ${BASH_REMATCH[3]} != % ]] || ((n < 100)); }
}

# The settings first, then what the kernel enforces on every agent running now.
check_agent_memory() {
  local kind got max ram dirs d bad="" loose=0 cg=${STATIO_CGROUP_DIR:-/sys/fs/cgroup}/user.slice
  for kind in t3code tmux-spawn; do
    got=$(conf_get "$kind-.scope" MemoryMax)
    is_limit "$got" || bad+="$kind: MemoryMax=${got:-unset} "
  done
  if live && [[ -z $bad ]]; then
    ram=$(awk '$1 == "MemTotal:" { print $2 * 1024 }' /proc/meminfo)
    dirs=$(find "$cg" -type d \( -name 't3code-*.scope' -o -name 'tmux-spawn-*.scope' \) 2>/dev/null) || true
    while IFS= read -r d; do
      [[ -n $d ]] || continue
      max=$(cat "$d/memory.max" 2>/dev/null) || max=""
      [[ -d $d ]] || continue # it ended while we looked
      is_bytes "$max" && ((max < ram)) || loose=$((loose + 1))
    done <<<"$dirs"
    ((loose == 0)) || bad="$loose running without a limit; agents started before the install get one after a reboot"
  fi
  result agent-memory ${#bad} "${bad:-every T3 Code agent and tmux pane has a limit}"
}

check_temp() {
  local type="" free=""
  if ! live; then
    [[ $(tmp_setup || true) == masked ]] && result temp-on-disk 0 "tmp.mount is masked" ||
      result temp-on-disk 1 "tmp.mount is not masked"
    return
  fi
  read -r type free < <(mount_info /tmp) || true
  if [[ $type == tmpfs || $type == ramfs ]]; then
    result temp-on-disk 1 "/tmp is in RAM (reboot after install; a /tmp line in /etc/fstab is left alone)"
  elif ! is_bytes "$free"; then
    result temp-on-disk 1 "cannot read where /tmp is"
  elif ((free < TMP_MIN_GIB << 30)); then
    result temp-on-disk 1 "less than $TMP_MIN_GIB GiB free on the disk that holds /tmp"
  else
    result temp-on-disk 0 "on disk ($type), $((free >> 30)) GiB free"
  fi
}

# Is a setting holding the CPU below its full speed? Reads what the kernel uses,
# not the name of a power profile: with some drivers a profile changes nothing.
# Changes nothing itself.
check_cpu() {
  local d=${STATIO_CPU_DIR:-/sys/devices/system/cpu} c driver governor epp max top n=0 bad=""
  live || { result cpu-speed 0 "not checked under --root"; return; }
  add() { [[ "; $bad" == *"; $1; "* ]] || bad+="$1; "; }
  first() { local w=""; read -r w _ 2>/dev/null <"$1" || true; echo "$w"; } # first word, or nothing
  for c in "$d"/cpu[0-9]*/cpufreq; do
    [[ -r $c/scaling_governor ]] || continue
    n=$((n + 1))
    driver=$(first "$c/scaling_driver") governor=$(first "$c/scaling_governor")
    epp=$(first "$c/energy_performance_preference")
    # These two drivers scale by themselves under "powersave"; elsewhere it
    # pins the lowest speed.
    [[ $governor != powersave || $driver == intel_pstate || $driver == amd-pstate-epp ]] ||
      add "governor is powersave"
    [[ $epp != power ]] || add "energy preference is power"
    # acpi-cpufreq lists its steps, and its top step sits below the turbo speed
    # in cpuinfo_max_freq although the CPU does reach turbo.
    max=$(first "$c/scaling_max_freq")
    top=$(tr -s ' ' '\n' 2>/dev/null <"$c/scaling_available_frequencies" | sort -n | tail -1) || true
    [[ -n $top ]] || top=$(first "$c/cpuinfo_max_freq")
    if ! is_bytes "$max" || ! is_bytes "$top"; then add "speed limit cannot be read"
    elif ((max < top)); then add "speed is limited to $((max / 1000)) of $((top / 1000)) MHz"
    fi
  done
  [[ $(first "$d/cpufreq/boost") != 0 && $(first "$d/intel_pstate/no_turbo") != 1 ]] || add "turbo is off"
  max=$(first "$d/intel_pstate/max_perf_pct")
  [[ -z $max || $max == 100 ]] || add "intel_pstate is limited to $max%"
  if [[ -n $bad ]]; then result cpu-speed 1 "${bad%; }"
  elif ((n == 0)); then result cpu-speed 0 "the system does not control CPU speed here; skipped"
  else result cpu-speed 0 "not held back ($driver, $governor)"
  fi
}

# One field of the public summary: `user`, or a field of the last run (empty if
# there was no run). Fails if the summary is missing or not what we write.
summary_get() { # KEY
  safe "$SUMMARY" || return 1
  python3 -I - "$ROOT$SUMMARY" "$1" 2>/dev/null <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
assert type(d["schema_version"]) is int and d["schema_version"] == 1
run = d["run"]
assert type(d["user"]) is str and (run is None or type(run) is dict)
v = d["user"] if sys.argv[2] == "user" else "" if run is None else run[sys.argv[2]]
assert type(v) is str and (run is None or run["status"])
print(v)
PY
}

installed_user() {
  local u
  u=$(summary_get user) || return 0
  if valid_user "$u"; then echo "$u"; fi
}

# With a run id and the boot id at arming, the result must also belong to that
# run and to a later boot.
json_verdict() { # FILE [RUN-ID ARMED-BOOT] -> pass | fail | stale | invalid
  local v
  v=$(python3 -I - "$1" "$#" "${2:-}" "${3:-}" $CHECK_IDS 2>/dev/null <<'PY'
import json, re, sys
path, argc, run, armed, *ids = sys.argv[1:]
try:
    with open(path) as f:
        d = json.load(f)
    c = d["checks"]
    assert type(d["schema_version"]) is int and d["schema_version"] == 1
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", d["checked_at"])
    assert sorted(x["id"] for x in c) == sorted(ids)
    assert all(type(x["ok"]) is bool and type(x["detail"]) is str for x in c)
    assert type(d["ok"]) is bool and d["ok"] == all(x["ok"] for x in c)
    word = "pass" if d["ok"] else "fail"
    if argc != "1":
        assert re.fullmatch("[0-9a-f-]{36}", d["boot_id"])
        if not run or d["run_id"] != run or not armed or d["boot_id"] == armed:
            word = "stale"
except Exception:
    word = "invalid"
print(word)
PY
  ) || true
  echo "${v:-invalid}"
}

check_last_update() {
  local why="" status help
  if [[ ${STATIO_POSTBOOT:-} == 1 ]]; then # the post-boot check must not judge itself
    result last-update-boot 0 "this is the post-boot check"
    return
  fi
  status=$(summary_get status) || { result last-update-boot 1 "the status summary is missing or unreadable"; return; }
  case $status in
  "") result last-update-boot 0 "no update on record"; return ;;
  started) why="an update is running or was interrupted (if none is running: $NAME status --resolve)" ;;
  resolved) why="the last update was interrupted; run a new update" ;;
  failed) why="the last update failed" ;;
  held) why="the last update was not followed by an automatic reboot and check" ;;
  armed)
    if [[ $(summary_get boot) == invalid ]]; then
      why="the post-boot check after the last update did not produce a valid result; reboot to run it again"
    else
      why="the post-boot check after the last update has not completed (reboot pending, or it failed to run)"
    fi
    ;;
  checked)
    if ! safe "$RESULT"; then
      why=$UNSAFE
    else
      case $(json_verdict "$ROOT$RESULT" "$(summary_get id)" "$(summary_get armed_boot)") in
      pass) result last-update-boot 0 "the last update passed its post-boot check"; return ;;
      fail) why="the post-boot check after the last update failed" ;;
      stale) why="the saved post-boot result does not belong to the last update" ;;
      *) why="the saved post-boot result cannot be read" ;;
      esac
    fi
    ;;
  *) why="the status summary is not valid" ;;
  esac
  help=$(summary_get rollback) || help=""
  result last-update-boot 1 "$why${help:+$'\n'$help}"
}

run_checks() {
  local user t bad state
  IDS=() OKS=() DETAILS=()
  user=$(installed_user)

  bad=""
  for t in $TARGETS; do masked "$t.target" || bad+="$t.target "; done
  result sleep-targets-masked ${#bad} "${bad:+not masked: $bad}"
  conf_expect sleep-config sleep AllowSuspend=no AllowHibernation=no \
    AllowSuspendThenHibernate=no AllowHybridSleep=no
  conf_expect logind-awake logind HandleLidSwitch=ignore HandleLidSwitchExternalPower=ignore \
    HandleLidSwitchDocked=ignore HandleSuspendKey=ignore HandleHibernateKey=ignore IdleAction=ignore
  conf_expect power-key logind HandlePowerKey=poweroff
  check_polkit "$user"

  if [[ -z $user ]]; then
    result linger 1 "not installed"
  else
    if live; then
      state=$(probe loginctl show-user "$user" -p Linger --value)
    elif safe "$LINGER/$user" && [[ -f $ROOT$LINGER/$user ]]; then
      state=yes
    else
      state=no
    fi
    [[ $state == yes ]] && result linger 0 "on" || result linger 1 "off"
  fi

  check_watchdog

  if live; then
    state=$(probe sysctl -n kernel.panic)
  else
    state=$(conf_get sysctl kernel.panic)
  fi
  [[ $state == 10 ]] && result panic 0 "kernel.panic=10" || result panic 1 "kernel.panic=${state:-unset}"

  t=$NAME-net-repair.timer
  if live; then
    [[ $(probe systemctl is-enabled "$t") == enabled && $(probe systemctl is-active "$t") == active ]]
  else
    safe "$L_TIMER" link && safe "$F_TIMER" && [[ $(readlink "$ROOT$L_TIMER") == "$F_TIMER" && -f $ROOT$F_TIMER ]]
  fi && result net-repair-timer 0 "enabled" || result net-repair-timer 1 "timer not enabled and active"

  check_tailscale
  check_agent_memory
  check_temp
  check_cpu
  check_last_update
}

json_str() {
  local s=${1//\\/\\\\} i c u
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  for ((i = 1; i < 32; i++)); do
    printf -v c "\\$(printf '%03o' "$i")"
    [[ $s == *"$c"* ]] || continue
    printf -v u '\\u%04x' "$i"
    s=${s//"$c"/"$u"}
  done
  printf '"%s"' "$s"
}

all_ok() { [[ " ${OKS[*]} " != *" false "* ]]; }

print_json() {
  local i ok=true sep=","
  all_ok || ok=false
  printf '{\n "schema_version": %d,\n "ok": %s,\n "checked_at": "%s",\n "checks": [\n' \
    "$SCHEMA_VERSION" "$ok" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for i in "${!IDS[@]}"; do
    ((i == ${#IDS[@]} - 1)) && sep=""
    printf '  {"id": "%s", "ok": %s, "detail": %s}%s\n' \
      "${IDS[i]}" "${OKS[i]}" "$(json_str "${DETAILS[i]}")" "$sep"
  done
  printf ' ]\n}\n'
}

print_text() {
  local i
  for i in "${!IDS[@]}"; do
    if [[ ${OKS[i]} == true ]]; then
      echo "ok    ${IDS[i]}"
    else
      echo "FAIL  ${IDS[i]}: ${DETAILS[i]}"
    fi
  done
}

cmd_check() {
  local json=0
  while (($#)); do
    case $1 in
    --json) json=1; shift ;;
    --root) set_root "${2:?--root needs a directory}"; shift 2 ;;
    *) die "check: unknown argument: $1" ;;
    esac
  done
  run_checks
  if ((json)); then print_json; else print_text; fi
  all_ok
}

cmd_status() {
  local user status
  case $#:${1:-} in
  0:) ;;
  1:--resolve)
    if is_root; then exec "$LIBDIR/lib/state" resolve; else exec sudo "$LIBDIR/lib/state" resolve; fi
    ;;
  *) die "usage: $NAME status [--resolve]" ;;
  esac
  user=$(installed_user)
  if [[ -z $user && ! -e $LIBDIR ]]; then
    echo "$NAME (working name): not installed"
    return 0
  fi
  echo "$NAME (working name): installed for ${user:-an unreadable user}"
  if status=$(summary_get status) && [[ -n $status ]]; then
    echo "last update: from $(summary_get version), $status, rollback snapshot $(summary_get snapshot)"
  elif [[ -n $user ]]; then
    echo "last update: none run through $NAME"
  fi
  run_checks
  print_text
}
