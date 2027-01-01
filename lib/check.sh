# check / status. JSON shape: docs/check-json.md
SCHEMA_VERSION=1
POSTBOOT_ADVISORY="agent-memory temp-on-disk cpu-speed"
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
conf_text() { # sleep|logind|system|sysctl
  local f files
  if live && [[ $1 != sysctl ]]; then
    systemd-analyze cat-config "systemd/$1.conf" 2>/dev/null
    return
  fi
  case $1 in
  sysctl) files=(/etc/sysctl.d/) ;;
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
conf_get() { # sleep|logind|system|sysctl KEY
  local text section=""
  case $1 in sleep) section=Sleep ;; logind) section=Login ;; system) section=Manager ;; esac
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

# Ask the installed user's running manager for its actual lookup path. Offline,
# use systemd's default search order for the home and UID in the target tree.
agent_settings() {
  python3 -I - "$ROOT" "$1" "$2" <<'PYCODE'
import json, os, pwd, re, stat, subprocess, sys
from fractions import Fraction
from pathlib import Path

root, user, ram = sys.argv[1:]
ram = int(ram)
keys = ("MemoryMax", "MemorySwapMax")
scope = re.compile(r"(?:t3code|tmux-spawn)-[A-Za-z0-9:_.\\-]*[.]scope")

def directory(path):
    # Under --root, never traverse a link out of the target tree.
    p = Path(root + path)
    if root:
        for part in (*reversed(p.parents), p):
            if part.is_symlink():
                raise ValueError(f"symlink in {path}")
    return p

def entries(path):
    try:
        return list(path.iterdir())
    except FileNotFoundError:
        if path.is_symlink():
            raise
        return []

def unit_paths():
    if not user:
        raise ValueError("installed user is unknown")
    if not root:
        command = ["busctl", "--user", "--json=short"]
        # A system post-boot service has no user bus in its environment.
        if pwd.getpwuid(os.geteuid()).pw_name != user:
            command += [f"--machine={user}@.host"]
        raw = subprocess.check_output(command + [
            "get-property", "org.freedesktop.systemd1", "/org/freedesktop/systemd1",
            "org.freedesktop.systemd1.Manager", "UnitPath"], stderr=subprocess.DEVNULL, timeout=20)
        paths = json.loads(raw)["data"]
        if os.geteuid() == 0:
            owner = pwd.getpwnam(user)
            os.initgroups(user, owner.pw_gid)
            os.setgid(owner.pw_gid)
            os.setuid(owner.pw_uid)
    else:
        passwd = directory("/etc/passwd")
        home, uid = f"/home/{user}", ""
        if passwd.exists():
            if not stat.S_ISREG(passwd.stat().st_mode):
                raise ValueError("invalid target passwd file")
            for line in passwd.read_text().splitlines():
                fields = line.split(":")
                if fields[0] == user:
                    uid, home = fields[2], fields[5]
                    if not uid.isascii() or not uid.isdecimal():
                        raise ValueError("invalid target UID")
                    break
        env = {"PATH": os.environ["PATH"], "HOME": home, "LC_ALL": "C"}
        if uid:
            env["XDG_RUNTIME_DIR"] = f"/run/user/{uid}"
        paths = subprocess.check_output(["systemd-analyze", "--user", "unit-paths"],
                                        env=env, text=True).splitlines()
    if not paths or any(not p.startswith("/") or ".." in Path(p).parts for p in paths):
        raise ValueError("invalid user unit search path")
    return paths

def limit(key, value):
    if value in ("", "infinity"):
        return ram
    if re.fullmatch(r"[+]?[0-9]+(?:(?:[.][0-9]{1,2})?%|(?:[.][0-9])?‰|‱)", value):
        share = Fraction(value[:-1]) / {"%": 100, "‰": 1000, "‱": 10000}[value[-1]]
        if share > 1:
            return None
        n = int(ram * share)
    else:
        # parse_size() accepts descending binary units and a fractional part.
        # A number without a unit ranks below B.
        rest, n, previous = value, 0, 7
        while rest:
            match = re.match(r"[+]?(\d+(?:[.]\d*)?)\s*([BKMGTPE]?)", rest, re.ASCII)
            if not match:
                return None
            number, unit = match.groups()
            rank = "BKMGTPE".index(unit) if unit else -1
            if rank >= previous:
                return None
            previous = rank
            n += int(Fraction(number.rstrip(".")) * 1024 ** max(rank, 0))
            rest = rest[match.end():].lstrip()
    if n >= 2**64 - 1 or (n == 0 and key == "MemoryMax"):
        return None
    return n

def assignments(path):
    if path.is_symlink():
        if os.readlink(path) == "/dev/null":
            return
        if root: # it could lead out of the target tree
            raise ValueError(f"unreadable drop-in link: {path.name}")
    if not stat.S_ISREG(path.stat().st_mode):
        raise ValueError(f"not a regular drop-in: {path.name}")
    section = pending = ""
    with path.open(encoding="utf-8", errors="surrogateescape") as f:
        for line in f:
            line = line.strip()
            if line.startswith(("#", ";")):
                continue
            if line.endswith("\\"):
                pending += line[:-1] + " "
                continue
            line, pending = pending + line, ""
            if line.startswith("["):
                if not line.endswith("]"):
                    return # systemd stops reading the file here
                section = line[1:-1]
            elif section == "Scope":
                key, separator, value = line.partition("=")
                if separator and key.strip() in keys:
                    yield key.strip(), value.strip()

try:
    # Include one representative for each branch of the name hierarchy plus
    # the two generic families. A more specific drop-in can change either cap.
    names = {"t3code-.scope", "tmux-spawn-.scope"}
    found = {} # (directory, name) -> {basename: path}
    paths = unit_paths()
    for path in paths:
        for entry in entries(directory(path)):
            name = entry.name.removesuffix(".d")
            if entry.name == name or not (name in ("scope", "tmux-.scope") or scope.fullmatch(name)):
                continue
            if scope.fullmatch(name):
                names.add(name)
            files = found.setdefault((path, name), {})
            for conf in entries(directory(path.rstrip("/") + "/" + entry.name)):
                if conf.name.endswith(".conf"):
                    files.setdefault(conf.name, conf)

    for name in sorted(names):
        stem = name.removesuffix(".scope")
        hierarchy = [name] + [stem[:i+1] + ".scope" for i in reversed(range(len(stem)-1))
                              if stem[i] == "-"]
        # For one basename the earlier directory wins, then the longer name.
        # The type-wide scope.d ranks below all of them.
        files = {}
        for key in [(p, level) for p in paths for level in hierarchy] + [(p, "scope") for p in paths]:
            for basename, conf in found.get(key, {}).items():
                files.setdefault(basename, conf)
        values = {key: (ram, "unset") for key in keys}
        for basename in sorted(files, key=os.fsencode):
            for key, value in assignments(files[basename]):
                n = limit(key, value)
                if n is not None:
                    values[key] = n, value or "infinity"
        for key, (n, value) in values.items():
            if n >= ram:
                sys.exit(f"{name}: {key}={value} does not cap usage below RAM")
except Exception as exc:
    sys.exit(f"cannot read user scope drop-ins: {exc}")
PYCODE
}

check_agent_memory() {
  local user=$1 max swap ram dirs d bad="" detail count=0 loose=0 acp=0
  local cg=${STATIO_CGROUP_DIR:-/sys/fs/cgroup}/user.slice
  ram=$(awk '$1 == "MemTotal:" { printf "%.0f\n", $2 * 1024 }' /proc/meminfo)
  if ! is_bytes "$ram" || ((ram == 0)); then
    result agent-memory 1 "cannot read MemTotal"
    return
  fi
  detail=$(agent_settings "$user" "$ram" 2>&1) || bad=${detail:-the limit check did not finish}
  if live && [[ -d $cg ]]; then
    for _ in 1 2 3; do # find fails when a scope ends while it looks
      dirs=$(find "$cg" -type d \( -name 't3code-*.scope' -o -name 'tmux-spawn-*.scope' \
        -o -path '*/t3code.service/t3-acp-*' -name 't3-acp-*' \) 2>/dev/null) && break
    done || bad+="; cannot read all running cgroups"
    while IFS= read -r d; do
      [[ -n $d ]] || continue
      if [[ ${d##*/} == t3-acp-* ]]; then
        acp=$((acp + 1))
        continue
      fi
      max=$(cat "$d/memory.max" 2>/dev/null) || max=""
      swap=$(cat "$d/memory.swap.max" 2>/dev/null) || swap=""
      [[ -d $d ]] || continue # it ended while we looked
      count=$((count + 1))
      if ! is_bytes "$max" || ! is_bytes "$swap" || ((10#$max == 0 || 10#$max >= ram || 10#$swap >= ram)); then
        loose=$((loose + 1))
      fi
    done <<<"$dirs"
  fi
  ((loose == 0)) || bad+="; $loose running without a limit or with unreadable limits"
  detail="configured memory and swap caps verified"
  if live; then
    detail+="; $count running scopes checked; $acp running t3-acp-* cgroups not covered"
  fi
  if [[ -n $bad ]]; then
    result agent-memory 1 "${bad#; }${detail#configured memory and swap caps verified}"
  else
    result agent-memory 0 "$detail"
  fi
}

check_temp() {
  local type="" free=""
  if [[ $(summary_get tmp_setup || true) == own ]]; then
    result temp-on-disk 0 "set up by the owner; not managed"
    return
  fi
  if ! live; then
    [[ $(tmp_setup || true) == masked ]] && result temp-on-disk 0 "tmp.mount is masked" ||
      result temp-on-disk 1 "tmp.mount is not masked"
    return
  fi
  read -r type free < <(mount_info /tmp) || true
  if [[ $type == tmpfs || $type == ramfs ]]; then
    result temp-on-disk 1 "/tmp is in RAM (reboot after install)"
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
  local d=${STATIO_CPU_DIR:-/sys/devices/system/cpu} c driver governor epp max top steps turbo=unknown turbo_pct n=0 bad=""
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
    [[ $epp != power && $epp != 255 ]] || add "energy preference is power"
    # acpi-cpufreq lists its steps, and its top step sits below the turbo speed
    # in cpuinfo_max_freq although the CPU does reach turbo.
    max=$(first "$c/scaling_max_freq")
    [[ $governor != userspace ]] || max=$(first "$c/scaling_setspeed")
    top=$(first "$c/cpuinfo_max_freq")
    steps=$(tr -s ' ' '\n' 2>/dev/null <"$c/scaling_available_frequencies" | sort -n | tail -1) || true
    if [[ $driver == acpi-cpufreq ]] && is_bytes "$steps" && is_bytes "$top"; then
      ((top <= steps)) || turbo=yes
      [[ $turbo != unknown ]] || turbo=no
      top=$steps
    fi
    if ! is_bytes "$max" || ! is_bytes "$top"; then add "speed limit cannot be read"
    elif ((max < top)); then add "speed is limited to $((max / 1000)) of $((top / 1000)) MHz"
    fi
  done
  turbo_pct=$(first "$d/intel_pstate/turbo_pct")
  if [[ $(first "$d/intel_pstate/no_turbo") == 1 && $turbo_pct != 0 ]] ||
    [[ $(first "$d/cpufreq/boost") == 0 && $turbo != no ]]; then
    add "turbo is off"
  fi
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
key = sys.argv[2]
v = d.get(key, "") if key in ("user", "tmp_setup") else "" if run is None else run[key]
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
json_verdict() { # FILE [RUN-ID ARMED-BOOT] -> CHECK-EXIT:BOOT-VERDICT or BOOT-VERDICT
  local v
  v=$(python3 -I - "$1" "$#" "${2:-}" "${3:-}" "$POSTBOOT_ADVISORY" $CHECK_IDS 2>/dev/null <<'PY'
import json, re, sys
path, argc, run, armed, advisory, *ids = sys.argv[1:]
try:
    with open(path) as f:
        d = json.load(f)
    c = d["checks"]
    assert type(d["schema_version"]) is int and d["schema_version"] == 1
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", d["checked_at"])
    assert type(c) is list
    seen = {x["id"] for x in c}
    assert seen and len(seen) == len(c) and seen <= set(ids)
    assert seen >= set(ids) - (set(advisory.split()) if argc != "1" else set())
    assert all(type(x["ok"]) is bool and type(x["detail"]) is str for x in c)
    assert type(d["ok"]) is bool and d["ok"] == all(x["ok"] for x in c)
    boot_ok = all(x["ok"] for x in c if x["id"] not in advisory.split())
    word = "pass" if boot_ok else "fail"
    if argc == "1":
        word = f'{0 if d["ok"] else 1}:{word}'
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
  check_agent_memory "$user"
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
      case ${IDS[i]} in
      agent-memory | temp-on-disk) echo "ok    ${IDS[i]}: ${DETAILS[i]}" ;;
      *) echo "ok    ${IDS[i]}" ;;
      esac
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
