# Limits

The short list is in the [README](../README.md#know-before-you-install).

## Update

- No automatic rollback.
- Automatic reboot needs systemd-boot. With Limine a snapshot cannot be booted from the
  terminal, so every update that succeeds ends as `held` and the `last-update-boot`
  check keeps failing. Restore is interactive (`omarchy snapshot restore`) or done from
  the boot menu at the console.
- The snapshot check does not boot anything. It only proves what the boot loader's own
  listing (`bootctl list`) shows: exactly one entry for the snapshot, pointing at the
  snapshot's subvolume, with the entry, kernel and initrd files present and not empty.
  One gap stays: a UKI profile that lost the initrd inside its image is still listed,
  so that breakage is not detected (statio does not parse PE files).
- If the snapshot's boot entry id changed during the update, the update is held even
  when the snapshot itself checks out fine.
- It asks for the sudo password up to three times: before the snapshot, inside Omarchy's
  updater (it uses its own terminal), and before the reboot. The last one can wait a long
  time for you. A terminal is required: `ssh -t <user>@example-box statio update`.
- Programs the updater starts directly inherit the update lock; a program it starts
  through `sudo` does not. If one of the first kind keeps running, `statio` says another
  run "is running" until that program exits or the box reboots.
  `statio status --resolve` says the same while the lock is held; once it is free, use it
  if the update was interrupted.
- The check that runs after the reboot only reports what it finds. It cannot
  undo a lockout or roll anything back.
- With systemd-boot, the options that unlock the disk must be the same, in the same
  order, in the running system and in the snapshot's boot entry. If you changed them
  since the last boot, even only their order, `update` stops or is held; reboot by hand
  first. If your boot tool always writes them differently from what is running, a reboot
  does not help and `update` cannot be used until the two match.

## Network repair

- NetworkManager is restarted only when Tailscale is not Running and, in
  addition, tailscaled is down, Tailscale is not installed, or Tailscale is
  stuck (`NoState` or `Starting`). So with tailscaled down, NetworkManager may
  be restarted even when Tailscale's state cannot be read. tailscaled itself
  is restarted only when it is up and the state is stuck. Only the
  NetworkManager restart checks for SSH connections; the tailscaled restart
  does not look at them, so an SSH session that reaches the box over Tailscale
  can drop when tailscaled is restarted while Tailscale is stuck.
- NetworkManager is never restarted while an OpenSSH connection to this box
  shows as established in `ss`: any connection owned by an sshd process defers
  the restart for as long as the kernel keeps it, even one idle for hours. A
  dead session holds repair back until the kernel drops it: about 2 hours
  11 minutes with default kernel and sshd settings. A connection whose owner
  cannot be read defers only while it is active (it heard from its peer within
  the last 10 minutes), so a kernel mount such as NFS does not block repair
  forever. Other SSH servers (dropbear) are not recognised, and a connection
  made between the check and the restart is not seen. If `ss` is missing,
  failing or unreadable, the restart is skipped too. A deferral only logs and
  does not count against the budget below. A running Tailscale does not prove
  that SSH works, so the guard looks at real connections, not at Tailscale.
- At most one restart per 10 minutes and 6 per outage. An outage ends at the first good
  check: a probe gets an answer and Tailscale is known not to be stuck (running, not
  installed, or off or waiting for you to log in). Any answer counts, so an HTTP error
  page also proves the network works. A flapping network can therefore see more than
  6 restarts in a day, still at most one per 10 minutes. A spent budget clears on that
  first good check, or on a reboot.
- It restarts services. It cannot fix a router, a cable or a wrong Wi-Fi password.

## Agent memory

- The limit applies to `t3code-*.scope` and `tmux-spawn-*.scope` for every user.
  It covers T3 Code agents launched in their own matching scope and tmux panes
  launched in a matching scope by a server that can reach the user manager.
  ACP agents, which T3 Code runs inside its own service (`t3code.service`), have no
  limit from Statio. The check counts their `t3-acp-*` cgroups but does not fail.
  tmux jobs from `run-shell`, `pipe-pane` and `if-shell` run outside the pane scopes.
- Programs started straight from SSH or a desktop terminal, containers, and services
  of your own are outside these scope limits. `statio unit` can print a limited service.
- At the cap the kernel can stop a process in the scope, including the agent or a
  build it started. Statio sets `OOMPolicy=continue`, which overrides T3 Code's
  `OOMPolicy=stop` and leaves the rest of the scope running.
- The limit is for each matching scope. Several large agents together can still fill the
  RAM; then systemd-oomd, or the kernel, has to step in.
- It stops accidents, not attacks: a program running as you can lift its own limit.
- Files in `/tmp` count toward the agent that wrote them while `/tmp` is in RAM.
- A user manager reload can apply a limit to already running scopes. On Arch, a
  package update that ships user units can trigger that reload during the update.
  Over-limit scopes can lose a process at that point. Before a reload, a new scope
  may get the limit, depending on which unit files the manager has loaded.
- To change the limit, add a later drop-in such as
  `/etc/systemd/user/tmux-spawn-.scope.d/95-mine.conf` with `[Scope]` and
  `MemoryMax=60%`. Reload the user manager or reboot. The check reads the installed
  user's manager search path and verifies both caps against MemTotal. Under
  `--root` it uses systemd's default search paths with the target user's home and
  runtime UID from the target passwd file when available. The check fails if it
  cannot read the effective drop-ins or the live caps. On a live system it follows a
  drop-in that is a link and reads the file it points to; under `--root` it refuses
  the link and fails. A link to `/dev/null` counts as an empty file in both cases.
  Edits to Statio's own file produce a CONFLICT on uninstall.
- The check can wrongly pass when a drop-in of yours sets a cap to `infinity` and the
  file, or a later one, is written in a way systemd rejects but the check accepts.
  Known cases: a share with a leading zero (`099%`), a non-breaking space around a
  value, a file that starts with a byte order mark, and a line over 1 MiB.
- `statio update` moves out of the pane's scope before it does anything, so the updater
  has no limit. If it cannot move, it stops and nothing is updated.

## Temp files

- `/tmp` moves at the next reboot. What is in it at that moment is lost, as at any reboot
  before. `/var/tmp` is not touched.
- At every boot `/tmp` is emptied, and the system still removes files older than 10 days
  once a day. Anything stored on the disk under `/tmp` before the move goes too.
- A program can now fill the disk through `/tmp`; in RAM it stopped at half the RAM.
  Install refuses with less than 5 GiB free on `/`; after that only `statio check` warns.
- With `/tmp` on the root filesystem, a snapshot also holds what was in `/tmp` when it was
  made, and keeps that disk space until the snapshot is deleted.
- Install decides whether to manage `/tmp` once. It leaves a pre-existing `/tmp`
  fstab entry, owner unit or `tmp.mount.d` drop-in alone. It also leaves an existing
  permanent mask alone. A recorded owner setup passes `temp-on-disk`. A setup
  added after Statio began managing `/tmp` does not remove Statio's boot cleanup.
- Live uninstall keeps a managed on-disk `/tmp` visible until the reboot using a
  runtime mask. Install refuses while `tmp.mount` is masked at runtime. After
  reboot, systemd can mount its RAM `/tmp` again. Files on the disk are then hidden
  and still take space. To see them, run
  `sudo mount --bind / /mnt && ls -A /mnt/tmp`, then `sudo umount /mnt`.

## CPU speed

- The check reads the governor, the energy preference, the speed limit and the turbo
  switch, including the requested speed for the userspace governor. It measures
  settings exposed by the kernel. On drivers that cannot distinguish a disabled
  turbo switch from missing hardware support, a CPU without turbo can still be
  reported as having turbo off.
- A power-saving profile on a laptop running from its battery fails the check too.

## Install and uninstall

- `--root DIR` runs `install`, `check` or `uninstall` against another tree
  instead of the live system. The tree must be one nobody else is changing
  while the command runs.
- `install --dry-run` needs root on a live system; without it the list could miss files
  that would be backed up.
- Uninstall keeps any file you edited after install, keeps its manifest and saved
  originals, and exits non-zero until you resolve it. Statio's own four status
  files are removed as long as they still have the form statio writes; a file in
  their place that does not is kept and reported as a CONFLICT, and `update` does not
  replace it either. An edit is noticed by content: changing only a
  file's mode or owner is not.
- Install refuses to start when one of its unit names (the network repair service
  and timer, the post-boot service) or `/run/statio` is already taken, whether the
  file is there or systemd answers for the name. On a live system it also refuses
  when `/usr/local`, its `bin` or `lib`, `/usr/local/lib/statio`, or the `bin` or
  `lib` in that exists and is not owned by the installer or is writable by group or
  others: the root services execute what is in there. Access lists (ACLs) are not
  read. A refusal can leave `/var/lib/statio` with its lock file.
- Install refuses to start when a file it must save sits on another filesystem
  than `/var/lib/statio` (or its nearest existing parent, before install creates
  it). Saved originals move by rename; filesystems are compared by device number,
  so a bind mount of another filesystem and a different Btrfs subvolume are refused
  too; the kernel renames across neither. A bind mount of the same filesystem has the
  same number and is noticed only when the rename fails: install then stops partway,
  the original stays where it was, and uninstall undoes the rest.
- Saving and restoring originals needs GNU coreutils 9.5 or later (`mv --no-copy`).
- Uninstall stops no service or timer. It removes the unit files and reloads systemd;
  after that the timer does not fire again and is gone at the next boot. A repair
  that is running at that moment finishes first (90 seconds at most).
- `/run/statio` is made by the network repair service itself (`RuntimeDirectory=`),
  not by install. Uninstall leaves it alone, because it cannot tell its own counter
  from a file someone else put there. The next boot clears it; until then a new
  install refuses.
- The `polkit-rule` check compares a readable rule file with the one install writes,
  byte for byte; another polkit rule could still override it. When the file is not
  readable, the check asks logind what the installed user may do instead.
- If linger was off before install, uninstall turns it off, also when you have come to
  want it since then. Turn it on again with `loginctl enable-linger <user>`.
- A killed install can leave temporary files such as `.statio.XXXXXX` alongside
  managed paths. Uninstall leaves these files and their nonempty directories in place.
  The runtime tmp.mount mask and `/run/statio` last until reboot. The empty lock
  file and its directory stay so that two runs cannot lock different files.
  To remove the lock by hand:
  `sudo rm /var/lib/statio/lock && sudo rmdir /var/lib/statio`.
- There is no in-place upgrade: uninstall, reboot, then install the new version.

## Working on the code

- `tools/scan-private` needs git 2.43 or later to scan a repository that has no commits
  yet. With an older git it reports "could not scan" there; other repositories are fine.
- `tools/scan-private` needs a private word list at `~/.config/statio-private/words.txt`,
  one word per line, or a path in `STATIO_PRIVATE_WORDS`. Without `gitleaks` it says that
  the secret scan was skipped.
