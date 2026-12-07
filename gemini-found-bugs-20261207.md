# Test Suite Review Findings (2026-12-07)

Review pass over `scripts/test-*.sh`, `scripts/run-tests.sh`, and `scripts/lib.sh`.
Offline checks run: `bash -n scripts/*.sh` (exit 0) and `scripts/selftest-reporting.sh` (`selftest-reporting: ok (9 events)`); no live VM cluster tests were run.

---

## 1. False passes & broken assertions

- **Wrong PID migrated (migrates its own SSH shell) — `scripts/test-eessi-osu-shm.sh:207`**
  - `TARGET_PID=$(run_on "$NODE1" "pgrep -f osu_latency 2>/dev/null | tail -1" || true)`
  - Because `ssh` spawns `bash -c "pgrep -f osu_latency ..."` *after* `osu_latency` has already started, that transient `bash -c` shell matches `-f osu_latency` and has the highest PID, so `tail -1` picks it. `do_migrate` then writes `migrate <dead-pid> <node2>` to `/proc/mattx/admin`, while both `osu_latency` ranks stay on `$NODE1`, finish the round locally with `rc=0`, and `osu-shm-3` passes without migrating anything.
  - Fix: use `pgrep -x osu_latency | tail -1` (polling briefly if between rounds), verify `kill -0 "$TARGET_PID"`, and verify migration actually occurred.

- **Return & liveness checks match the unmigrated Manager / frozen Deputy:**
  - `scripts/test-threads.sh:80,93`: `pgrep -x threadtest` on `$NODE1` always matches `$MGR` (which never leaves `$NODE1`) and any frozen Deputy `$PID` (`STAT=T`), so `threads-3` and `threads-5` pass even if recall fails or the worker is stuck in `T`. Check `/proc/mattx/remote` on `$NODE1` (gone), `$NODE2` (gone), and `ps -o stat= -p "$PID"` on `$NODE1` (present and not `T*`/`Z*`).
  - `scripts/run-tests.sh:240,352,362,371`: `ps aux | grep -q "[m]igtest"` on `$NODE1` in Test 1 return and Test 3 pingpong has the same bug (matches `$MGR`/`$STRESS_MGR` and frozen Deputies), and line 352 on `$NODE2` does not check `STAT != T/Z`. Also Test 2 cleanup (`scripts/run-tests.sh:329`) only sends `SIGTERM` on `$NODE1`, leaving migrated `servertestpoll` processes behind on `$NODE2`.

- **Tests that never verify migration actually landed (a silent no-op `migrate` passes):**
  - `scripts/test-mpi.sh:314-354,413-437`: `do_migrate` (`raw`) always exits 0, and Tests 3 & 4 only poll `/tmp/mpitest.log` / `/tmp/mpi_rc` on `$NODE1`. If `mpitest-client` never left `$NODE1`, both Test 3 and Test 4 pass.
  - `scripts/test-epoll-threads.sh:78-96`: `epoll-2` and `epoll-3` only check that `$LOG` on `$NODE1` grows by 10 events, never checking whether `epoll_threads` is actually running on `$NODE2` (forward) or returned to `$NODE1` (recall).
  - `scripts/test-colibri.sh:114-121`: Recall only runs `colibri-client.py 1` against the gateway on `$NODE1`, which still returns identical answers via the proxy if recall silently failed and the engine stayed on `$NODE2`.
  - `scripts/test-dsm.sh:182-332`: Tests 2 & 3 only call `show_both_nodes` after `dsmtest` has already finished and exited; neither asserts the worker ever ran on `$NODE2`.
  - `scripts/test-mpichess.sh:160-179`: `MOVED` counts `mattx_migrate ... && ...` (always succeeds under `raw`) and `where` is informational only; Test 3 never asserts any `mpichess-client` actually ran on `$NODE2`. Also `[ "${NS:-0}" -ge "${N:-1}" ]` at lines 136, 174, 200 evaluates `0 -ge 0` as true if `spawned()` returns `0`.
  - `scripts/test-dsm-atomic.sh:105-108`: `ON2` (workers reporting `node=$NODE2`) is computed on line 107 and never checked; if no worker migrated (`MIGRATE=1`), `GOT == EXP` still passes on `$NODE1` alone. Additionally, if both `GOT` and `EXP` are empty, `[ "$GOT" = "$EXP" ]` evaluates `[ "" = "" ]` as true.

- **Missing exit-status check at EOF — `scripts/test-mpi.sh:449-450`**
  - Ends with `echo "=============================="` (exit 0) instead of `[ "$FAIL" -eq 0 ]`, so `test-mpi.sh` exits 0 even when `mpi-3` or `mpi-4` fails.

- **Cross-line grep false pass — `scripts/test-dsm-mesi3.sh:142-153`**
  - Checks `echo "$new" | grep -q "Executed READ: '$msg'"` and `echo "$new" | grep "Executed READ:" | grep -q "PID $r1 |"` across the whole `$new` slice rather than on the same line. If one reader saw `$msg` and the other saw stale data, both pass.

- **Pipe `pread64` check accepts any errno — `scripts/test-fileoffset.sh:142,149`**
  - Line 149 checks `! grep -q NOERR`, so `EFAULT`/`EIO`/`EINVAL` pass instead of requiring `ESPIPE`. Also `PID` on line 142 is not checked for empty before `do_migrate`. (And lines 91-123, like `test-manyfds.sh:97-106` and `test-preadspeed.sh:92-105`, continue printing post-migration `[PASS]` lines even when `HOSTED=0` already failed.)

- **Fresh dmesg cursor masks `$NODE1` oops — `scripts/test-stale-link.sh:117`**
  - `check_no_oops "$NODE1" "$(dmesg_cursor "$NODE1")"` captures `$NODE1`'s uptime *after* `$NODE2` fails to come back instead of before the restart on line 90, so it can never catch an oops on `$NODE1` in that branch.

---

## 2. `grep -c ... || echo 0` double-output bugs (`"0\n0"`)

`grep -c` prints `0` and exits `1` on zero matches, so `|| echo 0` appends a second `0`, producing `"0\n0"` and breaking numeric `[ ... ]` comparisons with `integer expression expected`:

- **Critical — turns a 0-progress stall into a `[PASS]`:**
  - `scripts/test-eessi-pytorch.sh:334,352,387,391`
  - `scripts/test-eessi-bioconductor.sh:280,296,329,333`
  - `scripts/test-eessi-tensorflow.sh:310,327,361,365`
  - `scripts/test-eessi-nextflow.sh:272,288,322,326`
  - When both before/after counts are `"0\n0"`, `[ "$AFTER" -le "$BEFORE" ]` errors out (falsy) and falls through to the `elif [[ -n "$STAT2" ... ]]` branch that prints `[PASS]`.
- **Breaks comparisons:**
  - `scripts/test-eessi-openfoam.sh:281,297,326,330`
  - `scripts/test-eessi-quantumespresso.sh:353,355,369,398,402`
  - `scripts/test-dsm-image.sh:133,134`
  - `scripts/test-mpichess.sh:111` (`scores()`)
- **Missing `|| true` under `set -euo pipefail` — `scripts/test-dsm.sh:197`**
  - `$(echo "$PRE_SEQ" | grep -c .)` without `|| true` aborts the entire script immediately if `PRE_SEQ` is empty.

---

## 3. Self-matching `pkill -f` / `pgrep -f` bugs

Without the `[x]` bracket trick (or `-x`), `pkill -f` / `pgrep -f` matches the remote `bash -c "..."` shell itself:

- `scripts/test-unload-active.sh:66`: `pkill -9 -f 'epoll_threads|servertestpoll|ioloop|nc -w1'` kills its own `bash -c` shell *before* `; pkill -9 -f 'ul-client'` runs, so `ul-client` is never killed between scenarios or on exit.
- `scripts/test-dsm-mesi3.sh:68,83,174-176`: `pkill -9 -f dsmstresstest-debug` kills its own SSH shell; on lines 68 & 83 (no outer `|| true`) `set -e` aborts the script before `Results:` is printed.
- `scripts/test-colibri.sh:42,80,110`: `sudo pkill -9 -f -- '/colibri/c/qwen36'` kills its own `sudo`/`bash -c` shell; `pgrep -f '/colibri/c/qwen36'` can return its own `bash -c` PID.
- `scripts/test-eessi-espresso.sh:255`: fallback `pgrep -f espresso_migtest` matches its own `bash -c` shell.
- `scripts/test-epoll-threads.sh:45`: `pgrep -f mattx_recv` in `diag()` matches its own `bash -c` shell.

---

## 4. Other harness & reliability bugs

- **Host vs. target check — `scripts/test-preadspeed.sh:52`:** runs `command -v python3` locally on the CI host instead of `run_on "$NODE1" "command -v python3"`.
- **Single-sample `process_stat()` flakiness — `scripts/lib.sh:295-298` and 9 EESSI scripts:**
  - `scripts/test-eessi-pytorch.sh:133-142` and `scripts/test-eessi-pytorch-mp.sh:138-147` sample `ps` 8 times over 2s because Surrogates briefly enter `STAT=T` during wormhole RPCs (~1/3 of samples).
  - `scripts/lib.sh:295-298` and `openfoam`, `espresso`, `gromacs`, `gromacs-chain`, `gromacs-relay`, `quantumespresso`, `bioconductor`, `nextflow`, and `tensorflow` still use the single-sample `process_stat()`.
- **Cascading `(fallback)` check & `STAT` regex — `scripts/test-pipestorm.sh:92,112-116`:**
  - `DMESG_CURSOR_1`/`2` are never reset per `MODE`, so a single `(fallback)` line in an early mode fails all subsequent modes.
  - Line 92 matches `STAT` with `^[A-Za-z]* *pipestorm$`, missing flags like `+`, `<`, `N`, `L` (unlike `awk '$2=="pipestorm"'` on line 96).
- **Test 4 cleanup skips `$NODE2` — `scripts/test-mpi.sh:396,438`:** only kills `mpitest` on `$NODE1`, leaving any Test 3 Surrogate on `$NODE2` until `EXIT` trap runs.
- **Missing startup `kill -0` / progress check — `scripts/test-eessi-espresso.sh:257`, `scripts/test-eessi-pytorch.sh:328`:** neither verifies the target PID is still alive before calling `do_migrate`; `espresso` also does not verify `^step ` log progress.
- **Wrong `home` recall target on refusal branch — `scripts/test-eessi-gromacs-chain.sh:288`:** sends `home` with `$SURROGATE_PID_N2` on `$NODE2` instead of `$GMX_PID` on `$NODE1`.
- **Invalid `$DISTRO` hits unbound `$NODE1`:** `test-dsm-atomic.sh`, `test-dsm-image.sh`, `test-dsm-rw.sh`, `test-shmdt.sh`, `test-pipestorm.sh`, `test-fileoffset.sh`, `test-manyfds.sh`, and `test-preadspeed.sh` lack a `*)` error arm in `case "$DISTRO"` before `auto_report_wrap` calls `print_version_banner`.
