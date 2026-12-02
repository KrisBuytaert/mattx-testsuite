#!/bin/bash
# test-shmdt.sh <alma|deb|ubu|fed>
# shmdt() of an ordinary process (no migration) must succeed on a node with MattX loaded (mattx#84: EINVAL, which also
# tore a line of the dsmtest log and made dsm-1 report "got 99 entries" in mattx#70). scripts/shmdt.c is compiled on
# each node and run as variants: page touched / not touched, immediate / after a pause.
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
NODES="$NODE1 $NODE2"
auto_report_wrap "test-shmdt" "$@"
init_cluster "$DISTRO"
PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

echo "=== shmdt() of an ordinary process on ${DISTRO} nodes (mattx#84) ==="
for N in $NODES; do
    ssh $SSH_OPTS "$SSH_USER@$(node_ip "$N")" "cat > /tmp/shmdt.c" < "$SCRIPT_DIR/shmdt.c"
    if ! run_on "$N" "gcc -O1 -o /tmp/shmdt /tmp/shmdt.c" 2>&1; then fail "shmdt: gcc failed on $N"; continue; fi
    for V in "1 0" "0 0" "1 3"; do
        OUT=$(run_on "$N" "/tmp/shmdt $V; ipcrm -M 0x4D415499 2>/dev/null; true" 2>&1 | tail -1)
        case "$OUT" in
            *"shmdt=0"*) pass "shmdt on $N (touch/delay $V): $OUT" ;;
            *) fail "shmdt on $N (touch/delay $V): ${OUT:-no output} (mattx#84)" ;;
        esac
    done
done
echo ""
echo "=============================="
echo "Shmdt Results: $PASS passed, $FAIL failed"
echo "=============================="
[ "$FAIL" -eq 0 ]
