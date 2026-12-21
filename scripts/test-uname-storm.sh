#!/bin/bash
# test-uname-storm.sh <alma|deb|ubu|fed> [round trips, default 12]
# Forces the interrupted path of the ticketed uname() proxy (mattx#92): two threads call uname() back to
# back while the process is migrated away and recalled home in a fast ping-pong, so a migration/recall
# nearly always lands while a proxied uname() is in flight. Passes when every round trip completes, the
# counter keeps growing between and after the hops, no uname() ever fails, and there is no kernel oops.
# Also reports how many uname requests were sent/answered/unanswered (from the kernel log, if present).
set -euo pipefail

DISTRO="${1:?Usage: $0 <alma|deb|ubu|fed> [round trips]}"
ROUNDS="${2:-12}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib.sh"

case "$DISTRO" in
    alma) NODE1="almanode1"; NODE2="almanode2" ;;
    deb)  NODE1="debnode1";  NODE2="debnode2"  ;;
    ubu)  NODE1="ubunode1";  NODE2="ubunode2"  ;;
    fed)  NODE1="fednode1";  NODE2="fednode2"  ;;
    *) echo "Usage: $0 <alma|deb|ubu|fed> [round trips]" >&2; exit 1 ;;
esac

auto_report_wrap "uname-storm" "$@"
init_cluster "$DISTRO"

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

LOG=/tmp/uname_storm.log
events() { run_on "$NODE1" "grep -c '^ok' $LOG 2>/dev/null || true" 2>/dev/null | tail -1; }
grows() {
    local from="$1" need="$2" secs="$3" now
    for _ in $(seq 1 "$secs"); do
        sleep 1
        now=$(events); now=${now:-0}
        [ "$now" -ge $((from + need)) ] && { echo "$now"; return 0; }
    done
    echo "${now:-$from}"; return 1
}

echo "=== uname() storm across $ROUNDS migrate/recall round trips (mattx#92 interrupted path) ==="
NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes 2>/dev/null" | awk '/\(Local\)/{print $1}' || true)
if ! [[ "$NODE2_ID" =~ ^[0-9]+$ ]]; then
    fail "unames-0: could not determine $NODE2's node id"
else
    rsync_to "$SCRIPT_DIR/uname_storm.c" "$NODE1" "/tmp/uname_storm.c"
    if ! run_on "$NODE1" "gcc -O1 -o /tmp/uname_storm /tmp/uname_storm.c -lpthread" 2>&1; then
        fail "unames-0: could not compile uname_storm on $NODE1"
    else
        run_on "$NODE1" "pkill -9 -x uname_storm; : > $LOG; true" >/dev/null 2>&1 || true
        run_on "$NODE2" "pkill -9 -x uname_storm; true" >/dev/null 2>&1 || true
        CUR1=$(dmesg_cursor "$NODE1"); CUR2=$(dmesg_cursor "$NODE2")
        run_on "$NODE1" "nohup sh -c '/tmp/uname_storm 1000; echo \"uname_storm exited, status \$?\"' >$LOG 2>&1 &" >/dev/null 2>&1
        PID=""
        for _ in $(seq 1 10); do PID=$(run_on "$NODE1" "pgrep -x uname_storm | head -1" || true); [ -n "$PID" ] && break; sleep 1; done

        N0=$(events); N0=${N0:-0}
        if N=$(grows "$N0" 3 20); then
            pass "unames-1: $N batches of 500 uname() calls on $NODE1 before the first migration"
            STUCK=0
            for r in $(seq 1 "$ROUNDS"); do
                mattx_migrate "$NODE1" "$PID" "$NODE2_ID"
                sleep 2
                B=$(events); B=${B:-0}
                grows "$B" 1 25 >/dev/null || { STUCK=1; echo "  round $r: no progress on $NODE2"; break; }
                mattx_migrate "$NODE1" "$PID" home
                sleep 2
                B=$(events); B=${B:-0}
                grows "$B" 1 25 >/dev/null || { STUCK=1; echo "  round $r: no progress after the recall"; break; }
            done
            [ "$STUCK" = 0 ] && pass "unames-2: $ROUNDS migrate/recall round trips, progress after every hop" \
                             || fail "unames-2: stuck in the ping-pong (see above)"
        else
            fail "unames-1: uname_storm produced only $N batches on $NODE1 in 20 s, cannot run the test"
        fi
        ERRS=$(run_on "$NODE1" "grep -c '^ERR' $LOG || true" 2>/dev/null | tail -1)
        if [ "${ERRS:-0}" = "0" ]; then pass "unames-3: no uname() failure in the whole run"
        else fail "unames-3: ${ERRS} uname() failures: $(run_on "$NODE1" "grep '^ERR' $LOG | sort | uniq -c | head -3" 2>/dev/null | tr '\n' ' ')"; fi
        # Coverage counters of the module (module parameters, present only in builds that have them).
        PRM=/sys/module/mattx/parameters
        for n in "$NODE1" "$NODE2"; do
            C=$(run_on "$n" "cat $PRM/uname_proxied $PRM/uname_restarted $PRM/uname_eintr $PRM/ticket_cancels $PRM/ticket_cancel_answered 2>/dev/null | tr '\n' ' '" 2>/dev/null | tail -1 || true)
            echo "  info: $n counters uname proxied/restarted/eintr, ticket cancels/answered: ${C:-not in this build}"
            set -- $C
            [ "$n" = "$NODE2" ] && { PROXIED=${1:-}; RESTARTED=${2:-}; CANCELS=${4:-}; ANSWERED=${5:-}; }
        done
        if [ -n "${CANCELS:-}" ]; then
            [ "$CANCELS" -gt 0 ] && pass "unames-4: the interrupted path ran: $CANCELS of $PROXIED proxied uname() waits were interrupted (CANCEL sent), $ANSWERED got the home node's final answer, $RESTARTED ended as a kernel restart" \
                                 || fail "unames-4: the interrupted path never ran (0 of $PROXIED proxied waits interrupted): the test did not exercise it"
        fi
        run_on "$NODE1" "pkill -9 -x uname_storm; true" >/dev/null 2>&1 || true
        run_on "$NODE2" "pkill -9 -x uname_storm; true" >/dev/null 2>&1 || true
        no_new_oops "$NODE1" "$CUR1" && pass "unames: no kernel oops on $NODE1" || fail "unames: kernel oops/BUG on $NODE1"
        no_new_oops "$NODE2" "$CUR2" && pass "unames: no kernel oops on $NODE2" || fail "unames: kernel oops/BUG on $NODE2"
    fi
fi

echo ""
echo "Uname-Storm Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
