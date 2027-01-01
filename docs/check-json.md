# `check --json` shape, schema version 1

`statio check --json` prints this object. `last-boot-check.json`,
written under `/var/lib/statio-status/` by the post-boot unit, has the same shape and
version, plus `run_id` (string, the update it belongs to) and `boot_id` (string, the
boot it ran on). Both must fit the last update. Saved results may lack only
`agent-memory`, `temp-on-disk` and `cpu-speed`. Duplicate and unknown IDs are rejected.

`agent-memory`, `temp-on-disk` and `cpu-speed` still affect the JSON `ok` field and
the exit status of `statio check`. The post-boot unit saves the full result, then
decides the update verdict using the other checks. A saved result can have
`"ok": false` even when the update passed its post-boot check.

| field | type | meaning |
|---|---|---|
| `schema_version` | integer | `1` |
| `ok` | boolean | true when every check passed |
| `checked_at` | string | UTC time, `YYYY-MM-DDTHH:MM:SSZ` |
| `checks` | array | one object per check id below, all always present |
| `checks[].id` | string | stable check id |
| `checks[].ok` | boolean | result |
| `checks[].detail` | string | human text, may contain newlines; do not parse it |

## Check ids

| id | passes when |
|---|---|
| `sleep-targets-masked` | the five sleep and hibernate targets are masked |
| `sleep-config` | all four `Allow*` sleep settings are `no` |
| `logind-awake` | lid, suspend and hibernate keys and idle action are ignored |
| `power-key` | the power key powers off |
| `polkit-rule` | the installed user may power off and reboot; a readable rule file is checked for its text only (byte for byte against the one install writes) — another polkit rule could still override it |
| `linger` | linger is on for the installed user |
| `watchdog` | runtime watchdog is 30s and reboot watchdog 2min, or there is no hardware watchdog |
| `panic` | `kernel.panic` is 10 |
| `net-repair-timer` | the network repair timer is enabled (live: and active) |
| `tailscale-running` | Tailscale's BackendState is `Running`, or Tailscale is not installed; not checked under `--root` |
| `agent-memory` | the installed user’s matching scope drop-ins set memory and swap caps below RAM, and any matching scopes inspected live have both caps; ACP cgroups inside `t3code.service` are counted in the detail |
| `temp-on-disk` | `/tmp` is not in RAM and its disk has at least 5 GiB free; under `--root`, `tmp.mount` is masked; an owner setup recorded at install passes in both modes |
| `cpu-speed` | no setting holds the CPU below its full speed, or the system does not control CPU speed; not checked under `--root` |
| `last-update-boot` | no update is on record, or the last one passed its post-boot check on a later boot |

## Exit status

`0` every check passed; `1` at least one failed (the JSON is still complete) or the
command was given bad arguments (no JSON).

## Changes

Removing or renaming a field or id, or changing what one means, is a breaking
change and bumps `schema_version`. Adding an id is not. `agent-memory`, `temp-on-disk` and
`cpu-speed` were added in this way, so do not count on a fixed number of checks.
