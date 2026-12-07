#!/bin/bash
# test-mpi.sh <alma|deb|ubu|fed>
#   MPICH_PREFIX=<dir> test-mpi.sh <distro>   use a self-built MPICH under <dir> on both nodes
#   MPI_SUPPORT=0 test-mpi.sh <distro>   run WITHOUT the MPI admin switch (report label "mpi-nompi")
# Dedicated MPI migration test using upstream's own MPICH-debugging pair,
# bin/mpich/mpitest/{mpitest.c,mpitest-client.c} (in the main mattx repo,
# already rsynced onto both nodes by build-mattx.sh/deploy-mattx.sh under
# ~/mattx/bin/mpich/mpitest). This is deliberately separate from
# test-eessi-osu-shm.sh: that suite exercises Open MPI's shared-memory
# (vader/sm BTL) transport between two co-located ranks, which is NOT
# expected to survive migration by design (see its header comment). This
# one exercises MPI_Comm_spawn (a master spawning a single worker) with no
# shared-memory transport between them at all -- the worker just counts
# up from 1 to 1000, sleeping 1s and logging each step, so migrating it
# mid-count is a clean test of "does an MPI-launched process's SEQUENTIAL
# STATE survive migration", independent of any shared-memory question.
#
# Per upstream (brainmatt, mattx#15 comment 2026-09-12): MPI support is off
# by default and toggled via `echo 'mpi 1' > /proc/mattx/admin` on all
# nodes before running MPI-related tests -- this script does that and
# reverts it to 'mpi 0' in cleanup(), regardless of outcome.
#
# NOTE: this uses real MPICH (dnf/apt package, NOT EESSI's Open MPI module
# used by test-eessi-osu-shm.sh), matching upstream's own run-mpitest
# (MPICH_NO_LOCAL is an MPICH-specific knob, meaningless under Open MPI).
# This isn't just cosmetic: EESSI's Open MPI 4.1.5 build hits its own
# MPI_Comm_spawn bug in this environment completely independent of MattX
# ("UNPACK-OPAL-VALUE: UNSUPPORTED TYPE 33 FOR KEY", reproduced even with
# MattX out of the picture entirely and various --mca/--bind-to combos
# tried) -- real MPICH's MPI_Comm_spawn works cleanly here, so that's what
# this test builds against.
#
# Test 1: install MPICH if needed, then build mpitest + mpitest-client on
#         both nodes.
# Test 2: baseline sanity, no migration -- master spawns client, client
#         receives the starting value and begins counting. Proves the
#         harness/build itself works before involving MattX at all. Killed
#         early on purpose (counting to 1000 takes ~17 minutes).
# Test 3: migrate the live mpitest-client mid-count to the other node.
#         Pass signal is the FULL count sequence (before + after migration)
#         being strictly continuous (no restart, no gap, no duplicate) --
#         analogous to test-dsm.sh's loop_sequence()/is_continuous() check.
# Test 4: the same with a short client (MPI_SHORT_COUNT, default 70): the migrated job must run to the end,
#         the master must get the result and mpirun must exit 0 (mattx#15).
set -euo pipefail

DISTRO="${1:?Usage: $0 <alma|deb|ubu|fed>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_DIR="$SCRIPT_DIR/.."
source "$SCRIPT_DIR/lib.sh"

case "$DISTRO" in
    alma) NODE1="almanode1"; NODE2="almanode2" ;;
    deb)  NODE1="debnode1";  NODE2="debnode2"  ;;
    ubu)  NODE1="ubunode1";  NODE2="ubunode2"  ;;
    fed)  NODE1="fednode1";  NODE2="fednode2"  ;;
    *) echo "Usage: $0 <alma|deb|ubu|fed>" >&2; exit 1 ;;
esac

# Upstream (brainmatt, 2026-10-24): on the current 2.0-dev the MPI pingpong keeps counting with the
# MPI switch OFF, so the special config should become unnecessary. MPI_SUPPORT=0 checks exactly that
# and is reported under its own label so the two variants can be compared on the Pages table.
# MPICH_NO_LOCAL=1 and MPI_LAUNCHER='' reproduce upstream's run-mpitest (default launcher, no -launcher fork).
MPI_SUPPORT="${MPI_SUPPORT:-1}"
if [ "$MPI_SUPPORT" = 1 ]; then MPI_LABEL=mpi; else MPI_LABEL=mpi-nompi; fi

auto_report_wrap "$MPI_LABEL" "$@"

init_cluster "$DISTRO"

MPITEST_DIR="~/mattx/bin/mpich/mpitest"

# Loads MPICH's mpicc/mpirun into PATH for one run_on command. AlmaLinux's
# mpich package ships an environment-modules modulefile (mpi/mpich-x86_64)
# under /usr/share/modulefiles rather than putting mpicc/mpirun on PATH
# directly; Debian/Ubuntu's mpich package does put them straight on PATH
# via update-alternatives, so the module load is skipped there if there's
# nothing to load.
mpich_env() {
    # MPICH_PREFIX=<dir> (same path on both nodes) uses a self-built MPICH instead of the distro package,
    # e.g. to tell an MPICH-version effect from a kernel effect.
    if [ -n "${MPICH_PREFIX:-}" ]; then
        echo "export PATH=$MPICH_PREFIX/bin:\$PATH LD_LIBRARY_PATH=$MPICH_PREFIX/lib:\${LD_LIBRARY_PATH:-}"
        return
    fi
    cat <<'EOF'
if [ -f /usr/share/Modules/init/bash ]; then
    source /usr/share/Modules/init/bash
    module use /usr/share/modulefiles 2>/dev/null || true
    module load mpi/mpich-x86_64 2>/dev/null || true
fi
EOF
}

ensure_mpich() {
    local node="$1"
    if run_on "$node" "$(mpich_env); command -v mpicc >/dev/null && command -v mpirun >/dev/null"; then
        return 0
    fi
    echo "  [mpi] installing mpich on $node..."
    case "$DISTRO" in
        alma|fed) run_on "$node" "sudo dnf install -y mpich mpich-devel" ;;
        deb|ubu) run_on "$node" "sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mpich libmpich-dev" ;;
    esac
    run_on "$node" "$(mpich_env); command -v mpicc >/dev/null && command -v mpirun >/dev/null"
}

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

show_location() {
    local pattern="$1" node="$2"
    local ip; ip="$(node_ip "$node")"
    local cmd="ps -eo pid,ppid,user,stat,%cpu,etime,cmd --no-headers | grep -iE -- '$pattern' | grep -v grep"
    echo "  mattx@${node} (${ip})\$ $cmd"
    local out
    out="$(run_on "$node" "$cmd" 2>/dev/null || true)"
    if [ -n "$out" ]; then
        echo "$out" | sed 's/^/      /'
    else
        echo "      (no process matching '$pattern' on $node)"
    fi
}

show_both_nodes() {
    local label="$1" pattern="$2"
    echo ""
    echo "  --- ps snapshot: $label (pattern: '$pattern') ---"
    show_location "$pattern" "$NODE1"
    show_location "$pattern" "$NODE2"
}

show_migration_dmesg() {
    local label="$1" node="$2"
    local ip; ip="$(node_ip "$node")"
    echo "  mattx@${node} (${ip}) dmesg — $label:"
    local out
    out="$(run_on "$node" "sudo dmesg | grep -E '\[DRAIN\]|\[EXTRACT\]|\[MIGR\]|\[MIGRATE\]|\[EXPORT\]|\[IMPORT\]|\[RECALL\]|\[REGISTRY\]|\[FUNERAL\]|\[ASSASSIN\]' | tail -20" 2>/dev/null || true)"
    if [ -n "$out" ]; then
        echo "$out" | sed 's/^/      /'
    else
        echo "      (no matching dmesg lines on $node)"
    fi
}

do_migrate() {
    local name="$1" pid="$2" from="$3" to="$4" to_id="$5"
    echo ""
    echo "  ─────────────────────────────────────────────────────"
    echo "  Starting migration of $name [PID $pid]"
    echo "    from : $from ($(node_ip "$from"))"
    echo "    to   : $to   ($(node_ip "$to"))  [node ID $to_id]"
    echo "    tool : $(mattx_tool_label)   (run on $from)"
    echo "  ─────────────────────────────────────────────────────"
    mattx_migrate "$from" "$pid" "$to_id"
}

# Extract the sequence of counter values from an mpitest-client log:
# "[CLIENT] Counting... N" -> prints N.
count_sequence() {
    local node="$1" log="$2"
    run_on "$node" "grep -oP '\[CLIENT\] Counting\.\.\. \K[0-9]+' '$log' 2>/dev/null" || true
}

# True if a numeric sequence (one number per line, via stdin) is strictly
# increasing by exactly 1 with no gaps, restarts, or duplicates.
is_continuous() {
    awk 'NR==1{prev=$1; next} { if ($1 != prev+1) { exit 1 } prev=$1 } END{exit (NR<2)}'
}

cleanup() {
    run_on "$NODE1" "pkill -9 -f '[m]pitest' 2>/dev/null || true; pkill -9 -f '[m]pirun' 2>/dev/null || true; pkill -9 -f '[h]ydra_pmi' 2>/dev/null || true" 2>/dev/null || true
    run_on "$NODE2" "pkill -9 -f '[m]pitest' 2>/dev/null || true; pkill -9 -f '[h]ydra_pmi' 2>/dev/null || true" 2>/dev/null || true
    # Per upstream (brainmatt, mattx#15): MPI support is off by default and
    # should be switched back off for any non-MPI test after we're done here.
    run_on "$NODE1" "echo 'mpi 0' | sudo tee /proc/mattx/admin > /dev/null" 2>/dev/null || true
    run_on "$NODE2" "echo 'mpi 0' | sudo tee /proc/mattx/admin > /dev/null" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

echo "=== MPI (MPI_Comm_spawn) migration tests on ${DISTRO} cluster ==="
echo ""

echo "[mpi] setting MPI support to $MPI_SUPPORT on $NODE1 and $NODE2 (echo 'mpi $MPI_SUPPORT' > /proc/mattx/admin)..."
run_on "$NODE1" "echo 'mpi $MPI_SUPPORT' | sudo tee /proc/mattx/admin > /dev/null"
run_on "$NODE2" "echo 'mpi $MPI_SUPPORT' | sudo tee /proc/mattx/admin > /dev/null"
for n in "$NODE1" "$NODE2"; do
    run_on "$n" "grep 'MPI Support' /proc/mattx/admin /proc/mattx/nodes 2>/dev/null | head -1" || true
done

# ---- Test 1: install MPICH (if needed) + build mpitest/mpitest-client ----
echo ""
echo "=== Test 1: install MPICH (if needed) + build mpitest/mpitest-client ==="
BUILD_OK=1
for NODE in "$NODE1" "$NODE2"; do
    if ! ensure_mpich "$NODE"; then
        echo "  MPICH install/detect FAILED on $NODE"
        BUILD_OK=0
        continue
    fi
    if run_on "$NODE" "
        $(mpich_env)
        cd ${MPITEST_DIR} && make clean >/dev/null 2>&1; make
        test -x ./mpitest && test -x ./mpitest-client
    "; then
        echo "  built OK on $NODE"
    else
        echo "  BUILD FAILED on $NODE"
        BUILD_OK=0
    fi
done
# MPI jobs that migrate need UCX >= 1.20.0 (mattx#64, mattx#15); say which UCX the build links, warn if older.
for NODE in "$NODE1" "$NODE2"; do
    UCXV=$(run_on "$NODE" "
        $(mpich_env)
        cd ${MPITEST_DIR}
        lib=\$(ldd ./mpitest-client 2>/dev/null | awk '/libucp/{print \$3; exit}')
        [ -n \"\$lib\" ] || { echo none; exit 0; }
        d=\$(dirname \"\$lib\")
        LD_LIBRARY_PATH=\$d \$(ls \$d/../bin/ucx_info 2>/dev/null || command -v ucx_info) -v 2>/dev/null | awk '/Library version/{print \$4}'
    " 2>/dev/null | tail -1)
    case "$UCXV" in
        none|"") echo "  UCX on $NODE: not used by this MPICH build" ;;
        *) echo "  UCX on $NODE: $UCXV"
           if [ "$(printf '%s\n1.20.0\n' "$UCXV" | sort -V | head -1)" != 1.20.0 ]; then
               echo "  WARNING: UCX $UCXV on $NODE is older than 1.20.0; migrated MPI jobs fail often with it (mattx#64, mattx#15)"
           fi ;;
    esac
done

if [ "$BUILD_OK" -eq 1 ]; then
    pass "mpi-1: mpitest + mpitest-client built on both nodes"
else
    fail "mpi-1: build failed on at least one node"
fi

if [ "$BUILD_OK" -eq 0 ]; then
    echo ""
    echo "=============================="
    echo "MPI Results: $PASS passed, $FAIL failed"
    echo "=============================="
    [ "$FAIL" -eq 0 ]
    exit
fi

NODE1_ID=$(run_on "$NODE1" "cat /proc/mattx/nodes 2>/dev/null" | awk '/\(Local\)/{print $1}' || true)
NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes 2>/dev/null" | awk '/\(Local\)/{print $1}' || true)

# ---- Test 2: baseline sanity, no migration ----
echo ""
echo "=== Test 2: baseline sanity -- master spawns client, client starts counting ==="
run_on "$NODE1" "rm -f /tmp/mpitest.log"
run_on "$NODE1" "
    $(mpich_env)
    cd ${MPITEST_DIR}
    setsid nohup env ${MPICH_NO_LOCAL:+MPICH_NO_LOCAL=$MPICH_NO_LOCAL} mpirun ${MPI_LAUNCHER--launcher fork} -np 1 ./mpitest </dev/null >/tmp/mpitest_baseline_run.log 2>&1 &
    disown
"
# Hydra's spawn handshake is slow under a detached/no-tty launch (observed
# 20-30s even on a healthy run) -- give it a wide margin before calling it a
# failure.
BASE_OK=0
for _ in $(seq 1 30); do
    sleep 3
    if run_on "$NODE1" "grep -q 'Counting\.\.\. [1-9]' /tmp/mpitest.log 2>/dev/null"; then
        BASE_OK=1
        break
    fi
done
if [ "$BASE_OK" -eq 1 ]; then
    pass "mpi-2: baseline master/client started and counting, no migration involved"
else
    fail "mpi-2: mpitest-client never started counting within 90s"
    run_on "$NODE1" "tail -20 /tmp/mpitest.log 2>/dev/null; echo '--- runner log ---'; tail -20 /tmp/mpitest_baseline_run.log 2>/dev/null" | sed 's/^/    /' || true
fi
run_on "$NODE1" "pkill -9 -f '[m]pitest' 2>/dev/null || true; pkill -9 -f '[h]ydra_pmi' 2>/dev/null || true"
sleep 1

# ---- Test 3: migrate the live client mid-count ----
echo ""
echo "=== Test 3: migrate mpitest-client mid-count via MattX ==="
if [ -z "$NODE1_ID" ] || [ -z "$NODE2_ID" ]; then
    fail "mpi-3: MattX not running on $NODE1/$NODE2 -- run 'make ${DISTRO}cluster' first"
else
    DMESG_CURSOR_NODE1=$(dmesg_cursor "$NODE1")
    DMESG_CURSOR_NODE2=$(dmesg_cursor "$NODE2")

    run_on "$NODE1" "rm -f /tmp/mpitest.log"
    run_on "$NODE1" "
        $(mpich_env)
        cd ${MPITEST_DIR}
        setsid nohup env ${MPICH_NO_LOCAL:+MPICH_NO_LOCAL=$MPICH_NO_LOCAL} mpirun ${MPI_LAUNCHER--launcher fork} -np 1 ./mpitest </dev/null >/tmp/mpitest_run.log 2>&1 &
        disown
    "

    # Wait for a few counts to land before migrating (Hydra's spawn
    # handshake is slow under a detached/no-tty launch -- see Test 2).
    for _ in $(seq 1 30); do
        sleep 3
        run_on "$NODE1" "grep -q 'Counting\.\.\. 3' /tmp/mpitest.log 2>/dev/null" && break
    done

    TARGET_PID=$(run_on "$NODE1" "pgrep -f '[m]pitest-client' 2>/dev/null | head -1" || true)
    PRE_SEQ=$(count_sequence "$NODE1" "/tmp/mpitest.log")
    PRE_LAST=$(echo "$PRE_SEQ" | tail -1)
    echo "  Counts completed before migration: $(echo "$PRE_SEQ" | wc -l) (last: ${PRE_LAST:-none})"

    if [ -z "$TARGET_PID" ]; then
        fail "mpi-3: could not find a running mpitest-client PID on $NODE1 to migrate"
    else
        show_both_nodes "baseline, before migration" "mpitest"

        do_migrate "mpitest-client" "$TARGET_PID" "$NODE1" "$NODE2" "$NODE2_ID"
        if migration_landed "$TARGET_PID" "$NODE1" "$NODE2" "$NODE2_ID" 30; then
            echo "  kernel confirms PID $TARGET_PID migrated to node $NODE2_ID"
        else
            fail "mpi-3: PID $TARGET_PID never registered as migrated to node $NODE2_ID: the progress check below would pass without a migration"
        fi

        # Poll rather than a single flat sleep: a client that advances by
        # just one more count then permanently stalls would slip past a
        # "moved at all" check, so require it to keep making REAL forward
        # progress at roughly its pre-migration rate (~1/s), not just move
        # once. PRE_LAST + MIN_ADVANCE within POLL_TIMEOUT is a wide margin
        # for migration/wake overhead while still catching a post-migration
        # hang.
        POLL_TIMEOUT="${MPI_POLL_TIMEOUT:-60}"
        POLL_INTERVAL=5
        MIN_ADVANCE=15
        TARGET_COUNT=$(( ${PRE_LAST:-0} + MIN_ADVANCE ))
        echo "  Polling up to ${POLL_TIMEOUT}s for the count to reach ${TARGET_COUNT} (pre-migration last: ${PRE_LAST:-0})..."
        ELAPSED=0
        FULL_SEQ=""
        LAST_SEEN=""
        while [ "$ELAPSED" -lt "$POLL_TIMEOUT" ]; do
            sleep "$POLL_INTERVAL"
            ELAPSED=$((ELAPSED + POLL_INTERVAL))
            FULL_SEQ=$(count_sequence "$NODE1" "/tmp/mpitest.log")
            LAST_SEEN=$(echo "$FULL_SEQ" | tail -1)
            echo "    ...${ELAPSED}s: last count seen = ${LAST_SEEN:-none}"
            [ -n "$LAST_SEEN" ] && [ "$LAST_SEEN" -ge "$TARGET_COUNT" ] && break
        done

        show_both_nodes "after migration, poll ended at ${ELAPSED}s" "mpitest"
        show_migration_dmesg "migration ($NODE1 -> $NODE2)" "$NODE1"
        show_migration_dmesg "migration ($NODE1 -> $NODE2)" "$NODE2"

        FULL_COUNT=$(echo "$FULL_SEQ" | grep -c . || true)
        echo "  Total counts recorded (before + after migration): $FULL_COUNT (last: ${LAST_SEEN:-none})"

        if [ -n "$LAST_SEEN" ] && [ "$LAST_SEEN" -ge "$TARGET_COUNT" ] && echo "$FULL_SEQ" | is_continuous; then
            pass "mpi-3: counting continued at a healthy rate, strictly continuous, across migration ($FULL_COUNT counts total, reached $LAST_SEEN)"
        else
            fail "mpi-3: counting stalled or broke after migration -- last count was $LAST_SEEN, wanted >= $TARGET_COUNT within ${POLL_TIMEOUT}s (sequence continuous: $(echo "$FULL_SEQ" | is_continuous && echo yes || echo no)) -- suspected post-migration hang, not just 'no clean round trip'"
            echo "  Log tail:"
            run_on "$NODE1" "tail -20 /tmp/mpitest.log 2>/dev/null" | sed 's/^/    /' || true
        fi
    fi

    if no_new_oops "$NODE1" "$DMESG_CURSOR_NODE1"; then
        pass "mpi-3: no kernel oops on $NODE1"
    else
        fail "mpi-3: kernel oops on $NODE1"
    fi
    if no_new_oops "$NODE2" "$DMESG_CURSOR_NODE2"; then
        pass "mpi-3: no kernel oops on $NODE2"
    else
        fail "mpi-3: kernel oops on $NODE2"
    fi
fi

# ---- Test 4: the migrated job runs to completion and mpirun exits 0 ----
# Test 3 only checks that counting continues. mattx#15: after the migration the surrogate's exit used to
# leave mpirun hanging (inotify), then to end with exit 9 (the Funeral SIGKILLed the Deputy), and with the
# current 2.0-dev the master still sometimes spins in MPI_Recv and never sees the result. A short client
# (counts to MPI_SHORT_COUNT instead of 1000) lets this finish within the CI time budget.
echo ""
echo "=== Test 4: migrated mpitest runs to completion, mpirun exits 0 ==="
if [ -z "$NODE1_ID" ] || [ -z "$NODE2_ID" ]; then
    fail "mpi-4: MattX not running on $NODE1/$NODE2 -- run 'make ${DISTRO}cluster' first"
else
    SHORT_COUNT="${MPI_SHORT_COUNT:-70}"
    SHORT_DIR=/tmp/mpitest-short
    SHORT_OK=1
    for NODE in "$NODE1" "$NODE2"; do
        run_on "$NODE" "
            $(mpich_env)
            rm -rf $SHORT_DIR && cp -r ${MPITEST_DIR} $SHORT_DIR && cd $SHORT_DIR
            sed -i 's/i <= 1000/i <= $SHORT_COUNT/; s/final_result = 1000/final_result = $SHORT_COUNT/' mpitest-client.c
            grep -q 'i <= $SHORT_COUNT' mpitest-client.c || exit 1
            make >/dev/null 2>&1
            test -x ./mpitest && test -x ./mpitest-client
        " || SHORT_OK=0
    done
    if [ "$SHORT_OK" -ne 1 ]; then
        fail "mpi-4: could not build the short mpitest client on both nodes"
    else
        DMESG_CURSOR_NODE1=$(dmesg_cursor "$NODE1")
        DMESG_CURSOR_NODE2=$(dmesg_cursor "$NODE2")
        run_on "$NODE1" "pkill -9 -f '[m]pitest' 2>/dev/null || true; pkill -9 -f '[h]ydra_pmi' 2>/dev/null || true"
        # separate call: a remote command line that contains "mpitest" would be killed by its own pkill -f
        run_on "$NODE1" "rm -f /tmp/mpitest.log /tmp/mpi_rc"
        run_on "$NODE1" "
            $(mpich_env)
            cd $SHORT_DIR
            setsid nohup bash -c 'env ${MPICH_NO_LOCAL:+MPICH_NO_LOCAL=$MPICH_NO_LOCAL} mpirun ${MPI_LAUNCHER--launcher fork} -np 1 ./mpitest; echo \$? > /tmp/mpi_rc' </dev/null >/tmp/mpitest_short_run.log 2>&1 &
            disown
        "
        for _ in $(seq 1 30); do
            sleep 3
            run_on "$NODE1" "grep -q 'Counting\.\.\. [3-9]' /tmp/mpitest.log 2>/dev/null" && break
        done
        SHORT_PID=$(run_on "$NODE1" "pgrep -x mpitest-client 2>/dev/null | head -1" || true)
        if [ -z "$SHORT_PID" ]; then
            fail "mpi-4: could not find a running mpitest-client PID on $NODE1 to migrate"
        else
            do_migrate "mpitest-client" "$SHORT_PID" "$NODE1" "$NODE2" "$NODE2_ID"
            # counting takes ~SHORT_COUNT s plus the spawn handshake; allow the same again for the exit
            FIN_TIMEOUT="${MPI_FINISH_TIMEOUT:-$(( SHORT_COUNT * 2 + 60 ))}"
            ELAPSED=0; MPI_RC=""
            while [ "$ELAPSED" -lt "$FIN_TIMEOUT" ]; do
                sleep 5
                ELAPSED=$((ELAPSED + 5))
                MPI_RC=$(run_on "$NODE1" "cat /tmp/mpi_rc 2>/dev/null" || true)
                [ -n "$MPI_RC" ] && break
            done
            GOT_RESULT=$(run_on "$NODE1" "grep -c 'Received final result from client' /tmp/mpitest_short_run.log 2>/dev/null" || true)
            if [ "$MPI_RC" = "0" ] && [ "${GOT_RESULT:-0}" -ge 1 ]; then
                pass "mpi-4: migrated job finished, master got the result, mpirun exit code 0 (after ${ELAPSED}s)"
            elif [ -z "$MPI_RC" ]; then
                if [ "${GOT_RESULT:-0}" -ge 1 ]; then
                    fail "mpi-4: mpirun still running ${FIN_TIMEOUT}s after the migration although the master got the result -- the migrated client never exits (surrogate left stopped?), mattx#15"
                else
                    fail "mpi-4: mpirun still running ${FIN_TIMEOUT}s after the migration, the master never got the result -- mattx#15, master waits in MPI_Recv"
                fi
                run_on "$NODE1" "ps -eo pid,stat,wchan:24,comm | grep -E 'mpi|hydra'; tail -n 5 /tmp/mpitest_short_run.log" | sed 's/^/    /' || true
            else
                fail "mpi-4: mpirun exit code $MPI_RC, result at master: ${GOT_RESULT:-0} -- mattx#15 (exit 9 = the Funeral SIGKILLed the Deputy)"
                run_on "$NODE1" "grep -E 'EXIT CODE|BAD TERMINATION' /tmp/mpitest_short_run.log" | sed 's/^/    /' || true
            fi
        fi
        run_on "$NODE1" "pkill -9 -f '[m]pitest' 2>/dev/null || true; pkill -9 -f '[h]ydra_pmi' 2>/dev/null || true"
        if no_new_oops "$NODE1" "$DMESG_CURSOR_NODE1" && no_new_oops "$NODE2" "$DMESG_CURSOR_NODE2"; then
            pass "mpi-4: no kernel oops on $NODE1/$NODE2"
        else
            fail "mpi-4: kernel oops on $NODE1 or $NODE2"
        fi
    fi
fi

echo ""
echo "=============================="
echo "MPI Results: $PASS passed, $FAIL failed"
echo "=============================="
[ "$FAIL" -eq 0 ]
