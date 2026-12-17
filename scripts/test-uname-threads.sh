#!/bin/bash
# test-uname-threads.sh <alma|deb|ubu|fed>
# Regression test for mattx#88: uname() called from a NON-leader thread, across a migration and a recall.
# uname_threads (scripts/uname_threads.c) calls uname() ten times a second from a second thread and logs
# "ok N" per 10 successes and "ERR errno" per failure. Progress must continue on the remote node and after
# the recall, and there must be no ERR line (a sabotaged -EFAULT that is never patched, or leaked by a recall).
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

auto_report_wrap "uname-threads" "$@"

init_cluster "$DISTRO"

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

LOG=/tmp/uname_threads.log
events() { run_on "$NODE1" "grep -c '^ok' $LOG 2>/dev/null || true" 2>/dev/null | tail -1; }

# What the cluster looks like when a check fails, so a failure in CI explains itself.
diag() {
    echo "  --- diagnostics ($1) ---"
    echo "  threads on $NODE1:"; run_on "$NODE1" "ps -Lo tid,stat,wchan:22,comm -C uname_threads --no-headers" 2>/dev/null | sed 's/^/    /' || true
    echo "  threads on $NODE2:"; run_on "$NODE2" "ps -Lo tid,stat,wchan:22,comm -C uname_threads --no-headers" 2>/dev/null | sed 's/^/    /' || true
    echo "  $NODE1 dmesg (RECALL/IMPORT/HIJACK/WORMHOLE/oops), last 12:"
    run_on "$NODE1" "sudo dmesg | grep -E 'RECALL|IMPORT|HIJACK|WORMHOLE|Oops|BUG:|segfault' | tail -12 | cut -c1-170" 2>/dev/null | sed 's/^/    /' || true
    echo "  $NODE2 dmesg (RECALL/EXTRACT/DRAIN/RPC), last 12:"
    run_on "$NODE2" "sudo dmesg | grep -E 'RECALL|RETURN|EXTRACT|DRAIN|RPC|Sending page' | tail -12 | cut -c1-170" 2>/dev/null | sed 's/^/    /' || true
    echo "  how the process ended / last lines of its log ($NODE1:$LOG):"; run_on "$NODE1" "tail -4 $LOG" 2>/dev/null | sed 's/^/    /' || true
    echo "  $NODE1 dmesg, last 30 lines (everything, not only the MattX tags):"; run_on "$NODE1" "sudo dmesg | tail -30 | cut -c1-200" 2>/dev/null | sed 's/^/    /' || true
    echo "  $NODE2 dmesg, last 30 lines:"; run_on "$NODE2" "sudo dmesg | tail -30 | cut -c1-200" 2>/dev/null | sed 's/^/    /' || true
    echo "  $NODE1 mattx_recv threads:"; run_on "$NODE1" 'for p in $(pgrep -f "[m]attx_recv"); do echo "$p $(cat /proc/$p/comm) $(cut -d" " -f3 /proc/$p/stat)"; done' 2>/dev/null | sed 's/^/    /' || true
}

# Did the event counter grow by at least $2 within $3 seconds? (echo the final count)
grows() {
    local from="$1" need="$2" secs="$3" now
    for _ in $(seq 1 "$secs"); do
        sleep 1
        now=$(events); now=${now:-0}
        [ "$now" -ge $((from + need)) ] && { echo "$now"; return 0; }
    done
    echo "${now:-$from}"; return 1
}

echo "=== uname() from a non-leader thread across migration and recall (mattx#88) ==="
NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes 2>/dev/null" | awk '/\(Local\)/{print $1}' || true)
if ! [[ "$NODE2_ID" =~ ^[0-9]+$ ]]; then
    fail "unamet-0: could not determine $NODE2's node id"
else
    rsync_to "$SCRIPT_DIR/uname_threads.c" "$NODE1" "/tmp/uname_threads.c"
    if ! run_on "$NODE1" "gcc -O1 -o /tmp/uname_threads /tmp/uname_threads.c -lpthread" 2>&1; then
        fail "unamet-0: could not compile uname_threads on $NODE1"
    else
        run_on "$NODE1" "pkill -9 -x uname_threads; rm -f $LOG; true" >/dev/null 2>&1 || true
        run_on "$NODE2" "pkill -9 -x uname_threads; true" >/dev/null 2>&1 || true
        CUR1=$(dmesg_cursor "$NODE1"); CUR2=$(dmesg_cursor "$NODE2")
        run_on "$NODE1" "nohup sh -c '/tmp/uname_threads 1000; echo \"uname_threads exited, status \$?\"' >$LOG 2>&1 &" >/dev/null 2>&1
        PID=""
        for _ in $(seq 1 10); do PID=$(run_on "$NODE1" "pgrep -x uname_threads | head -1" || true); [ -n "$PID" ] && break; sleep 1; done

        N0=$(events); N0=${N0:-0}
        if N=$(grows "$N0" 3 20); then
            pass "unamet-1: $N events on $NODE1 before the migration"
            mattx_migrate "$NODE1" "$PID" "$NODE2_ID"
            if migration_landed "$PID" "$NODE1" "$NODE2" "$NODE2_ID" 30; then
                pass "unamet-1b: the kernel registered PID $PID as migrated to node $NODE2_ID"
            else
                fail "unamet-1b: PID $PID never showed up as migrated ($NODE1 /proc/mattx/remote, $NODE2 /proc/mattx/guests): the events below prove nothing"
            fi
            sleep 6
            B=$(events); B=${B:-0}
            if N=$(grows "$B" 10 30); then
                pass "unamet-2: the process keeps producing events on $NODE2 ($B -> $N)"
            else
                fail "unamet-2: no progress on $NODE2 after the migration ($B -> $N events in 30 s): process stuck (state: $(run_on "$NODE2" "ps -o stat= -C uname_threads | tr '\n' ' '" || true))"
                diag "after the migration"
            fi

            mattx_migrate "$NODE1" "$PID" home
            sleep 8
            B=$(events); B=${B:-0}
            if N=$(grows "$B" 10 30); then
                pass "unamet-3: still producing events after the recall home ($B -> $N)"
            else
                fail "unamet-3: no progress after the recall home ($B -> $N events in 30 s)"
                diag "after the recall"
            fi
        else
            fail "unamet-1: uname_threads produced only $N events on $NODE1 in 20 s, cannot run the test"
        fi
        ERRS=$(run_on "$NODE1" "grep -c '^ERR' $LOG || true" 2>/dev/null | tail -1)
        if [ "${ERRS:-0}" = "0" ]; then pass "unamet-4: no uname() failure in the whole run"
        else fail "unamet-4: ${ERRS} uname() failures: $(run_on "$NODE1" "grep '^ERR' $LOG | sort | uniq -c | head -3" 2>/dev/null | tr '\n' ' ')"; fi
        run_on "$NODE1" "pkill -9 -x uname_threads; true" >/dev/null 2>&1 || true
        run_on "$NODE2" "pkill -9 -x uname_threads; true" >/dev/null 2>&1 || true
        no_new_oops "$NODE1" "$CUR1" && pass "unamet: no kernel oops on $NODE1" || fail "unamet: kernel oops/BUG on $NODE1"
        no_new_oops "$NODE2" "$CUR2" && pass "unamet: no kernel oops on $NODE2" || fail "unamet: kernel oops/BUG on $NODE2"
    fi
fi

echo ""
echo "Uname-Threads Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
