#!/bin/bash
# test-colibri.sh <alma> -- ON DEMAND (not in the per-commit run): the colibri qwen36 engine (mattx#74) migrated while serving.
# A "colibri serve" gateway + engine run on node1 with the model on the DFSA share, three fixed prompts are answered
# (baseline), the engine is migrated to node2 (a ~9 GB process), the same prompts are asked again and
#   - every answer must be identical to the baseline (same sha),
#   - the speed must stay at COLIBRI_MIN_RATIO (default 0.6) of the baseline: a surrogate that still preads the model through
#     the home node crawls at 1/30 of that (fd rebinding, 0035),
#   - only a few READ_REPLY RPCs may have been needed (COLIBRI_MAX_READ_REPLY, default 2000; 3433 with proxied model fds),
#   - the surrogate must hold the model files as real files (not mattx_vfs_proxy) in /proc/<pid>/fd,
#   - no oops/warnings on either node.
# Then (COLIBRI_RECALL=1, default) the engine is recalled home and asked again, and with COLIBRI_SOAK_MIN=<n> the prompts keep
# coming for n minutes on the surrogate before the recall (the "keep it running for a while" part).
# Needs colibri built in ~/colibri on both nodes and the model on the virtiofs share (COLIBRI_MODEL, default
# /mnt/shared/qwen3-coder-30b). Tunables: COLIBRI_MODEL, COLIBRI_MIN_RATIO, COLIBRI_MAX_READ_REPLY, COLIBRI_SOAK_MIN (0),
# COLIBRI_RECALL (1), COLIBRI_ROUNDS (2; the last round is the one that is compared, the first warms the page cache).
set -euo pipefail

DISTRO="${1:-alma}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib.sh"
case "$DISTRO" in
    alma) NODE1="almanode1"; NODE2="almanode2" ;;
    *) echo "colibri is only provisioned on the alma nodes"; exit 2 ;;
esac

MODEL="${COLIBRI_MODEL:-/mnt/shared/qwen3-coder-30b}"
MIN_RATIO="${COLIBRI_MIN_RATIO:-0.6}"
MAX_RR="${COLIBRI_MAX_READ_REPLY:-2000}"
SOAK="${COLIBRI_SOAK_MIN:-0}"
RECALL="${COLIBRI_RECALL:-1}"
ROUNDS="${COLIBRI_ROUNDS:-2}"

auto_report_wrap "test-colibri" "$@"
init_cluster "$DISTRO"

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

stop_engine() {
    for n in "$NODE1" "$NODE2"; do
        run_on "$n" "sudo pkill -9 -f -- '^python3 ./coli serve'; sudo pkill -9 -f -- '/colibri/c/[q]wen36'; true" 2>/dev/null || true
    done
}
trap stop_engine EXIT INT TERM

echo "=== colibri engine migrated while serving (mattx#74) on ${DISTRO} cluster ==="
for n in "$NODE1" "$NODE2"; do
    run_on "$n" "test -x ~/colibri/c/coli -o -f ~/colibri/c/coli && test -d '$MODEL'" 2>/dev/null \
        || { fail "colibri: ~/colibri/c/coli or the model $MODEL missing on $n"; echo "Colibri Results: $PASS passed, $FAIL failed"; exit 1; }
done
NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes" 2>/dev/null | awk '/\(Local\)/{print $1}' || true)
[ -n "$NODE2_ID" ] || { fail "colibri: MattX not running on $NODE2"; echo "Colibri Results: $PASS passed, $FAIL failed"; exit 1; }
for n in "$NODE1" "$NODE2"; do
    run_on "$n" "echo 'balancer 0' | sudo tee /proc/mattx/admin >/dev/null; echo 'debug_mode 1' | sudo tee /proc/mattx/admin >/dev/null"
done
stop_engine
DMESG_CURSOR_1=$(dmesg_cursor "$NODE1"); DMESG_CURSOR_2=$(dmesg_cursor "$NODE2")
scp $SSH_OPTS -q "$SCRIPT_DIR/colibri-client.py" "$SSH_USER@$(node_ip "$NODE1"):colibri-client.py"

echo "--- starting colibri serve on $NODE1"
run_on "$NODE1" "cd ~/colibri/c; COLI_MMAP=1 COLI_MAP_EXPERTS=1 nohup python3 ./coli serve --model '$MODEL' --host 127.0.0.1 --port 8000 > ~/colibri-serve.log 2>&1 < /dev/null &"
UP=0
for _ in $(seq 1 90); do
    sleep 2
    run_on "$NODE1" "curl -s -m 3 http://127.0.0.1:8000/v1/models >/dev/null" 2>/dev/null && { UP=1; break; }
done
[ "$UP" = 1 ] && pass "colibri: gateway up on $NODE1" || { fail "colibri: gateway did not come up (see ~/colibri-serve.log on $NODE1)"; echo "Colibri Results: $PASS passed, $FAIL failed"; exit 1; }

# per-run results: "<prompt> <tps> <sha>" of the LAST round
last_round() { awk -v r="$1" '$1==("R" r) {split($5,t,"=");split($6,s,"=");print $2, t[2], s[2]}'; }
tot_tps() { awk '{s+=$2;n++} END{if(n)printf "%.3f", s/n; else print 0}'; }

echo "--- baseline (not migrated)"
BASE=$(run_on "$NODE1" "python3 -I ~/colibri-client.py $ROUNDS" 2>&1 | tee /dev/stderr | grep '^R' | last_round "$ROUNDS" || true)
BASE_TPS=$(echo "$BASE" | tot_tps)
[ "$(echo "$BASE" | wc -l)" -ge 3 ] && pass "colibri: baseline answers on $NODE1 (${BASE_TPS} tok/s)" || { fail "colibri: no baseline answers"; exit 1; }

echo "--- migrating the engine"
EPID=$(run_on "$NODE1" "pgrep -f '/colibri/c/[q]wen36' | head -1" 2>/dev/null || true)
[ -n "$EPID" ] || { fail "colibri: engine process not found on $NODE1"; exit 1; }
RR0=$(run_on "$NODE2" "sudo dmesg | grep -c 'Received READ_REPLY' || true" 2>/dev/null | tail -1)
do_migrate "colibri qwen36" "$EPID" "$NODE1" "$NODE2" "$NODE2_ID" || true
migration_landed "$EPID" "$NODE1" "$NODE2" "$NODE2_ID" 60 \
    && pass "colibri: kernel registered engine PID $EPID as migrated to node $NODE2_ID" \
    || fail "colibri: engine PID $EPID never registered as migrated (/proc/mattx/remote on $NODE1)"
HOSTED=0
for _ in $(seq 1 60); do
    sleep 5
    RSS=$(run_on "$NODE2" "ps -eo rss,cmd | grep '/colibri/c/qwen3[6]' | awk '{print \$1}' | head -1" 2>/dev/null | tail -1)
    [ "${RSS:-0}" -gt 4000000 ] && { HOSTED=1; break; }
done
[ "$HOSTED" = 1 ] && pass "colibri: engine hosted on $NODE2 (RSS ${RSS} kB)" || { fail "colibri: engine did not arrive on $NODE2"; exit 1; }
sleep 15

echo "--- asking the migrated engine"
MIG=$(run_on "$NODE1" "python3 -I ~/colibri-client.py $ROUNDS $SOAK" 2>&1 | tee /dev/stderr | grep '^R' | last_round "$ROUNDS" || true)
MIG_TPS=$(echo "$MIG" | tot_tps)
if [ "$(echo "$MIG" | wc -l)" -lt 3 ]; then
    fail "colibri: the migrated engine did not answer"
else
    [ "$(echo "$BASE" | awk '{print $1,$3}')" = "$(echo "$MIG" | awk '{print $1,$3}')" ] \
        && pass "colibri: all answers identical before and after the migration" \
        || fail "colibri: answers differ after the migration"
    RATIO=$(awk -v a="$MIG_TPS" -v b="$BASE_TPS" 'BEGIN{printf "%.2f", (b>0)?a/b:0}')
    awk -v r="$RATIO" -v m="$MIN_RATIO" 'BEGIN{exit !(r+0>=m+0)}' \
        && pass "colibri: migrated speed ${MIG_TPS} tok/s = ${RATIO} x baseline (>= ${MIN_RATIO})" \
        || fail "colibri: migrated speed ${MIG_TPS} tok/s = ${RATIO} x baseline, expected >= ${MIN_RATIO} (model fds still proxied?)"
fi
RR1=$(run_on "$NODE2" "sudo dmesg | grep -c 'Received READ_REPLY' || true" 2>/dev/null | tail -1)
RRN=$(( ${RR1:-0} - ${RR0:-0} ))
[ "$RRN" -le "$MAX_RR" ] && pass "colibri: $RRN READ_REPLY RPCs while serving (<= $MAX_RR)" || fail "colibri: $RRN READ_REPLY RPCs (> $MAX_RR): the model is read through the home node"
SPID=$(run_on "$NODE2" "pgrep -f '/colibri/c/[q]wen36' | head -1" 2>/dev/null || true)
NATIVE=$(run_on "$NODE2" "sudo ls -l /proc/$SPID/fd 2>/dev/null | grep -c '$MODEL' || true" 2>/dev/null | tail -1)
[ "${NATIVE:-0}" -gt 0 ] && pass "colibri: surrogate holds $NATIVE model files as real files (rebound)" || fail "colibri: no model file is a real file in the surrogate's fd table"

if [ "$RECALL" = 1 ]; then
    echo "--- recall home"
    mattx_migrate "$NODE1" "$EPID" home || true
    sleep 45
    REC=$(run_on "$NODE1" "python3 -I ~/colibri-client.py 1" 2>&1 | tee /dev/stderr | grep '^R' | last_round 1 || true)
    [ "$(echo "$REC" | wc -l)" -ge 3 ] && [ "$(echo "$BASE" | awk '{print $1,$3}')" = "$(echo "$REC" | awk '{print $1,$3}')" ] \
        && pass "colibri: answers identical after the recall home" || fail "colibri: no/different answers after the recall home"
fi

check_no_oops "$NODE1" "$DMESG_CURSOR_1" && pass "colibri: no oops on $NODE1"
check_no_oops "$NODE2" "$DMESG_CURSOR_2" && pass "colibri: no oops on $NODE2"
echo ""; echo "=============================="; echo "Colibri Results: $PASS passed, $FAIL failed"; echo "=============================="
[ "$FAIL" -eq 0 ]
