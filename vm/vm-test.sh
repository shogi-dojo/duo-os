#!/usr/bin/env bash
# vm-test: boot duo-vm headless and check the parts the emulator covers.
#
#   vm/vm-test.sh            (make vm-test)
#
# Checks, over ssh (duo@127.0.0.1:$DUO_VM_SSH) and the device simulator:
#   1. duo-wc is up and drives both panels (outputs DSI-1 and DSI-2, each in
#      the panel's mode, 1344x1892)
#   2. a posture from duo-simctl reaches the compositor (its pose changes)
#   3. Waydroid can run: the tool and the kernel's binder; with
#      DUO_VM_WAYDROID=1 also its container service (needs Android set up in
#      the VM first: it is installed on demand, android/)
# Screenshots of both panels go to $RUN/test-DSI-*.png. duo-vm is powered off
# at the end unless DUO_VM_KEEP=1 (or it was already running).
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
RUN=${DUO_VM_RUN:-/tmp/duo-vm}
SSH_PORT=${DUO_VM_SSH:-2222}
BOOT_TIMEOUT=${DUO_VM_BOOT_TIMEOUT:-240}
SIMCTL=${SIMCTL:-$R/out-host/duo-simctl}
export DUO_SIM_SOCK=$RUN/sim.sock

ssh_vm() {
    ssh -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        duo@127.0.0.1 "$@"
}

# One read request on duo-wc's own socket (the session user's: duo).
wcreq() {
    ssh_vm python3 -I - "$1" <<'EOF'
import json, socket, sys
s = socket.socket(socket.AF_UNIX)
s.connect("/run/duo-wc/duo-wc.sock")
s.sendall((json.dumps({"request": sys.argv[1]}) + "\n").encode())
buf = b""
while b"\n" not in buf:
    chunk = s.recv(65536)
    if not chunk:
        sys.exit("duo-wc closed the connection")
    buf += chunk
print(buf.split(b"\n", 1)[0].decode())
EOF
}

field() {  # field <python expression on r> < json
    python3 -I -c "import json,sys; r=json.load(sys.stdin); r=r.get('ok', r); print($1)"
}

fails=0
pass() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

[ -x "$SIMCTL" ] || make -C "$R" simctl >/dev/null

started=0
if [ -S "$RUN/qmp.sock" ] && ssh_vm true 2>/dev/null; then
    echo "duo-vm already running: using it"
else
    "$R/vm/duo-vm.sh" headless
    started=1
fi
cleanup() {
    if [ "$started" = 1 ] && [ "${DUO_VM_KEEP:-0}" != 1 ]; then
        "$R/vm/duo-vm.sh" stop || true
    fi
}
trap cleanup EXIT

echo "waiting for ssh (up to ${BOOT_TIMEOUT}s)"
t=$SECONDS
until ssh_vm true 2>/dev/null; do
    if [ $((SECONDS - t)) -ge "$BOOT_TIMEOUT" ]; then
        echo "FAIL no ssh after ${BOOT_TIMEOUT}s; console: $RUN/console.log"
        tail -20 "$RUN/console.log" 2>/dev/null || true
        exit 1
    fi
    sleep 3
done
echo "ssh up after $((SECONDS - t))s"

# 1. The compositor and both panels (it may still be starting).
outputs=
for _ in $(seq 30); do
    outputs=$(wcreq get_outputs 2>/dev/null | field "' '.join(sorted('%s:%sx%s' % (o['name'], o['mode']['w'], o['mode']['h']) for o in r['outputs'] if o['mode']))" 2>/dev/null) && [ -n "$outputs" ] && break
    sleep 2
done
if [ "$outputs" = "DSI-1:1344x1892 DSI-2:1344x1892" ]; then
    pass "duo-wc drives both panels: $outputs"
else
    fail "duo-wc outputs: '${outputs:-none}' (want DSI-1:1344x1892 DSI-2:1344x1892)"
    ssh_vm systemctl --no-pager status duo-wc 2>&1 | tail -15 || true
fi

# 2. A posture from the simulator reaches the compositor.
pose() { wcreq get_state | field "r['pose']"; }
"$SIMCTL" pose book
sleep 2
before=$(pose || echo "?")
"$SIMCTL" pose folded-right
after=$before
for _ in $(seq 10); do
    after=$(pose || echo "?")
    [ "$after" != "$before" ] && break
    sleep 1
done
if [ "$after" != "$before" ] && [ "$after" != "?" ]; then
    pass "posture book -> folded-right: pose '$before' -> '$after'"
else
    fail "posture folded-right did not change the pose (still '$after')"
    ssh_vm journalctl -b -u duo-posed --no-pager -n 15 2>&1 || true
fi
"$SIMCTL" pose book
for _ in $(seq 10); do  # back to both panels before the screenshots
    [ "$(pose || echo "?")" = "$before" ] && break
    sleep 1
done

# 3. Waydroid.
if ssh_vm 'command -v waydroid >/dev/null && grep -qw binder /proc/filesystems'; then
    pass "waydroid installed, binderfs in the kernel"
else
    fail "waydroid or binderfs missing"
fi
if [ "${DUO_VM_WAYDROID:-0}" = 1 ]; then
    if ssh_vm systemctl is-active --quiet waydroid-container; then
        pass "waydroid-container is active"
    else
        fail "waydroid-container is $(ssh_vm systemctl is-active waydroid-container 2>&1 || true)"
    fi
fi

"$R/vm/duo-vm.sh" shot "$RUN/test" >/dev/null && echo "screenshots: $RUN/test-DSI-1.png $RUN/test-DSI-2.png"

if [ "$fails" -gt 0 ]; then
    echo "vm-test: $fails check(s) failed"
    exit 1
fi
echo "vm-test: all checks passed"
