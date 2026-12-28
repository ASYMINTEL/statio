#!/bin/bash
# Runs every case inside bwrap: host read-only, /tmp and /run private. The repo is
# bound last, so a checkout under /tmp works too.
# The second sandbox also hides /etc, /var/lib and /usr/local so the live code
# paths can run against throwaway directories with stubbed system commands.
set -u
repo=$(dirname "$(dirname "$(readlink -f "$0")")")
box() {
  env -u WAYLAND_DISPLAY -u DISPLAY -u XDG_SESSION_TYPE -u TMUX -u SUDO_USER \
    bwrap --ro-bind / / --tmpfs /tmp --tmpfs /run --dev /dev --proc /proc --bind "$repo" "$repo" \
    --unshare-all --die-with-parent --setenv TMPDIR /tmp "$@"
}
rc=0
box bash "$repo/tests/root-cases.sh" || rc=1
box --tmpfs /etc --tmpfs /var/lib --tmpfs /usr/local bash "$repo/tests/live-cases.sh" || rc=1
((rc == 0)) && echo "ALL PASS" || echo "FAILURES"
exit $rc
