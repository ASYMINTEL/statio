# tiny harness + PATH stubs
REPO=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")
S=$REPO/bin/statio
fails=0 count=0
export STUBLOG=/tmp/calls STATE=/tmp/state
mkdir -p /tmp/stubs "$STATE"
: >"$STUBLOG"

cp "$REPO/tests/stub" /tmp/stubs/.stub
for c in systemctl loginctl sysctl nmcli omarchy omarchy-version omarchy-boot-backend omarchy-boot-partitions omarchy-boot-sync \
  bootctl snapper sudo reboot poweroff shutdown halt ping curl ip ss tailscale logger tmux systemd-analyze systemd-run findmnt busctl id getent; do
  ln -s .stub "/tmp/stubs/$c"
done
export PATH=/tmp/stubs:/usr/bin:/bin

# A case fails on the first `|| return 1`, or on any command a stub did not expect.
t() { test_case "$@"; }
test_case() { # NAME FUNCTION
  rm -f "${STATE:?}/unexpected"
  count=$((count + 1))
  if ("$2") >/tmp/case.log 2>&1 && [[ ! -e $STATE/unexpected ]]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    sed 's/^/      /' /tmp/case.log
    sed 's/^/      unexpected call: /' "$STATE/unexpected" 2>/dev/null
    fails=1
  fi
}
has() { grep -qF -e "$2" <<<"$1" || { echo "missing: $2"; echo "in: $1"; return 1; }; }
hasnot() { ! grep -qF -e "$2" <<<"$1" || { echo "unexpected: $2"; return 1; }; }
tree() { # hash of names, types, modes, link targets and contents
  (cd "$1" && find . -printf '%p %y %m %l\n' | sort && find . -type f -print0 | sort -z | xargs -0r sha256sum) | sha256sum
}
# The lock file is never unlinked, so it and its directory outlive uninstall.
# Everything else must match.
tree_kept_lock() {
  local c
  c=$(mktemp -d /tmp/cmp.XXXXXX)
  cp -a "$1/." "$c/"
  chmod "$(stat -c %a "$1")" "$c"
  [[ $2 == had-lock ]] || rm "${c:?}/var/lib/statio/lock" || return 1
  [[ $2 == had-lock || $2 == had-dir ]] || rmdir "$c/var/lib/statio" || return 1
  tree "$c"
}
# check --json must be valid and fail exactly this id
fails_only() { # JSON ID
  python3 -I -c 'import json,sys
d=json.load(sys.stdin)
bad=[c["id"] for c in d["checks"] if not c["ok"]]
assert bad==[sys.argv[1]] and d["ok"] is False and d["schema_version"]==1, bad' "$2" <<<"$1"
}
