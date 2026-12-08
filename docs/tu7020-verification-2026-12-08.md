# TU7020 second-operator verification — 2026-12-08

Independent confirmation of the coverage-matrix row
`UN58TU7020GXZD`, `T-KTSU2UABC-2743.0` (issue #7) by a second operator. Same
route — Remote PC/CIFS one-shot. No USB/kernel exploit, UEP left enabled, no
root-login change. Evidence below is verbatim from the device, sanitized: no
addresses, no DUID/serial, offset withheld per row convention.

## What was verified

- **Carrier**: the same 776-byte `/etc/profile.d/bash_prompt_custom.sh`, vendor
  sha `effe97f8…25e33c`. Offset derived read-only from the live partition via a
  chunked `dd | grep` pipe scan — direct `grep -abo` on the block device
  aborts (SIGABRT) on this build. One occurrence of the carrier marker in the
  scanned extent.
- **One-shot run**: stages S0–S8 completed; S4 logged `block written and
  verified` after the hash-gated same-size write; S8 logged `OK; enable armed`.
  The window hash matched before the write; backups were re-read and verified.
- **Cold-boot persistence**: after a real power cycle (a developer-mode
  off/on cycle reboots this set), `boot-marker` recorded `uid=0` at
  `uptime=1` — twice, the known `tizen-system-env.service` double `ExecStart`.
  The agent self-healed at boot and the pidfile guard held a single instance.
- **Root on demand**: an agent job returned `uid=0(root) gid=0(root)` with
  `rc=0`, published through the framed `cmd/out` channel.
- **Not exercised**: rollback, OTA, and any debloat state on this build. One
  cold boot verified here; the row's first report covers many.

## Findings specific to this build (sdbd 2.2.31, plugin 3.8.0_TV_REL)

- `intershell_support:disabled` and `rootonoff_support:disabled`: there is no
  interactive shell and `sdb root on` is rejected permanently. `Permission
  denied` from `root on` is the normal state of this sdbd, not a degraded
  session — worth knowing before troubleshooting a "broken" sdb.
- `filesync_support:pushpull` in practice: `push` works into
  `/home/owner/share/tmp/sdk_tools`; `pull` is path-restricted (effectively
  push-only from a host client).
- The `0 appinstall tpk` package-name injection executes on this build too.
  Timing oracle: an injected `sleep 5` completed in ~10.1 s against a 155 ms
  control; the ~2× factor suggests the handler invokes the name twice.
  Execution context: `uid=901(sdk)`, SMACK `System`, `CapEff=0` — consistent
  with issue #7's account of the route.
- **`/dev/tcp` callbacks fail in the injection context.** The working
  exfiltration chain is: `sdb push` a script to the staging dir → injection
  `mv` to `/tmp` → `` cat${IFS}/tmp/script|bash `` → `/usr/bin/curl` POST to a
  host sink. Scripts must run through explicit `bash`, and the injected ARG
  stays under 150 bytes with `${IFS}` for spaces.
- Setup's S6 can log `agent did not start` on a pidfile race while the agent
  is in fact up (its own log proves it, and the boot self-heal is the designed
  recovery). Do not re-trigger the one-shot on that message alone.

## Evidence excerpts

Carrier re-read at sdk level after the cold boot (patched, equals the run's
`patch.bin`):

```
6f20fe91…  /etc/profile.d/bash_prompt_custom.sh
```

Boot marker, cold boot after the patch (clock unset at early boot):

```
1970-01-01T00:00:00Z uptime=1 uid=0 label=_ account-absent
```

Agent job frame (root on demand):

```
<<<TIZ0WN <job> start uptime=… uid=0
uid=0(root) gid=0(root) context="_"
…
<<<TIZ0WN <job> end rc=0
```