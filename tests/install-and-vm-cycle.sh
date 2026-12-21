#!/bin/bash
set -euo pipefail

# ============================================================
# Installer and VM cycle test
#
# Runs the installer and then takes the demo's VM through its
# whole cycle on this machine: a first run that builds the disk
# and the kernel, a command in the guest, a poweroff, and a
# second run that must use the same disk and kernel and whose
# Cloud Hypervisor is killed. After each step it checks what the
# step must have left on the host, and it stops at the first
# check that fails.
#
# The workflow .github/workflows/vm-cycle.yml runs this script on
# a GitHub runner. To run it by hand:
#
#   sudo tests/install-and-vm-cycle.sh
#
# The test creates the demo's VM directory and removes it at the
# end, so it refuses to run on a machine where that directory
# already exists.
# ============================================================

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="$REPO/install-cloud-hypervisor.sh"
DEMO="$REPO/cloud-hypervisor-demo-alpine.sh"

# The names and paths that cloud-hypervisor-demo-alpine.sh gives its VM.
CH="/usr/local/bin/cloud-hypervisor"
VM_DIR="/var/lib/cloud-hypervisor-data/test-alpine"
KERNEL="$VM_DIR/vmlinux"
CH_SOCK="$VM_DIR/ch-alpine.sock"
TAP_IF="ch-alpine"
NFT_TABLE="ch_nat"
SYSCTL_STATE_FILE="/run/cloud-hypervisor-demo-alpine.sysctl"
DEMO_LOCK="/run/cloud-hypervisor-demo-alpine.lock"
GUEST_IP="192.168.100.2"

step() {
    echo
    echo "=== $*"
}

fail() {
    echo
    echo "FAILED: $*" >&2
    exit 1
}

[[ "$EUID" -eq 0 ]] || fail "Run this test as root: sudo $0"

[[ ! -e "$VM_DIR" ]] \
    || fail "The demo's VM directory already exists ($VM_DIR). This test creates and removes that directory, so it does not run here."

# The demo runs its VM in the foreground with the guest's serial console on
# the terminal, and Cloud Hypervisor reads what is typed only from a
# terminal. `script` gives the demo a terminal of its own, so that the test
# can type into the guest where there is none, as on a GitHub runner.
command -v script >/dev/null 2>&1 \
    || fail "The command 'script' was not found. Debian has it in the package bsdutils."

# Without ping the test would fail only after the kernel build, with a
# message that blames the guest.
command -v ping >/dev/null 2>&1 \
    || fail "The command 'ping' was not found. Debian has it in the package iputils-ping."

# The test's files: the pipe that carries what the test types to the demo's
# terminal, and a copy of everything the demo and the guest print there.
WORK_DIR="$(mktemp -d)"
CONSOLE_IN="$WORK_DIR/console-input"
DEMO_OUTPUT="$WORK_DIR/demo-output"

# The process ID of `script` while a demo started by the test runs.
DEMO_PID=""

# Set when the test has started the demo, which creates the VM directory.
VM_DIR_CREATED=0

# The outbound interface whose forwarding setting the demo changes, and the
# value the setting had before the first run of the demo.
HOST_IF=""
FORWARDING_BEFORE=""

# Prints the process ID of the Cloud Hypervisor that runs the demo's VM, or
# nothing. The pattern names the binary's whole path, because the kernel
# keeps only the first 15 characters of a process name and the wrapper
# processes have the binary's path further back in their command lines.
vmm_pid() {
    pgrep -f "^$CH " | head -n1 || true
}

# Succeeds while the demo that the test started is running.
demo_is_running() {
    [[ -n "$DEMO_PID" ]] && kill -0 "$DEMO_PID" 2>/dev/null
}

# Succeeds when no process has the demo's lock. The demo takes the lock
# when it starts, and Cloud Hypervisor and the kernel build inherit it from
# the demo. A free lock therefore means that all three have ended.
demo_lock_is_free() {
    [[ ! -e "$DEMO_LOCK" ]] || flock -n "$DEMO_LOCK" true 2>/dev/null
}

# A test that fails or is interrupted leaves no running demo and no VM
# directory either: a demo that still runs is stopped, which makes it
# restore the host's network, and the VM directory that the test created is
# removed.
on_exit() {
    local status=$? pid _

    # A second signal must not end the handler before it has stopped the
    # demo.
    trap - EXIT
    trap '' HUP INT TERM
    set +e

    if [[ "$status" -ne 0 ]]; then
        step "The test failed. What the VM has on the host follows."
        ip -brief addr show "$TAP_IF" 2>&1
        nft list table ip "$NFT_TABLE" 2>&1 | head -n 12
        cat "$SYSCTL_STATE_FILE" 2>&1
        pgrep -a -f "^$CH " || echo "No Cloud Hypervisor process."
    fi

    if demo_is_running; then
        step "Stopping the test's demo"

        # The demo is the one child of `script` and leads a process group
        # that has every process it started, the kernel build and Cloud
        # Hypervisor among them. The signal goes to the whole group, because
        # the demo's shell acts on a signal only when the command it waits
        # for has ended. The demo then restores the host's network. A signal
        # to `script` would not do: `script` kills the demo's shell, which
        # then restores nothing.
        pid="$(pgrep -P "$DEMO_PID" | head -n1)"
        [[ -z "$pid" ]] || kill -TERM -- "-$pid" 2>/dev/null
        for _ in $(seq 1 30); do
            demo_is_running || break
            sleep 1
        done

        # A Cloud Hypervisor that has not ended by itself is killed, and
        # the demo ends with it.
        pid="$(vmm_pid)"
        [[ -z "$pid" ]] || kill -KILL "$pid"
        for _ in $(seq 1 30); do
            demo_is_running || break
            sleep 1
        done

        kill -KILL "$DEMO_PID" 2>/dev/null
        wait "$DEMO_PID" 2>/dev/null
    fi

    # A process that the demo started can outlast it for a moment: runuser
    # waits two seconds before it kills a command that a signal has not
    # ended. The test ends only when all of them are gone.
    for _ in $(seq 1 60); do
        demo_lock_is_free && break
        sleep 1
    done

    if [[ "$VM_DIR_CREATED" -eq 1 ]]; then
        step "Removing the test's VM directory"
        if demo_lock_is_free; then
            rm -rf -- "$VM_DIR"
        else
            echo "    A process of the demo is still running, so $VM_DIR is left in place." >&2
        fi
    fi

    exec 7>&-
    rm -rf -- "$WORK_DIR"
    exit "$status"
}

# A signal ends the test through exit. Without these traps the exit handler
# would see the status 0 after a signal and would not report a failure.
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs the command in $3 and after it once a second until it succeeds, and
# fails the test when it has not succeeded after $2 seconds. $1 says what
# the test is waiting for.
wait_for() {
    local what="$1" seconds="$2" _
    shift 2

    for _ in $(seq 1 "$seconds"); do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    fail "Waited $seconds seconds for $what."
}

# Prints the demo's output as plain lines. The terminal ends each line with
# a carriage return, and the guest's shell puts control sequences, which
# begin with an escape character, around what it prints. Both are removed.
demo_output() {
    tr -d '\r' < "$DEMO_OUTPUT" | sed 's/\x1b\[[?0-9;]*[a-zA-Z]//g'
}

# Succeeds when the demo's output has a line that is exactly $1. grep runs
# without -q in both functions, because with it grep ends at the first match,
# the commands before it in the pipeline then write to a closed pipe, and
# under pipefail the match counts as a failure.
demo_printed_line() {
    demo_output | grep -xF -- "$1" >/dev/null
}

# Succeeds when a line of the demo's output contains the text $1.
demo_printed() {
    demo_output | grep -F -- "$1" >/dev/null
}

# Starts the demo on a terminal of its own. Its output goes to the test's
# output and to DEMO_OUTPUT, which this call empties.
#
# Each run gets a pipe of its own, so that nothing typed for an earlier run
# reaches this one. The test opens the pipe for reading and writing on
# descriptor 7 and keeps it open while the demo runs: a pipe that is opened
# for writing only blocks until a reader opens it, and `script` would read
# an end of file whenever a writer closed it. The demo does not get that
# descriptor, because Cloud Hypervisor would keep the pipe open with it.
#
# `script` runs in a session of its own, so that Ctrl-C at the test's
# terminal reaches the test alone. The test's exit handler then stops the
# demo in a way that lets it restore the host's network, which `script`
# does not do when the signal reaches it.
start_demo() {
    exec 7>&-
    rm -f -- "$CONSOLE_IN"
    mkfifo "$CONSOLE_IN"
    exec 7<>"$CONSOLE_IN"

    # `script` empties the file only once it runs, and a check that came
    # before that would read the output of the run before.
    : > "$DEMO_OUTPUT"

    setsid script --quiet --flush --return --command "$(printf '%q' "$DEMO")" "$DEMO_OUTPUT" \
        < "$CONSOLE_IN" 7>&- &
    DEMO_PID=$!
}

# Waits until the demo that the test started has ended, fails the test after
# $1 seconds, and puts the demo's exit status in DEMO_STATUS.
DEMO_STATUS=""
wait_for_demo_end() {
    local seconds="$1" _

    for _ in $(seq 1 "$seconds"); do
        demo_is_running || break
        sleep 1
    done
    ! demo_is_running || fail "The demo was still running after $seconds seconds."

    DEMO_STATUS=0
    wait "$DEMO_PID" || DEMO_STATUS=$?
    DEMO_PID=""
}

# Waits until the demo has printed the line that it prints just before it
# starts Cloud Hypervisor, and fails the test after $1 seconds or when the
# demo ends before that.
wait_for_vm_start() {
    local seconds="$1" _

    for _ in $(seq 1 "$seconds"); do
        if demo_printed ' Starting the Alpine Linux VM'; then
            return 0
        fi
        if ! demo_is_running; then
            wait_for_demo_end 1
            fail "The demo ended with status $DEMO_STATUS before it started the VM."
        fi
        sleep 1
    done
    fail "The demo had not started the VM after $seconds seconds."
}

# Types the line $1 into the guest's serial console.
type_into_console() {
    demo_is_running || fail "The demo has ended, so there is no console to type into."
    printf '%s\n' "$1" >&7
}

# Types the command line $1 into the guest's serial console every 5 seconds
# until the guest has printed the line $2, and fails the test after $3
# seconds. The command is typed more than once because the guest's shell is
# not ready to read it for the first moments after start. $2 must differ
# from the text of $1, which the console prints back as it is typed.
guest_prints() {
    local command="$1" expected="$2" seconds="$3" second

    for second in $(seq 1 "$seconds"); do
        if demo_printed_line "$expected"; then
            return 0
        fi
        if (( second % 5 == 1 )); then
            type_into_console "$command"
        fi
        sleep 1
    done
    fail "The guest did not print '$expected' within $seconds seconds."
}

# Prints what a run of the demo puts on the host and what is still there,
# one thing on each line, and prints nothing when all of it is gone.
left_on_host() {
    if ip link show "$TAP_IF" >/dev/null 2>&1; then
        echo "the TAP interface $TAP_IF"
    fi
    if nft list table ip "$NFT_TABLE" >/dev/null 2>&1; then
        echo "the nftables table ip $NFT_TABLE"
    fi
    if [[ -e "$SYSCTL_STATE_FILE" ]]; then
        echo "the file $SYSCTL_STATE_FILE"
    fi
    if [[ -n "$HOST_IF" && "$(cat "/proc/sys/net/ipv4/conf/$HOST_IF/forwarding" 2>/dev/null)" != "$FORWARDING_BEFORE" ]]; then
        echo "a changed forwarding setting on $HOST_IF"
    fi
    if [[ -n "$(vmm_pid)" ]]; then
        echo "a Cloud Hypervisor process"
    fi
    if ! demo_lock_is_free; then
        echo "a process that has the demo's lock"
    fi
}

assert_host_clean() {
    local left

    left="$(left_on_host | paste -sd, | sed 's/,/, /g')"
    [[ -z "$left" ]] || fail "$1 left this on the host: $left"
    echo "    Nothing of the running VM is left on the host."
}

# ------------------------------------------------------------
# The host, for the log of a failed run
# ------------------------------------------------------------

step "Host"
echo "    Kernel: $(uname -r)"
echo "    Distribution: $(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')"
echo "    CPUs: $(nproc), virtualization flag: $(grep -m1 -owE 'vmx|svm' /proc/cpuinfo || echo none)"
echo "    /dev/kvm: $(ls -l /dev/kvm 2>&1)"
echo "    /dev/net/tun: $(ls -l /dev/net/tun 2>&1)"
echo "    Default route: $(ip -o route show default 2>/dev/null | head -n1)"
echo "    Compiler: $(gcc --version 2>/dev/null | head -n1 || echo "not installed yet")"
echo "    Docker: $(command -v docker >/dev/null 2>&1 && echo installed || echo "not installed")"
if command -v iptables >/dev/null 2>&1; then
    echo "    iptables FORWARD chain: $(iptables -S FORWARD 2>/dev/null | head -n1)"
fi

# ------------------------------------------------------------
# Installer
# ------------------------------------------------------------

step "Installer"
"$INSTALLER"

# The output is kept in a variable and searched there. In a pipeline, grep -q
# ends at the first match, and the installer would then be writing to a
# closed pipe.
step "Installer again, which must not download a second time"
output="$("$INSTALLER" 2>&1)" || { echo "$output"; fail "The second run of the installer failed."; }
echo "$output"
grep -qE 'Target version already installed|Installed version is newer' <<< "$output" \
    || fail "The second run of the installer did not report the release as installed."

# ------------------------------------------------------------
# VM cycle
# ------------------------------------------------------------

# The demo changes the forwarding setting of the interface that leads to the
# internet and must put the earlier value back. A host without such a route
# has no interface to check.
HOST_IF="$(
    ip route get 1.1.1.1 2>/dev/null \
        | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}' \
        || true
)"
if [[ -n "$HOST_IF" ]]; then
    FORWARDING_BEFORE="$(cat "/proc/sys/net/ipv4/conf/$HOST_IF/forwarding")"
fi

# The first run downloads Alpine, builds the disk and builds the guest
# kernel, which takes most of the test's time.
step "First run of the demo: it builds the disk and the kernel and starts the VM"
VM_DIR_CREATED=1
start_demo
wait_for_vm_start 2400
wait_for "the guest to answer ping" 60 ping -c1 -W1 "$GUEST_IP"
echo
echo "    The guest answers ping."

ip link show "$TAP_IF" >/dev/null 2>&1 || fail "The VM runs without the TAP interface $TAP_IF."
[[ -z "$HOST_IF" ]] || nft list table ip "$NFT_TABLE" >/dev/null 2>&1 \
    || fail "The VM runs without the nftables table ip $NFT_TABLE."
curl -fsS --max-time 10 --unix-socket "$CH_SOCK" http://localhost/api/v1/vmm.ping >/dev/null \
    || fail "Cloud Hypervisor does not answer on its API socket $CH_SOCK."
echo "    Cloud Hypervisor answers on its API socket."

# An answer to ping only shows that the guest's kernel is up. A command that
# the guest's shell runs shows that the system on the disk has booted and
# that the console works in both directions.
step "A command in the guest"
# shellcheck disable=SC2016 # the guest's shell expands the arithmetic
guest_prints 'echo "guest-shell-$((40 + 2))"' 'guest-shell-42' 120
echo
echo "    The guest's shell ran a command from the console."

# The second run reads this file back, which shows that it booted the disk
# of the first run.
type_into_console 'echo "written-in-the-first-run" > /root/cycle-test-file && sync'

# The guest's way out is reported and not required, because the firewall
# rules of other software on the host, such as Docker, can block it. A guest
# that is cut off needs some seconds to give up, and the poweroff that
# follows is read only after that, so both waits allow for it.
step "The guest's internet access (reported, not required)"
# shellcheck disable=SC2016 # the guest's shell expands the arithmetic
type_into_console 'wget -q -T 10 -O /dev/null http://dl-cdn.alpinelinux.org/alpine/MIRRORS.txt && echo "guest-internet-$((40 + 2))" || echo "guest-offline-$((40 + 2))"'
for _ in $(seq 1 45); do
    if demo_printed_line 'guest-internet-42' || demo_printed_line 'guest-offline-42'; then
        break
    fi
    sleep 1
done
echo
if demo_printed_line 'guest-internet-42'; then
    echo "    The guest reached http://dl-cdn.alpinelinux.org/."
else
    echo "    The guest did not reach http://dl-cdn.alpinelinux.org/."
fi

# The demo ends when the VM does, and its exit trap must take the TAP
# interface and the NAT table away and put the forwarding setting back.
step "poweroff in the guest"
type_into_console 'poweroff'
wait_for_demo_end 90
echo
[[ "$DEMO_STATUS" -eq 0 ]] || fail "The demo ended with status $DEMO_STATUS after the guest's poweroff."
assert_host_clean "The demo"

# The disk and the kernel are built once. A run that built either of them
# again would take minutes more and would lose what the guest has written.
# The kernel is compared by its inode and its modification time, which a
# build replaces. The demo's message is not used for that, because the demo prints
# another one when it cannot look up the latest kernel release.
step "Second run of the demo: it must use the disk and the kernel of the first run"
kernel_before="$(stat -c '%i %Y' "$KERNEL")"
start_demo
wait_for_vm_start 300
demo_printed 'Using the existing disk.' || fail "The second run did not use the existing disk."
[[ "$(stat -c '%i %Y' "$KERNEL")" == "$kernel_before" ]] \
    || fail "The second run built the kernel again."
wait_for "the guest to answer ping" 60 ping -c1 -W1 "$GUEST_IP"
guest_prints 'cat /root/cycle-test-file' 'written-in-the-first-run' 120
echo
echo "    The guest has the file that it wrote in the first run."

# A VM that is killed gives the demo no clean end, and the demo must restore
# the host all the same.
step "Cloud Hypervisor is killed"
pid="$(vmm_pid)"
[[ -n "$pid" ]] || fail "No Cloud Hypervisor process was found to kill."
kill -KILL "$pid"
wait_for_demo_end 60
echo
[[ "$DEMO_STATUS" -ne 0 ]] || fail "The demo ended with status 0 after its Cloud Hypervisor was killed."
echo "    The demo ended with status $DEMO_STATUS."
assert_host_clean "The demo, after its Cloud Hypervisor was killed,"

step "Removing the VM directory"
rm -rf -- "$VM_DIR"
VM_DIR_CREATED=0
"$CH" --version >/dev/null || fail "The installed Cloud Hypervisor does not run."
echo "    $VM_DIR is gone, and the installed Cloud Hypervisor is kept."

step "The installer and the VM cycle passed."
