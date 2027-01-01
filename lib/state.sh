# The record of the last update run. Private and authoritative: $RUN (key=value
# lines; `rollback` may repeat) and $PENDING. Public copy: $SUMMARY. Everything
# here runs as root with the lock held by this process or by the running update.
#
# status: started -> failed | held | armed -> checked;  started -> resolved

run_get() { [[ ! -f $RUN ]] || sed -n "s/^$1=//p" "$RUN"; } # KEY

owned() { grep -qxF "state"$'\t'"$1" "$MANIFEST"; }

our_state() { # PATH: absent, or a file we wrote; anything else is never replaced or removed
  ! present "$1" || { owned "$1" && state_format "$1"; } ||
    die "$1 exists but $NAME did not write it; move it away first"
}

write_state() { # PATH MODE CONTENT: ownership is recorded just before the first write
  our_state "$1"
  if ! owned "$1"; then
    atomic_write "$MANIFEST" 600 "$(cat "$MANIFEST")"$'\n'"state"$'\t'"$1" || die "cannot update $MANIFEST"
  fi
  atomic_write "$@" || die "cannot write $1"
}

set_run() { # KEY=VALUE...
  local content kv
  content=$(cat "$RUN") || die "cannot read $RUN"
  for kv; do content=$(sed "/^${kv%%=*}=/d" <<<"$content")$'\n'"$kv"; done
  write_state "$RUN" 600 "$content"
}

summary_json() { # USER TMP-SETUP [RECORD]: the record defaults to the one in $RUN
  local k sep='{' record=${3:-}
  if (($# < 3)) && [[ -z $ROOT && -f $RUN ]]; then record=$(cat "$RUN") || return 1; fi
  printf '{"schema_version": 1, "user": %s, "tmp_setup": %s, "run": ' "$(json_str "$1")" "$(json_str "$2")"
  if [[ -n $record ]]; then
    for k in id version loader snapshot status armed_boot boot rollback; do
      printf '%s"%s": %s' "$sep" "$k" "$(json_str "$(sed -n "s/^$k=//p" <<<"$record")")"
      sep=', '
    done
    printf '}}'
  else
    printf 'null}'
  fi
}

publish() { # [RECORD]
  local user tmp json
  user=$(awk -F'\t' '$1 == "linger" { print $2 }' "$MANIFEST")
  valid_user "$user" || die "cannot read the installed user from $MANIFEST"
  tmp=$(awk -F'\t' '$1 == "tmp" { print $2 }' "$MANIFEST")
  json=$(summary_json "$user" "$tmp" "$@") || die "cannot read $RUN"
  write_state "$SUMMARY" 644 "$json"
}

state_ready() {
  safe_state_dir "$VAR" 700
  safe_state_dir "$PUB" 755
  safe_path "$MANIFEST"
  [[ -f $MANIFEST ]] || die "not installed; run '$NAME install' first"
}

state_idle() { # refuse a new update while the last one is unresolved
  case $(run_get status) in
  failed | held | checked | resolved) ;;
  started) die "the last update was interrupted; run '$NAME status --resolve' first" ;;
  "") [[ ! -e $RUN ]] || die "$RUN has no status; nothing was updated" ;;
  armed) die "the last update's post-boot check is unresolved (see '$NAME status'); rebooting runs it" ;;
  *) die "the last update has an unknown status (see '$NAME status')" ;;
  esac
  [[ ! -e $PENDING ]] || die "a post-boot check flag is left over; run '$NAME status --resolve' first"
}

state_start() { # record on stdin
  local content
  content=$(cat)
  ! grep -qvE '^(id|version|loader|snapshot|rollback)=' <<<"$content" || die "bad run record"
  content+=$'\n'status=started
  # Public copy first: a stop between the two writes must not leave the previous
  # run's result on show. `status --resolve` publishes the old record again.
  publish "$content"
  write_state "$RUN" 600 "$content"
}

this_run() { # ID
  [[ -n $1 && $(run_get id) == "$1" && $(run_get status) == started ]] || die "the run record is not for this update"
}

state_finish() { # failed|held ID
  [[ $1 == failed || $1 == held ]] || die "bad status"
  this_run "$2"
  set_run "status=$1"
  publish
}

state_arm() { # ID: flag and record first, then drop the older result
  local boot
  this_run "$1"
  boot=$(boot_id) || die "cannot read the boot id"
  our_state "$RESULT"
  write_state "$PENDING" 600 "$1"
  set_run status=armed "armed_boot=$boot"
  publish
  rm -f "$RESULT"
}

state_resolve() {
  local status
  status=$(run_get status)
  case $status in
  started)
    set_run status=resolved
    publish
    echo "The last update was interrupted. It is now marked resolved, so a new update may start."
    ;;
  armed)
    echo "The post-boot check has not completed. Reboot to run it. If the box has"
    echo "already rebooted since the update: sudo systemctl start $NAME-postboot.service"
    ;;
  failed | held | checked | resolved)
    publish
    echo "Nothing to resolve (last update: $status)."
    ;;
  *)
    present "$RUN" || publish # stopped before the first record was written
    echo "Nothing to resolve (last update: ${status:-none})."
    ;;
  esac
  run_get rollback
  [[ $status != armed ]] || return 1
  # a flag left by a stop while arming or while finishing the check
  our_state "$PENDING"
  rm -f "$PENDING"
}
