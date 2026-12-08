#!/bin/bash
# test-manyfds.sh <alma|deb|ubu|fed>
# A process with MANYFDS_N (600) open regular files (fds 3..N+2, so far above 256), plus a dup2()'ed copy at fd 900 and an
# O_APPEND log at a high fd, is migrated to node2. Afterwards every sampled fd (low, around 256, high, the dup) must still
# read its own file via pread(), the log written through the high fd must keep growing on the home node, and a file opened
# after the migration must work. 0048a raised MAX_FDS to 1000: with MANYFDS_N below it everything must survive.
# Tunables: MANYFDS_N (600), MANYFDS_DUP (900, must be < MAX_FDS, "0" = no dup).
set -euo pipefail

DISTRO="${1:?Usage: $0 <alma|deb|ubu|fed>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib.sh"

case "$DISTRO" in
    alma) NODE1="almanode1"; NODE2="almanode2" ;;
    deb)  NODE1="debnode1";  NODE2="debnode2"  ;;
    ubu)  NODE1="ubunode1";  NODE2="ubunode2"  ;;
    fed)  NODE1="fednode1";  NODE2="fednode2"  ;;
esac
N="${MANYFDS_N:-600}"; DUPFD="${MANYFDS_DUP:-900}"

auto_report_wrap "test-manyfds" "$@"
init_cluster "$DISTRO"

PASS=0; FAIL=0
pass() { echo "[PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }
cleanup() {
    for n in "$NODE1" "$NODE2"; do run_on "$n" "sudo pkill -9 -f '[m]anyfds-prog.py' 2>/dev/null || true" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

echo "=== $N open files (fds > 256) across a migration on ${DISTRO} cluster ==="
if ! run_on "$NODE1" "command -v python3" >/dev/null 2>&1; then
    echo "SKIP: python3 not installed on $NODE1"
    echo ""; echo "=============================="; echo "ManyFds Results: 0 passed, 0 failed (skipped)"; echo "=============================="; exit 0
fi
NODE2_ID=$(run_on "$NODE2" "cat /proc/mattx/nodes" 2>/dev/null | awk '/\(Local\)/{print $1}' || true)
if [ -z "$NODE2_ID" ]; then fail "manyfds: MattX not running on $NODE2"; echo ""; echo "ManyFds Results: $PASS passed, $FAIL failed"; exit 1; fi
run_on "$NODE1" "echo 'balancer 0' | sudo tee /proc/mattx/admin > /dev/null"
run_on "$NODE2" "echo 'balancer 0' | sudo tee /proc/mattx/admin > /dev/null"
C1=$(dmesg_cursor "$NODE1"); C2=$(dmesg_cursor "$NODE2")

run_on "$NODE1" "cat > /tmp/manyfds-prog.py" <<'PY'
import os, sys, time, errno, resource
N = int(sys.argv[1]); DUP = int(sys.argv[2])
resource.setrlimit(resource.RLIMIT_NOFILE, (4096, 4096))
os.makedirs("/tmp/manyfds", exist_ok=True)
fds = {}
for i in range(N):
    p = "/tmp/manyfds/f%04d" % i
    with open(p, "w") as f: f.write("file-%04d" % i)
    fds[i] = os.open(p, os.O_RDONLY)
if DUP:
    os.dup2(fds[N - 1], DUP); fds["dup"] = DUP
log = os.open("/tmp/manyfds/log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_APPEND)
sys.stdout.write("OPEN lowest=%d highest=%d log=%d\n" % (fds[0], fds[N - 1], log)); sys.stdout.flush()
sample = sorted(set([0, 1, max(0, 253 - 3), max(0, 256 - 3), min(N - 1, 257 - 3), N // 2, N - 2, N - 1]))
tick = 0
while True:
    tick += 1
    bad = []
    for i in sample:
        try:
            got = os.pread(fds[i], 9, 0)
            if got != b"file-%04d" % i: bad.append("fd%d:%r" % (fds[i], got))
        except OSError as e: bad.append("fd%d:%s" % (fds[i], errno.errorcode.get(e.errno, e.errno)))
    if DUP:
        try:
            got = os.pread(DUP, 9, 0)
            if got != b"file-%04d" % (N - 1): bad.append("dup%d:%r" % (DUP, got))
        except OSError as e: bad.append("dup%d:%s" % (DUP, errno.errorcode.get(e.errno, e.errno)))
    try: os.write(log, b"tick %04d\n" % tick)
    except OSError as e: bad.append("log:%s" % errno.errorcode.get(e.errno, e.errno))
    try:
        nf = os.open("/tmp/manyfds/f0000", os.O_RDONLY); g = os.pread(nf, 9, 0); os.close(nf)
        if g != b"file-0000": bad.append("newopen:%r" % g)
    except OSError as e: bad.append("newopen:%s" % errno.errorcode.get(e.errno, e.errno))
    sys.stdout.write("%d %s\n" % (tick, "OK" if not bad else "BAD " + " ".join(bad))); sys.stdout.flush()
    time.sleep(1)
PY
run_on "$NODE1" "rm -rf /tmp/manyfds /tmp/manyfds.out; nohup python3 -u /tmp/manyfds-prog.py $N $DUPFD > /tmp/manyfds.out 2>&1 < /dev/null &" || true
sleep 8
PID=$(run_on "$NODE1" "pgrep -f '[m]anyfds-prog.py' | head -1" 2>/dev/null || true)
if [ -z "$PID" ]; then fail "manyfds: test program did not start"; run_on "$NODE1" "cat /tmp/manyfds.out" | sed 's/^/    /'; exit 1; fi
head1=$(run_on "$NODE1" "head -1 /tmp/manyfds.out"); echo "  $head1"
PRE=$(run_on "$NODE1" "wc -l < /tmp/manyfds.out" | tail -1)
PRELOG=$(run_on "$NODE1" "wc -l < /tmp/manyfds/log" | tail -1)
do_migrate "manyfds-prog.py" "$PID" "$NODE1" "$NODE2" "$NODE2_ID" || true
for _ in $(seq 1 60); do
    sleep 1
    [ "$(run_on "$NODE1" 'wc -l < /tmp/manyfds.out' 2>/dev/null | tail -1)" -ge $((PRE + 10)) ] && break
done
HOSTED=$(run_on "$NODE2" "pgrep -fc '[m]anyfds-prog.py' || true" 2>/dev/null | tail -1)
[ "${HOSTED:-0}" -gt 0 ] && pass "manyfds: process with $N open files hosted on $NODE2" || { fail "manyfds: migration did not happen (process still on $NODE1 or gone); the checks below would prove nothing"; exit 1; }

OUT=$(run_on "$NODE1" "cat /tmp/manyfds.out")
POSTLINES=$(echo "$OUT" | tail -n +$((PRE + 1)))
NPOST=$(echo "$POSTLINES" | grep -c '^[0-9]' || true)
BAD=$(echo "$OUT" | grep -c ' BAD ' || true)
if [ "$NPOST" -ge 8 ] && [ "$BAD" -eq 0 ]; then pass "manyfds: all sampled fds (low, ~256, high, dup $DUPFD) read their own file after the migration ($NPOST ticks, 0 bad)"
else fail "manyfds: after the migration $NPOST ticks, $BAD bad ticks"; echo "$OUT" | grep ' BAD ' | head -3 | sed 's/^/    /'; fi
LOGN=$(run_on "$NODE1" "wc -l < /tmp/manyfds/log" | tail -1)
LOGOK=$(run_on "$NODE1" "awk '{n++; if (\$2+0 != n) bad=1} END{print bad?\"bad\":\"ok\"}' /tmp/manyfds/log")
if [ "$LOGN" -ge $((PRELOG + 8)) ] && [ "$LOGOK" = ok ]; then pass "manyfds: O_APPEND log at a high fd keeps growing on the home node in order ($PRELOG -> $LOGN lines)"
else fail "manyfds: log through the high fd stalled or overwritten ($PRELOG -> $LOGN lines, order $LOGOK)"; fi

cleanup
check_no_oops "$NODE1" "$C1" && pass "manyfds: no oops on $NODE1"
check_no_oops "$NODE2" "$C2" && pass "manyfds: no oops on $NODE2"
echo ""; echo "=============================="; echo "ManyFds Results: $PASS passed, $FAIL failed"; echo "=============================="
[ "$FAIL" -eq 0 ]
