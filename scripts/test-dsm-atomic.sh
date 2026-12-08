#!/bin/bash
# test-dsm-atomic.sh <alma|deb|ubu|fed>
# Cross-node atomics on DSM pages (mattx#72: the dsmimagetest-v1 hang and the differing image chunks point at lost
# __sync_fetch_and_add and non-exclusive CAS claims). scripts/dsmatomic.c: workers share a SysV segment, half of them
# are migrated to node2 inside the start window, then they hammer one primitive:
#   xadd  : N workers x K fetch_add on one counter           -> counter must be N*K
#   cas   : claim K slots with compare-and-swap(0 -> id)    -> every slot won exactly once (sum of wins == K)
#   lock  : CAS spinlock, plain counter++ in the section    -> counter must be N*K (mutual exclusion)
#   lock1 : same, lock word and counter on the same page
# Every worker runs for DSMATOM_DUR seconds after the start window and counts its successful operations; the final
# value in the shared segment must equal the sum over the workers (cas: sum of all slot values == sum of wins).
# Tunables: DSMATOM_MODES ("xadd cas lock lock1"), DSMATOM_WORKERS (4), DSMATOM_DUR (20 s), DSMATOM_DELAY_US (0),
# DSMATOM_MIGRATE (1; 0 = control run, nobody is migrated, the totals must be exact on a single node), DSMATOM_WAIT (start window in s, 8), DSMATOM_TIMEOUT (seconds to wait for the result, 300).
set -euo pipefail

DISTRO="${1:?Usage: $0 <alma|deb|ubu|fed>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib.sh"
set +e +o pipefail

case "$DISTRO" in
    alma) NODE1="almanode1"; NODE2="almanode2" ;;
    deb)  NODE1="debnode1";  NODE2="debnode2"  ;;
    ubu)  NODE1="ubunode1";  NODE2="ubunode2"  ;;
    fed)  NODE1="fednode1";  NODE2="fednode2"  ;;
esac

MODES="${DSMATOM_MODES:-xadd cas lock lock1}"; WORKERS="${DSMATOM_WORKERS:-4}"
DUR="${DSMATOM_DUR:-20}"; DELAY_US="${DSMATOM_DELAY_US:-0}"; WAIT_S="${DSMATOM_WAIT:-8}"; TMO="${DSMATOM_TIMEOUT:-300}"
KEY_HEX=0x4d415458
MIGRATE="${DSMATOM_MIGRATE:-1}"

auto_report_wrap "test-dsm-atomic" "$@"

init_cluster "$DISTRO"

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

cleanup() {
    for n in "$NODE1" "$NODE2"; do run_on "$n" "pkill -9 -f '[d]smatomic' 2>/dev/null || true" 2>/dev/null || true; done
    run_on "$NODE1" "ipcrm -M $KEY_HEX 2>/dev/null || true" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

echo "=== DSM cross-node atomics ($MODES) on ${DISTRO} cluster ==="

NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes" 2>/dev/null | awk '/\(Local\)/{print $1}')
if [ -z "$NODE2_ID" ]; then
    fail "dsm-atomic: MattX not running on $NODE2 -- run 'make ${DISTRO}cluster' first"
    echo ""; echo "DSM-Atomic Results: $PASS passed, $FAIL failed"; exit 1
fi
run_on "$NODE1" "echo 'balancer 0' | sudo tee /proc/mattx/admin > /dev/null"
run_on "$NODE2" "echo 'balancer 0' | sudo tee /proc/mattx/admin > /dev/null"

run_on "$NODE1" "mkdir -p \$HOME/dsmatom"
if ! ssh $SSH_OPTS "$SSH_USER@$(node_ip "$NODE1")" "cat > \$HOME/dsmatom/dsmatomic.c" < "$SCRIPT_DIR/dsmatomic.c"; then
    fail "dsm-atomic: could not copy dsmatomic.c to $NODE1"; exit 1
fi
if ! run_on "$NODE1" "cd \$HOME/dsmatom && gcc -O1 -o dsmatomic dsmatomic.c" 2>&1; then
    fail "dsm-atomic: gcc failed on $NODE1"; exit 1
fi
# DSM only works for processes that are started from a binary present on both nodes
run_on "$NODE2" "mkdir -p \$HOME/dsmatom"
ssh $SSH_OPTS "$SSH_USER@$(node_ip "$NODE1")" "cat \$HOME/dsmatom/dsmatomic" | ssh $SSH_OPTS "$SSH_USER@$(node_ip "$NODE2")" "cat > \$HOME/dsmatom/dsmatomic; chmod +x \$HOME/dsmatom/dsmatomic"

cleanup
for MODE in $MODES; do
    echo ""
    echo "=== $MODE: $WORKERS workers x ${DUR}s, half of them migrated to $NODE2 ==="
    C1=$(dmesg_cursor "$NODE1"); C2=$(dmesg_cursor "$NODE2")
    run_on "$NODE1" "ipcrm -M $KEY_HEX 2>/dev/null; rm -f \$HOME/dsmatom/$MODE.log"
    MGR=$(run_on "$NODE1" "cd \$HOME/dsmatom && (./dsmatomic $MODE $WORKERS $DUR $WAIT_S $DELAY_US &>$MODE.log & echo \$!)")
    for _ in $(seq 1 30); do
        N=$(run_on "$NODE1" "pgrep -P $MGR | wc -l" 2>/dev/null || echo 0)
        [ "${N:-0}" -ge "$WORKERS" ] && break; sleep 0.3
    done
    PIDS=$(run_on "$NODE1" "pgrep -P $MGR")
    MOVED=0; i=0
    for P in $PIDS; do
        i=$((i+1)); [ $((i % 2)) -eq 0 ] || continue
        [ "$MIGRATE" = 0 ] && continue
        do_migrate "dsmatomic $MODE worker" "$P" "$NODE1" "$NODE2" "$NODE2_ID"
        # count only workers the kernel registered as migrated (/proc/mattx/remote + guests), not commands issued
        if migration_landed "$P" "$NODE1" "$NODE2" "$NODE2_ID" 20; then MOVED=$((MOVED+1))
        else echo "  worker $P never showed up as migrated"; fi
    done
    echo "  migrated $MOVED of $WORKERS workers"
    if [ "$MOVED" -eq 0 ] && [ "$MIGRATE" != 0 ]; then fail "dsm-atomic/$MODE: no worker could be migrated, nothing crosses nodes"; cleanup; continue; fi

    DONE=0
    for _ in $(seq 1 $((TMO / 2))); do
        run_on "$NODE1" "grep -q '^RESULT' \$HOME/dsmatom/$MODE.log 2>/dev/null" && { DONE=1; break; }
        sleep 2
    done
    run_on "$NODE1" "cat \$HOME/dsmatom/$MODE.log" | sed 's/^/    /'
    if [ "$DONE" -ne 1 ]; then
        fail "dsm-atomic/$MODE: Manager did not finish within ${TMO} s (hang)"
        run_on "$NODE1" "ps -eo pid,stat,cmd | grep '[d]smatomic'" | sed 's/^/    /'
    else
        RES=$(run_on "$NODE1" "grep '^RESULT' \$HOME/dsmatom/$MODE.log")
        GOT=$(sed -n 's/.*got=\([0-9]*\).*/\1/p' <<<"$RES")
        FIELD=ops; [ "$MODE" = cas ] && FIELD=wins
        EXP=$(run_on "$NODE1" "grep '^WORKER' \$HOME/dsmatom/$MODE.log" | sed -n "s/.* $FIELD=\([0-9]*\).*/\1/p" | paste -sd+ | bc)
        NW=$(run_on "$NODE1" "grep -c '^WORKER' \$HOME/dsmatom/$MODE.log")
        if [ "$NW" != "$WORKERS" ]; then fail "dsm-atomic/$MODE: only $NW of $WORKERS workers reported"; fi
        if [ -z "$GOT" ] || [ -z "$EXP" ]; then fail "dsm-atomic/$MODE: no result (final value '${GOT}', workers' sum '${EXP}')"
        elif [ "$GOT" = "$EXP" ]; then pass "dsm-atomic/$MODE: final value $GOT == sum of the workers' $FIELD ($EXP)"
        else fail "dsm-atomic/$MODE: final value $GOT, workers report $FIELD=$EXP (difference $((EXP - GOT)); positive = lost updates / double wins)"; fi
        ON2=$(run_on "$NODE1" "grep '^WORKER' \$HOME/dsmatom/$MODE.log" | grep -c "node=$NODE2" || true)
        if [ "$MIGRATE" = 1 ]; then
            if [ "${ON2:-0}" -ge 1 ]; then pass "dsm-atomic/$MODE: $ON2 worker(s) actually ran on $NODE2"
            else fail "dsm-atomic/$MODE: no worker ever reported node=$NODE2, the migration did not happen (the result above proves nothing)"; fi
        fi

    fi
    cleanup
    check_no_oops "$NODE1" "$C1" && pass "dsm-atomic/$MODE: no oops on $NODE1"
    check_no_oops "$NODE2" "$C2" && pass "dsm-atomic/$MODE: no oops on $NODE2"
done

echo ""
echo "=============================="
echo "DSM-Atomic Results: $PASS passed, $FAIL failed"
echo "=============================="
[ "$FAIL" -eq 0 ]
