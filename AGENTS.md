# Agent guide

## Layout
- `bin/statio` entry point; `lib/name.sh` holds the name
- `lib/{common,install,check,update,unit}.sh` one per concern
- `lib/state.sh` the private record of the last update; `lib/state` its root helper
- `lib/net-repair`, `lib/postboot` run by systemd units
- `docs/check-json.md` the JSON contract; `docs/tested.md` what is proven and where;
  `docs/limits.md` known limits
- `tests/run.sh` the whole suite; `tools/scan-private` the pre-push scan

## Test
`tests/run.sh` (needs `bwrap`, takes a few minutes). Then `tools/scan-private`.
Run `tools/install-hooks` once per clone.

## Threat model
In scope, must fail closed: crashes at any point, failing or garbled commands, files
that existed before install or were edited after it, two runs at once, losing the
Tailscale path, a reboot without a verified rollback, links planted in a `--root` tree.
Out of scope: someone who is already root.

## Hard rules
- Never run install, uninstall or update against the machine you develop on. Tests
  use a fake root inside `bwrap` with stubbed system commands.
- No network fetches or package installs while developing.
- No personal names, hostnames, addresses, keys or real home paths in files or
  commit messages. Write `<user>`, `example-box`, `/home/<user>`.
- Commit with a no-reply email address.
- A breaking change to the check JSON bumps `schema_version`.
- A change under `bin/` or `lib/` makes the real-machine results in `docs/tested.md` old.
  Say so there until someone has run the new code on a real box.
- Two failed attempts at the same step: stop and report.
