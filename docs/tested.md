# What has been tested, and where

## On a real machine

One mini PC with Omarchy and systemd-boot, December 2026.

| what | result |
|---|---|
| `install --dry-run` | listed the steps and wrote nothing |
| `install` | completed |
| reboot as the named user, no password | worked; the box was back in about 20 s |
| `statio check` before and after that reboot | 11 of 11 both times |

That was a private build made before this repository was published. `bin/` and `lib/`
have changed since (reviewed fixes), so those results are for the older version, not
for the code in this tree. The private-data scan, the test runner
and the documents changed too.

The memory limits, `/tmp` on disk and the CPU check came later and have not been installed
on a real machine. On a development machine a real systemd 261 loaded the limit files:
both scope names got the limit, a neighbouring scope did not, and the updater's own scope
had none. With a small test limit, a process that went over it was stopped while the shell
that started it went on. `systemd-tmpfiles` emptied a throwaway `/tmp` with `--boot` and
left it alone without. Those experiments predate the current drop-in check and
runtime mask changes. The current revision has sandbox coverage for those changes.
The drop-in check was also compared with a nested systemd 261 on 1200 random sets of limit
files. It never passed a set that systemd left without a limit. The two disagreed on 61
sets, all with a broken or unreadable link: the check fails on such a link, systemd skips
it. Some hand-written values outside those sets can still pass wrongly
([limits](limits.md#agent-memory)).

Reported by the owner of that machine, not a recorded test: the power button powers it
off. It also starts by itself when power returns; that is a firmware setting, not something
`statio` does.

## Only with a fake root and stubbed commands

`tests/run.sh` covers these, with every service action (start, restart)
simulated by stubbed commands, but nobody has seen them work on a real box:

- the watchdog or the panic setting bringing a frozen box back (the tests check
  the settings, not a real freeze)
- repairing a real network loss
- `statio update`, its reboot, its post-boot check, and rolling back (the tests
  check the state records, the printed rollback guidance, and the boot loader's
  listing of the entry and its separate kernel and initrd files — not the inside
  of a unified kernel image, and not a real rollback boot)
- `uninstall`
- Limine
- any other hardware or Omarchy version

If you try one of these, please report what you ran, what you saw, and the output of
`statio check --json`.
