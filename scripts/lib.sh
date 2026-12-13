#!/bin/bash
# Shared SSH/rsync helpers. Source this, then call init_cluster <alma|deb>.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$SCRIPT_DIR/.."
KEYS_DIR="$TEST_DIR/keys"
SSH_KEY="$KEYS_DIR/mattx_test"
SSH_USER="mattx"
SSH_OPTS="-i $SSH_KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o LogLevel=ERROR"

node_ip() {
    case "$1" in
        almanode1) echo "192.168.100.11" ;;
        almanode2) echo "192.168.100.12" ;;
        almanode3) echo "192.168.100.13" ;;
        debnode1)  echo "192.168.100.21" ;;
        debnode2)  echo "192.168.100.22" ;;
        ubunode1)  echo "192.168.100.31" ;;
        ubunode2)  echo "192.168.100.32" ;;
        fednode1)  echo "192.168.100.41" ;;
        fednode2)  echo "192.168.100.42" ;;
        *) echo "ERROR: unknown node '$1'" >&2; exit 1 ;;
    esac
}

run_on() {
    local node="$1"; shift
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$SSH_USER@$(node_ip "$node")" "$@"
}



# All distro clusters share the 192.168.100.0/24 network and MattX discovers peers by multicast beacon, so the
# Ubuntu and Debian clusters get their own multicast group and port: their nodes must never join (or show up in)
# the AlmaLinux cluster the CI runs, and vice versa. AlmaLinux keeps the defaults.
mattx_discovery_isolation() {
    local distro="$1" node="$2" grp="" port=""
    case "$distro" in
        ubu) grp=239.0.0.2; port=7235 ;;
        deb) grp=239.0.0.3; port=7245 ;;
        fed) grp=239.0.0.4; port=7255 ;;
        *)   return 0 ;;
    esac
    run_on "$node" "sudo sed -i 's|^MULTICAST_GROUP=.*|MULTICAST_GROUP=$grp|; s|^PORT=.*|PORT=$port|' /etc/mattx.conf"
}

rsync_to() {
    local src="$1" node="$2" dst="$3"
    # shellcheck disable=SC2086
    rsync -az --delete -e "ssh $SSH_OPTS" "$src" "$SSH_USER@$(node_ip "$node"):$dst"
}

rsync_from() {
    local node="$1" src="$2" dst="$3"
    # shellcheck disable=SC2086
    rsync -az -e "ssh $SSH_OPTS" "$SSH_USER@$(node_ip "$node"):$src" "$dst"
}

wait_for_ssh() {
    local node="$1"
    local ip
    ip="$(node_ip "$node")"
    echo "[wait] waiting for SSH on $node ($ip) ..."
    local i=0
    # shellcheck disable=SC2086
    until ssh $SSH_OPTS "$SSH_USER@$ip" true 2>/dev/null; do
        sleep 5
        i=$((i+1))
        [ "$i" -lt 180 ] || { echo "[error] SSH timeout on $node after 15 min"; exit 1; }
    done
    echo "[wait] $node ready"
}

# Wait until a node stops accepting SSH connections (i.e. has actually gone down).
# Use this immediately after issuing a reboot, before calling wait_for_ssh,
# to avoid a race where the node is still up when we start polling.
wait_for_ssh_down() {
    local node="$1"
    local ip
    ip="$(node_ip "$node")"
    echo "[wait] waiting for $node ($ip) to go offline..."
    local i=0
    # shellcheck disable=SC2086
    while ssh $SSH_OPTS "$SSH_USER@$ip" true 2>/dev/null; do
        sleep 3
        i=$((i+1))
        [ "$i" -lt 40 ] || break  # 2 min max; if it never went down, proceed anyway
    done
    echo "[wait] $node is offline"
}

# Migration entry point used by every EESSI/GROMACS/chain test. Two
# interchangeable tools exist for the exact same underlying kernel
# operation, selected via MATTX_TOOL (default: raw, preserving this suite's
# original behavior):
#   - raw:         echo 'migrate <pid> <target>' | sudo tee /proc/mattx/admin
#                  (what every script here used exclusively until this was
#                  added -- no safety checks of its own, just a straight
#                  write into the kernel's admin interface)
#   - mattx-admin: the upstream CLI (bin/mattx-admin in the main mattx
#                  repo, already deployed to every test node at
#                  /usr/local/bin/mattx-admin by deploy-mattx.sh). It adds
#                  checks raw does not have -- notably, it refuses a direct
#                  remote-to-remote hop ("already migrated to node X,
#                  please migrate it 'home' first") instead of silently
#                  attempting it. See the chain-migration "Known bug" note
#                  in README.md for why that refusal matters: raw lets the
#                  unsupported hop through, and it corrupts state instead
#                  of failing cleanly.
# $target is a numeric node id, "home", or "best" -- both tools accept the
# same vocabulary. Returns mattx-admin's exit code (0 on success, non-zero
# if it refused); raw's write always "succeeds" from the shell's point of
# view even when the underlying migration can't actually work.
mattx_migrate() {
    local node="$1" pid="$2" target="$3"
    case "${MATTX_TOOL:-raw}" in
        raw)
            run_on "$node" "echo 'migrate ${pid} ${target}' | sudo tee /proc/mattx/admin > /dev/null"
            ;;
        mattx-admin)
            # Full path: sudo's secure_path doesn't include /usr/local/bin.
            run_on "$node" "sudo /usr/local/bin/mattx-admin migrate ${pid} ${target}"
            ;;
        *)
            echo "ERROR: unknown MATTX_TOOL '${MATTX_TOOL}' (want 'raw' or 'mattx-admin')" >&2
            exit 1
            ;;
    esac
}

# Human-readable label for whichever tool mattx_migrate() is currently
# using, for status lines ("command: ... (via $MATTX_TOOL_LABEL)").
mattx_tool_label() {
    case "${MATTX_TOOL:-raw}" in
        raw)         echo "raw /proc/mattx/admin" ;;
        mattx-admin) echo "mattx-admin CLI" ;;
        *)           echo "${MATTX_TOOL:-raw}" ;;
    esac
}

init_cluster() {
    local distro="$1"
    case "$distro" in
        alma|deb|ubu|fed) ;;
        *) echo "ERROR: unknown distro '$distro'" >&2; exit 1 ;;
    esac
    [ -f "$SSH_KEY" ] || {
        echo "ERROR: SSH key $SSH_KEY not found — run: make keys" >&2
        exit 1
    }
}

check_prereqs() {
    local ok=1
    for cmd in virsh virt-install qemu-img rsync ssh curl; do
        command -v "$cmd" &>/dev/null || { echo "ERROR: '$cmd' not found" >&2; ok=0; }
    done
    { command -v cloud-localds || command -v genisoimage || command -v mkisofs; } \
        >/dev/null 2>&1 || {
        echo "ERROR: need cloud-localds, genisoimage, or mkisofs for seed ISOs" >&2
        ok=0
    }
    [ "$ok" -eq 1 ]
}

# Give every test script a full, timestamped transcript on disk (reports/,
# gitignored) in addition to whatever the caller sees on stdout — so a
# failing run can be handed back by report filename instead of pasted
# output. Call as the first thing after TEST_DIR/DISTRO are known:
#     auto_report_wrap "run-tests" "$@"
# Re-execs the script once through `tee`, guarded by REPORT_ACTIVE to avoid
# recursing forever; the child (real test run) inherits the guard and runs
# normally, its combined stdout+stderr streamed live and captured to file.
# Numeric per-node "cursor" into the kernel ring buffer (seconds of uptime
# at capture time), for scoping a later oops/BUG scan to only what's new
# since this test run started. Without it, a pre-existing oops from an
# earlier session (or an earlier test in the same run) makes every
# subsequent check report a false "kernel oops" forever; conversely, ring
# buffer rotation under load could scroll a genuinely new oops out of a
# fixed `tail -N` before it's ever seen.
dmesg_cursor() {
    local node="$1"
    run_on "$node" "cat /proc/uptime | awk '{print \$1}'" 2>/dev/null || echo 0
}

# True (exit 0) if no Oops/BUG line in dmesg on $node has a timestamp newer
# than $cursor (a value previously captured via dmesg_cursor on that node).
#
# The timestamp extraction below MUST use a regex match on the whole line,
# not `$1` after default awk field-splitting. dmesg right-pads the number
# inside the brackets for column alignment -- e.g. "[  921.895536]" -- and
# whitespace is itself a field separator, so `$1` silently ends up being
# just "[" for any uptime under ~10000s (i.e. under ~2.7 hours, which is
# every single test run against a freshly booted/rebooted node). That
# collapses `ts` to 0 after stripping brackets, and `0 > cursor` is false
# for any positive cursor -- so this check always reported "no new oops"
# regardless of whether one actually occurred. Confirmed live: a real,
# freshly-logged line ("Network send failed! (ret: -32)") at uptime 921s
# was silently dropped by the old `$1`-based version. Match the bracketed
# span directly instead so column padding can't break the comparison.
no_new_oops() {
    local node="$1" cursor="$2"
    ! run_on "$node" "sudo dmesg" 2>/dev/null | awk -v c="$cursor" '
        match($0, /^\[[ 0-9.]+\]/) {
            ts = substr($0, RSTART + 1, RLENGTH - 2)
            gsub(/ /, "", ts)
            if ((ts + 0) > (c + 0)) print
        }
    ' | grep -q "Oops\|BUG: unable to handle\|kernel BUG\|------------\[ cut here \]\|general protection fault"
    # "cut here" = a kernel WARN_ON/WARNING with a stack trace. pytorch-4 returned a process whose pages failed to
    # inject (WARNING in handle_mm_fault, called from handle_page_transfer) and this check said "no oops".
}

# Printed automatically when a test fails, ahead of that test's own
# repro_testN() block -- gives a reviewer the env vars needed to replay the
# repro_testN() commands by hand.
repro_setup() {
    cat <<'SETUP'

  To reproduce manually, set these in your shell first:
    export MATTX_KEY="<path-to-test>/keys/mattx_test"
    # AlmaLinux: N1=192.168.100.11  N2=192.168.100.12
    # Debian:    N1=192.168.100.21  N2=192.168.100.22
    export N1=192.168.100.11
    export N2=192.168.100.12
    export SSH="ssh -i $MATTX_KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null mattx@"
    export N2_ID=$($SSH${N2} 'cat /proc/mattx/nodes' | awk '/\(Local\)/{print $1}')
SETUP
}

# Print ps evidence for a process pattern on one node. We search by pattern
# rather than by the home-node PID: mattx-stub is a distinct process spawned
# locally on the remote node via call_usermodehelper, so it gets its own
# kernel-assigned PID there — the original home PID has no reason to exist
# as a process on the remote node at all, so `ps -p <home-pid>` on the
# Surrogate's node reliably (and misleadingly) finds nothing.
# The exact remote command is echoed first so the evidence is self-proving:
# a reviewer can see which host it ran on and what was asked, not just the
# result.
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

# Announce and execute a migration.
# $6 (actual_from) is optional and only needed for the "home" recall path,
# where the admin command must be issued on the home node ($from) but the
# job is actually currently running somewhere else -- without it, the log
# misleadingly shows "from: home_node to: home_node" for a migration that's
# really coming from wherever the job currently lives. Defaults to $from
# (the ordinary forward-migration case, where they're the same node).
do_migrate() {
    local name="$1" pid="$2" from="$3" to="$4" to_id="$5" actual_from="${6:-$3}"
    echo ""
    echo "  ─────────────────────────────────────────────────────"
    echo "  Starting migration of $name [PID $pid]"
    echo "    from : $actual_from ($(node_ip "$actual_from"))"
    echo "    to   : $to   ($(node_ip "$to"))  [node ID $to_id]"
    if [ "$from" != "$actual_from" ]; then
        echo "    (admin command issued on $from, the home node -- not on $actual_from, where the job actually is)"
    fi
    echo "    tool : $(mattx_tool_label)   (run on $from)"
    echo "  ─────────────────────────────────────────────────────"
    mattx_migrate "$from" "$pid" "$to_id"
}

# Wraps no_new_oops() with a fail() call on the caller's own PASS/FAIL
# counters -- the calling script must define pass()/fail() itself (every
# script that uses this does). Returns the same boolean as no_new_oops()
# so `check_no_oops ... && pass "..."` still works.
check_no_oops() {
    local node="$1" cursor="$2"
    if ! no_new_oops "$node" "$cursor"; then
        fail "kernel oops on $node"
        return 1
    fi
    return 0
}

# STAT field of the first process matching pattern on this node, or empty
# if no matching process exists at all. Distinguishes "gone" from "present
# but frozen" -- ps aux | grep can't, which silently produced false-positive
# PASSes before this check existed (see mattx#8 for a case that hid behind
# exactly this gap).
process_stat() {
    # Sample 8x over ~2s: a Surrogate briefly enters STAT=T during wormhole
    # RPCs (~1/3 of single samples), so one sample reports a healthy job as
    # stopped. Report the first non-T/Z state seen, else the first state.
    local pattern="$1" node="$2"
    run_on "$node" "for i in 1 2 3 4 5 6 7 8; do ps -eo stat,cmd --no-headers | grep -iE -- '$pattern' | grep -v grep | awk '{print \$1}' | head -1; sleep 0.25; done | awk 'NF{ if (\$1 !~ /^[TZ]/) {print; found=1; exit} else if (!first) first=\$1 } END{ if (!found && first) print first }'" 2>/dev/null
}

# Poll (up to $3 s, default 120) until a process matching pattern is actually
# executing on node. A fixed sleep after `migrate` is wrong: the page pump of
# a big process (~150-230k pages) takes 6-11s depending on load.
wait_running() {
    local pattern="$1" node="$2" max="${3:-120}" i
    for ((i = 0; i < max; i += 2)); do
        is_actually_running "$pattern" "$node" && return 0
        sleep 2
    done
    return 1
}

# Did the migration of $pid really land? Authoritative kernel state, not ps:
#   home node   /proc/mattx/remote  lists "orig_pid:target_node_id"
#   target node /proc/mattx/guests  lists "local_pid:home_node_id"
# A `migrate` write to /proc/mattx/admin "succeeds" from the shell even when the
# kernel refuses (e.g. MAX_VMAS, bad pid), so the exit status proves nothing.
# Usage: migration_landed <pid> <home-node> <target-node> <target-node-id> [max-seconds=30]
# Returns 0 once both sides agree, 1 on timeout.
# Is <pid> back home on <node>: alive (not stopped/zombie, i.e. not a frozen Deputy) and no longer listed as migrated away
# in /proc/mattx/remote? `ps aux | grep migtest` also matches the Manager and a Deputy stuck in T.
process_home() {
    local node="$1" pid="$2" st
    st=$(run_on "$node" "ps -o stat= -p ${pid} 2>/dev/null | head -1" 2>/dev/null | tr -d ' ') || true
    [ -n "$st" ] && [[ "$st" != T* && "$st" != Z* ]] || return 1
    ! run_on "$node" "grep -q '^${pid}:' /proc/mattx/remote" 2>/dev/null
}

# how_it_died <node>... -- after a "process is gone/not home" failure: what the kernel says about a process that
# died around a recall (MattX blackbox "dies: wait status", segfault lines, funeral notices). Evidence for a bug report.
how_it_died() {
    local n
    for n in "$@"; do
        echo "  --- $n: kernel notes on a process that died (BLACKBOX/segfault/FUNERAL/signal), last 12 ---"
        run_on "$n" "sudo dmesg | grep -E 'BLACKBOX.*(dies|signal [0-9]+ raised)|segfault|FUNERAL|general protection|Oops|BUG:' | tail -12 | cut -c1-260" 2>/dev/null | sed 's/^/    /' || true
    done
}

migration_landed() {
    local pid="$1" home="$2" target="$3" tid="$4" max="${5:-30}" i
    for ((i = 0; i < max; i += 2)); do
        if run_on "$home" "grep -qx '${pid}:${tid}' /proc/mattx/remote" 2>/dev/null \
           && run_on "$target" "grep -q . /proc/mattx/guests" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# node_boot_id <node> -- changes when the node rebooted (a kernel crash/panic during a migration looks like "ssh refused").
node_boot_id() { run_on "$1" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null | tail -1; }

# node_crashed <node> <boot-id-before> -- waits up to 150 s for the node to answer again; returns 0 (and says so in the
# report) if it rebooted since <boot-id-before>, i.e. the test took the node down. Prints uptime and the newest kdump.
node_crashed() {
    local node="$1" before="$2" now="" i
    for ((i = 0; i < 150; i += 5)); do
        now=$(node_boot_id "$node"); [ -n "$now" ] && break; sleep 5
    done
    if [ -z "$now" ]; then
        echo "  >>> $node did not come back within 150 s (crashed/hung)"; return 0
    fi
    [ "$now" != "$before" ] || return 1
    echo "  >>> $node REBOOTED during the test (boot id changed; up since $(run_on "$node" 'uptime -s' 2>/dev/null | tail -1))"
    echo "  newest kdump on $node: $(run_on "$node" 'sudo ls -1t /var/crash 2>/dev/null | head -1' 2>/dev/null | tail -1) (none newer than the run = no dump was written)"
    return 0
}

# capture_stuck <node> <pgrep -f pattern> [secs] [dmesg-cursor] -- evidence for a process that is stuck or did not
# come back (mattx#88: the return injection logs a WARNING and the process never runs again). Prints into the
# report: per-thread state/wchan/syscall/kernel stack, a few seconds of `strace -f -p` (installed on demand if
# the node lacks it; the /proc view prints either way) and the kernel WARNING/BUG blocks (with call traces)
# newer than the cursor (a dmesg_cursor value). Never fails the caller.
capture_stuck() {
    local node="$1" pattern="$2" secs="${3:-8}" cur="${4:-}"
    echo "  --- stuck-process evidence on $node (pattern '$pattern') ---"
    # bracket the first character so pgrep -f does not match the helper shell's own command line
    run_on "$node" "bash -s -- '[${pattern:0:1}]${pattern:1}' '$secs'" <<'REMOTE' 2>&1 | head -260 || true
pat="$1"; secs="$2"
pids=$(pgrep -f -- "$pat" | head -4)
[ -n "$pids" ] || { echo "  (no process matching on this node)"; exit 0; }
for p in $pids; do
    echo "  pid $p: $(tr '\0' ' ' </proc/$p/cmdline | cut -c1-110)"
    for t in /proc/$p/task/*; do
        echo "    tid ${t##*/} $(cut -d' ' -f3 $t/stat) wchan=$(cat $t/wchan 2>/dev/null) syscall=$(sudo cat $t/syscall 2>/dev/null | cut -c1-60)"
        sudo cat $t/stack 2>/dev/null | head -8 | sed 's/^/        /'
    done
done
command -v strace >/dev/null || sudo timeout 90 dnf -y -q install strace >/dev/null 2>&1 \
    || sudo timeout 90 apt-get -y -qq install strace >/dev/null 2>&1 || true
if command -v strace >/dev/null; then
    out=/tmp/stuck-strace.$$
    sudo timeout "$secs" strace -f -tt -s 80 -o "$out" -p "$(echo $pids | tr ' ' ',')" >/dev/null 2>&1 || true
    echo "  strace -f -tt of ${secs}s: $(wc -l < $out 2>/dev/null) lines (first 60, last 40)"
    { head -60 "$out"; echo "    [...]"; tail -40 "$out"; } 2>/dev/null | sed 's/^/    /' | cut -c1-200
    sudo rm -f "$out"
else
    echo "  (no strace on this node and it could not be installed)"
fi
REMOTE
    if [ -n "$cur" ]; then
        echo "  kernel WARNING/BUG blocks on $node since the run started:"
        run_on "$node" "sudo dmesg" 2>/dev/null | awk -v c="$cur" '
            match($0, /^\[[ 0-9.]+\]/) { ts = substr($0, RSTART + 1, RLENGTH - 2); gsub(/ /, "", ts); on = ((ts + 0) > (c + 0)) }
            on' | grep -B1 -A22 -E 'WARNING:|BUG:|Oops|general protection' | head -90 | cut -c1-200 | sed 's/^/    /' || true
    fi
}

# Is a process matching pattern actually EXECUTING on this node (STAT other
# than T=stopped or Z=zombie), as opposed to merely PRESENT?
is_actually_running() {
    local pattern="$1" node="$2"
    local stat; stat="$(process_stat "$pattern" "$node")"
    [ -n "$stat" ] && [[ "$stat" != T* && "$stat" != Z* ]]
}

# Prints the exact mattx git commit and each node's running kernel at the
# top of every report, so a report file is self-contained evidence of what
# it was actually run against -- without this, a report from a session
# investigating a version-dependent bug (see mattx#16/#17) can't be told
# apart from one that isn't, after the fact.
# NODE1/NODE2 (and DISTRO) are already in scope from the calling script by
# the time auto_report_wrap() runs -- see its case statement.
print_version_banner() {
    echo "=============================="
    echo "mattx commit: $(run_on "$NODE1" "cat ~/mattx/.mattx-commit 2>/dev/null || (cd ~/mattx && git rev-parse HEAD 2>/dev/null)" || echo "unknown")"
    echo "mattx source: $(run_on "$NODE1" "cat ~/mattx/.mattx-source 2>/dev/null" || echo "unknown")"
    echo "$NODE1 kernel: $(run_on "$NODE1" "uname -r" 2>/dev/null || echo "unknown")"
    # The guest glibc matters for anything signal/thread related (e.g. pthread_cancel's si_pid check, mattx#9),
    # so a change of it between two runs must be visible in the report.
    echo "$NODE1 glibc: $(run_on "$NODE1" "ldd --version 2>/dev/null | head -1 | sed 's/.* //'; rpm -q glibc 2>/dev/null | head -1 | tr '\n' ' '" 2>/dev/null | tr '\n' ' ' || echo "unknown")"
    if [ -n "${NODE2:-}" ]; then
        echo "$NODE2 kernel: $(run_on "$NODE2" "uname -r" 2>/dev/null || echo "unknown")"
    fi
    if [ -n "${NODE3:-}" ]; then
        echo "$NODE3 kernel: $(run_on "$NODE3" "uname -r" 2>/dev/null || echo "unknown")"
    fi
    local rc=0 n
    for n in "$NODE1" ${NODE2:-} ${NODE3:-}; do
        check_module_identity "$n" || rc=1
    done
    echo "=============================="
    return "$rc"
}

# Does the loaded mattx.ko on a node match the one built on node1 (the tree deploy-mattx.sh copies out), and
# is the commit label complete? Prints one "mattx module" line for the report banner. Returns 1 on a
# MISMATCH or a BUILD-INCOMPLETE label, because every result after that would be about other code than the
# banner names. Not loaded / no build to compare is only reported. SKIP_IDENTITY_CHECK=1 turns the failure off.
check_module_identity() {
    local node="$1" loaded built label
    loaded="$(run_on "$node" "cat /sys/module/mattx/srcversion 2>/dev/null" 2>/dev/null || true)"
    built="$(run_on "$node" "modinfo -F srcversion ~/mattx/mattx.ko 2>/dev/null" 2>/dev/null || true)"
    label="$(run_on "$NODE1" "cat ~/mattx/.mattx-commit 2>/dev/null" 2>/dev/null || true)"
    case "$node:$label" in
        "$NODE1":BUILD-INCOMPLETE*)
            echo "[FAIL] identity: the build on $NODE1 did not finish ($label): the nodes do not run what the label says"
            [ -n "${SKIP_IDENTITY_CHECK:-}" ] || return 1 ;;
    esac
    if [ -z "$loaded" ]; then
        echo "mattx module on $node: not loaded"
    elif [ -z "$built" ]; then
        echo "mattx module on $node: loaded $loaded (no built mattx.ko to compare)"
    elif [ "$loaded" = "$built" ]; then
        echo "mattx module on $node: loaded $loaded = built $built (OK)"
    else
        echo "mattx module on $node: loaded $loaded, built $built (MISMATCH)"
        echo "[FAIL] identity: $node runs a different mattx.ko than the one built from ${label:-?}"
        [ -n "${SKIP_IDENTITY_CHECK:-}" ] || return 1
    fi
    return 0
}

auto_report_wrap() {
    local label="$1"; shift
    if [ -n "${REPORT_ACTIVE:-}" ]; then
        print_version_banner || exit 1
        return 0
    fi

    local reports_dir="$TEST_DIR/reports"
    mkdir -p "$reports_dir"
    local report_file="$reports_dir/${label}-${DISTRO}-$(date +%Y%m%d-%H%M%S).txt"

    echo "[report] full transcript: $report_file"
    export REPORT_ACTIVE=1
    local rc=0
    # <report>.times: epoch<TAB>line for every [PASS]/[FAIL], so report-to-json.py can give each
    # check a timestamp and a duration (the transcript itself carries no timing).
    local times_file="${report_file%.txt}.times"
    : > "$times_file"
    "$0" "$@" 2>&1 | tee "$report_file" | while IFS= read -r _line; do
        printf '%s\n' "$_line"
        case "$_line" in
            "[PASS]"*|"[FAIL]"*) printf '%s\t%s\n' "$(date +%s.%N)" "$_line" >> "$times_file" ;;
        esac
    done || rc=$?
    echo ""
    echo "Full report: $report_file"
    # machine-readable twin of the transcript (consumed by the Pages site and emit-cdevents.py)
    "$SCRIPT_DIR/report-to-json.py" "$report_file" >/dev/null \
        && echo "[report] ${report_file%.txt}.json written" \
        || echo "[report] WARNING: json conversion failed" >&2

    # Best-effort: keep run-summary.md/html current after every run so it
    # never needs a separate `make report-table` to catch up. Failure here
    # must not mask the test run's own pass/fail result.
    "$SCRIPT_DIR/report-table.py" --format both --out "$reports_dir/run-summary" \
        && echo "[report] run-summary.md/html updated" \
        || echo "[report] WARNING: run-summary regeneration failed" >&2

    exit "$rc"
}
