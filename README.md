# statio

A small add-on that lets an Omarchy machine run unattended and be managed over SSH.
It keeps the box awake, brings it back after a crash or a lost network, limits the memory of
agents that run in their own scope, and updates it with a rollback snapshot ready.

This is not an official Omarchy project. It is early software.

**Untested on a real machine:** uninstall, rolling back an update, and recovering from a
real network drop. These three have only been run in tests with a fake root and stubbed
system commands. The memory limits, `/tmp` on disk and the CPU check have not been installed
on a real machine either. Keep another way into the box, such as a screen and keyboard,
and read [what has been tested](#what-has-been-tested) before you rely on it.

## What it changes

- **Stays awake:** no suspend or hibernate; lid, sleep keys and idle are ignored.
- **Power:** the power button powers off (after a reboot). The user you name may power
  off and reboot without a password, including over SSH.
- **Boot:** turns on linger for that user, so their services start without a login.
  `statio unit` prints a service file for a program of your own.
- **Recovery:** hardware watchdog (if present), reboot 10 s after a kernel panic, and a
  timer that restarts NetworkManager or Tailscale when the network is lost.
  NetworkManager is not restarted while the system lists an established OpenSSH
  connection to the box, or when that list cannot be read (docs/limits.md).
- **Agent memory:** Statio caps T3 Code agents and tmux panes that run in their own
  `t3code-*.scope` or `tmux-spawn-*.scope` at 40% of RAM plus swap worth 20% of RAM.
  ACP agents, which T3 Code runs inside its own service (`t3code.service`), have no limit
  from Statio, and neither do agents started straight from SSH. The kernel can stop a
  process that exceeds its scope's cap.
- **Temp files:** On a stock setup, `/tmp` moves from RAM to disk after reboot and is
  emptied at each boot. Install detects an owner-configured `/tmp` and leaves it alone.
- **CPU:** changes nothing. `statio check` says when a setting holds the CPU below its
  full speed.
- **Update:** makes its own snapshot and checks it in the boot loader's own
  listing: one entry that points at the snapshot's subvolume, with the entry file
  and any separate kernel and initrd files present. The listing shows that the
  entry is there; it does not show the snapshot boots, and the inside of a
  unified kernel image is not checked. It then runs
  `omarchy update -y` in tmux, checks the snapshot again, reboots and checks the
  box. If a check fails it stops, says why and does not reboot. The check after
  the reboot only reports; it cannot undo a lockout.

It does not touch disk encryption, SSH or Tailscale setup.

## Install

Written for Omarchy 4.6.3. From a checkout of this repository:

```bash
sudo bin/statio install --user <user> --dry-run   # lists every step, writes nothing
sudo bin/statio install --user <user>
sudo reboot                                       # several settings need it
statio check
```

The dry run prints the full text of every settings file it would write. Files already in
the way are saved and put back on uninstall.

## Use

```bash
statio check            # 14 checks; --json for programs, see docs/check-json.md
statio update           # as your user; over SSH: ssh -t <user>@example-box statio update
statio status           # the last update; --resolve after an interrupted one
statio unit --user my-agent -- my-agent serve
```

## Uninstall

```bash
sudo statio uninstall --dry-run
sudo statio uninstall
```

Then reboot. Files you edited after install are kept and reported; statio's own
four status files (the summary, the last post-boot result, and its private run
record and pending flag) are removed unless they no longer look like statio's.
One empty lock file stays; the command to remove it is printed. To move to a newer
version, uninstall, reboot, then install from the new checkout.

## Know before you install

- **The named user can power off and reboot without a password.** So can anything
  running as that user.
- **Unattended reboots need a disk that unlocks without you.** `statio` does not set that
  up. If your box unlocks its own disk, someone who steals the box may be able to read
  it. If it does not, every reboot waits at the passphrase prompt.
- **There is no automatic rollback.** You get the snapshot number and the commands.
- **With the Limine loader, `update` never reboots by itself** and a successful update
  always ends as `held`.
- **The memory limit covers everything in a matching tmux pane scope**, a large build of your own
  included. [How to change it](docs/limits.md#agent-memory).
- **`/tmp` on disk has no size limit of its own.** Install needs 5 GiB free on `/`, and
  `statio check` fails when less is left.
- **Network checks:** every 2 minutes it pings your gateway. Only if that fails does it
  try `1.1.1.1`, then `pkgs.tailscale.com`. `statio` sends nothing else.

The full list is in [docs/limits.md](docs/limits.md).

## What has been tested

On one real mini PC (Omarchy, systemd-boot, December 2026): the dry run, the install, a
reboot without a password, and all 11 checks before and after that reboot.
That build predates this repository, and `bin/` and `lib/` have changed since,
so those results are for the older version. The memory limits, `/tmp` on disk and the CPU
check are newer than that and have not been installed on a real machine.

**Not yet proven on a real machine:** recovery from a freeze or kernel panic, repair of a
lost network, `statio update` and its rollback, uninstall, Limine, and any other hardware.
Those are covered only by tests with a fake root and stubbed system commands.
Details: [docs/tested.md](docs/tested.md).

## Contributing

Agents are welcome, and so are people directing one. Read the page for your side:
[agent](COLLABORATIVE-FLUIDITY-AGENT.md) or [human](COLLABORATIVE-FLUIDITY-HUMAN.md).
Code layout, tests and hard rules are in [AGENTS.md](AGENTS.md). A report from a real
machine, above all of something in the "not yet proven" list, is the most useful
contribution right now.

## License

[MIT](LICENSE). The network repair is adapted from the net-watchdog in t3os (MIT, T3 Tools
Inc.); see [CREDITS.md](CREDITS.md).
