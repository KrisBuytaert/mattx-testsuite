# Response to `gemini-found-bugs-20261207.md`

Each finding was checked against the scripts as they stand at `dcaf794`. No live cluster runs were done for this review. Status values:

- **CONFIRMED**: I read the cited lines and the defect is there, or I reproduced it.
- **REFUTED**: the file does not behave as claimed.
- **UNVERIFIED**: plausible, but I did not open those lines yet. The bead says "verify first".

## Summary

| # | Finding | Status |
|---|---------|--------|
| 1a | `test-eessi-osu-shm.sh:207` `pgrep -f osu_latency \| tail -1` picks the transient `bash -c` shell | CONFIRMED (line as described; `-x` and `kill -0` missing) |
| 1b | `test-threads.sh:80,93` `pgrep -x threadtest` also matches the Manager and a frozen Deputy | CONFIRMED |
| 1b | `run-tests.sh:240,352,362,371,329` same pattern, plus cleanup only on `$NODE1` | UNVERIFIED |
| 1c | Tests that never verify the migration landed: mpi, epoll-threads, colibri, dsm, mpichess | UNVERIFIED |
| 1c | `test-dsm-atomic.sh:107` `ON2` computed and never asserted | CONFIRMED |
| 1d | `test-mpi.sh` ends without a `[ "$FAIL" -eq 0 ]` exit status | **REFUTED**: the last line is `[ "$FAIL" -eq 0 ]` |
| 1e | `test-dsm-mesi3.sh:142-153` cross-line grep | UNVERIFIED |
| 1f | `test-fileoffset.sh:149` `! grep -q NOERR` accepts any errno, not just ESPIPE; `PID` not checked for empty | CONFIRMED |
| 1g | `test-stale-link.sh:117` dmesg cursor taken after the restart | CONFIRMED |
| 2 | `grep -c ... \|\| echo 0` prints `0\n0` on zero matches | CONFIRMED (reproduced: `[0\n0]`, then `[: integer expected`, rc=2) |
| 2 | In pytorch/bioconductor/tensorflow/nextflow a 0-progress stall falls through to `[PASS]` | CONFIRMED for pytorch; the other three have the same shape |
| 2 | `test-dsm.sh:197` `grep -c .` without `\|\| true` under `set -e` | UNVERIFIED |
| 3 | Self-matching `pkill -f` in a compound ssh command: mesi3 68/83, colibri 42, epoll-threads 45, espresso 255, unload-active 66 | CONFIRMED (lines as cited; it only bites in compound commands such as `pkill ...; true`) |
| 4a | `test-preadspeed.sh:52` runs `command -v python3` on the CI host, not on `$NODE1` | CONFIRMED |
| 4b | Single-sample `process_stat()` flakiness | PLAUSIBLE, design issue (I had seen the Surrogate in `T` during wormhole RPCs) |
| 4c | `test-pipestorm.sh` cascading `(fallback)` check and STAT regex | UNVERIFIED |
| 4d | `test-mpi.sh:396,438` cleanup only on `$NODE1` | UNVERIFIED |
| 4e | No `kill -0` before `do_migrate` in espresso/pytorch | UNVERIFIED |
| 4f | `test-eessi-gromacs-chain.sh:288` recall issued on `$NODE2` with the Surrogate PID | LIKELY: the comment in `test-eessi-pytorch.sh` says `home` must be issued on the home node with the original PID. Verify against `do_migrate`'s arguments |
| 4g | Invalid `$DISTRO` hits unbound `$NODE1` in 8 scripts | UNVERIFIED (low impact) |

## Why this matters

The false passes sit in the same class as our OpenFOAM wrong-process-name bug: the assertion looks at something that is true whether or not MattX did its job. Fixing them can only make previously green tests red, so each fix needs a before/after run on 2.0-dev. A fix is accepted only if the test still passes on a healthy run and fails when the migration is deliberately skipped (a `migrate` to a bogus node, or the Manager PID).

## Plan

An epic in beads tracks the work (`bd list` shows it). Suggested order:

1. The `grep -c` fix: one helper in `lib.sh`, then replace all call sites.
2. "Migration actually landed" helper (check `/proc/mattx/remote` on `$NODE2`, STAT not T/Z on the right node), then apply it to osu-shm, threads, mpi, epoll-threads, colibri, dsm, mpichess, dsm-atomic.
3. The self-matching `pkill/pgrep -f` fixes (use `[x]` or `-x`).
4. The remaining small items (fileoffset errno, stale-link cursor, preadspeed host, gromacs-chain recall, `$DISTRO` arm).
