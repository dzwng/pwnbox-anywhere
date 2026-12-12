#!/usr/bin/env bash
# The whole controller against two simulated PCs. Needs Linux (flock); no real SSH, WoL or shutdown.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
command -v flock >/dev/null || { echo 'SKIP: needs util-linux flock (run on Linux or WSL).'; exit 0; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MOCK_DIR=$work PWNBOX_STATE_DIR=$work/state
export PWNBOX_TEST_PYTHON=${PWNBOX_TEST_PYTHON:-$(command -v python3)}
export FIXTURE="$root/tests/fake-endpoints.py"
mkdir "$work/fake" "$work/state"
for tool in ssh python3 ping; do
    printf '#!/usr/bin/env bash\nexec "$PWNBOX_TEST_PYTHON" "$FIXTURE" %s "$@"\n' "$tool" > "$work/fake/$tool"
    chmod +x "$work/fake/$tool"
done
export PATH="$work/fake:$PATH"
touch "$work/key" "$work/known_hosts"
cat > "$work/config" <<EOF
MAIN_MAC=02:00:00:00:00:20
KALI_MAC=02:00:00:00:00:30
WINDOWS_HOST=192.0.2.20
WINDOWS_USER=test
UBUNTU_HOST=192.0.2.20
UBUNTU_USER=test
UBUNTU_BCD_GUID={00000000-0000-0000-0000-000000000000}
KALI_HOST=192.0.2.30
KALI_USER=test
WINDOWS_IDENTITY_FILE=$work/key
UBUNTU_IDENTITY_FILE=$work/key
KALI_IDENTITY_FILE=$work/key
KNOWN_HOSTS_FILE=$work/known_hosts
LAN_HEALTH_HOST=192.0.2.1
CONNECT_TIMEOUT=1
PROBE_TIMEOUT=2
POLL_INTERVAL=1
WAKE_TIMEOUT=5
BOOT_TIMEOUT=5
SHUTDOWN_TIMEOUT=5
WOL_RETRY_INTERVAL=30
OFF_SAMPLES=2
EOF
cp "$work/config" "$work/config.orig"
export PWNBOX_CONFIG=$work/config
count=0

# reset MAIN_STATE KALI_STATE
reset() {
    printf '%s' "$1" > "$work/main"
    printf '%s' "$2" > "$work/kali"
    printf 'WINDOWS,UBUNTU' > "$work/boot-order"
    : > "$work/actions"
    rm -f -- "$work/state/"transition-*
    cp "$work/config.orig" "$work/config"
    unset MOCK_ACTION_FAIL MOCK_DISCONNECT MOCK_HUNG MOCK_WOL_FAIL MOCK_LAN_DOWN MOCK_NO_REBOOT MOCK_NO_ACK \
        MOCK_ORDER_CHANGE_ON_SET MOCK_ORDER_CHANGE_ON_BOOT MOCK_FIRMWARE_UNAVAILABLE MOCK_MARKER MOCK_OLD_HELPER
}
run() {
    local expected=$1 rc=0; shift
    bash "$root/bin/pwnbox" "$@" > "$work/out" 2> "$work/err" || rc=$?
    if [[ $rc != "$expected" ]]; then
        cat "$work/out" "$work/err" "$work/actions"
        cat "$work/state/"*.err 2>/dev/null || true
        echo "FAIL: pwnbox $* expected exit $expected, got $rc" >&2; exit 1
    fi
    count=$((count + 1))
}
check() { "$@" || { echo "FAIL (line ${BASH_LINENO[0]}): $*" >&2; cat "$work/out" "$work/err"; exit 1; }; }
out() { check test "$(cat "$work/out")" == "$1"; }
err() { [[ $(cat "$work/err") == *"$1"* ]] || { echo "FAIL (line ${BASH_LINENO[0]}): stderr lacks: $1" >&2; cat "$work/err"; exit 1; }; }
quiet() { [[ $(cat "$work/err") != *"$1"* ]] || { echo "FAIL (line ${BASH_LINENO[0]}): stderr has: $1" >&2; exit 1; }; }
actions() { [[ $(cat "$work/actions") == "$1" ]] || { printf 'FAIL (line %s)\nExpected: %q\nActual:   %q\n' "${BASH_LINENO[0]}" "$1" "$(cat "$work/actions")"; exit 1; }; }
main_is() { check test "$(cat "$work/main")" == "$1"; }
kali_is() { check test "$(cat "$work/kali")" == "$1"; }

# --- Reading the state ---
reset WINDOWS OFF; run 0 status; out $'main WINDOWS\nkali OFF'
reset UBUNTU KALI; run 0 status; out $'main UBUNTU\nkali KALI'
reset OFF KALI; run 0 main status; out OFF
reset OFF KALI; run 0 kali status; out KALI
reset BOTH OFF; run 3 main status; out UNKNOWN; err 'answered at the same time'
reset ALIVE ALIVE; run 3 main status; out UNKNOWN
run 3 kali status; out UNKNOWN
reset OFF OFF; export MOCK_LAN_DOWN=1; run 3 main status; out UNKNOWN   # silence proves nothing without the LAN
reset OFF KALI; export MOCK_MARKER=UBUNTU; run 3 kali status; out UNKNOWN  # another OS on the Kali address
reset WINDOWS OFF; export MOCK_HUNG=1; run 3 main status
reset OFF OFF; printf '%s\n' "$(( $(date +%s) + 60 ))" > "$work/state/transition-kali"
run 0 kali status; out TRANSITIONING
run 0 main status; out OFF   # the marker belongs to one PC only
printf '1\n' > "$work/state/transition-kali"; run 0 kali status; out OFF
actions ''

# --- Main PC: boot, switch, shut down ---
reset WINDOWS OFF; run 0 main windows; actions ''
reset UBUNTU OFF; run 0 main ubuntu; actions ''
reset OFF OFF; run 0 main windows; actions 'wake-main'; main_is WINDOWS; kali_is OFF
reset OFF OFF; run 0 main ubuntu; actions $'wake-main\nwindows->ubuntu'; main_is UBUNTU
reset WINDOWS OFF; run 0 main ubuntu; actions 'windows->ubuntu'; main_is UBUNTU; quiet WARNING
reset UBUNTU OFF; run 0 main windows; actions 'ubuntu->windows'; main_is WINDOWS
reset WINDOWS KALI; run 0 main off; actions 'windows->off'; kali_is KALI; err 'Powered off'
run 0 main status; out OFF
run 0 main off; actions 'windows->off'; err 'Already off'
reset UBUNTU OFF; run 0 main off; actions 'ubuntu->off'
for state in ALIVE BOTH; do
    reset "$state" OFF; run 3 main off; actions ''
    reset "$state" OFF; run 4 main ubuntu; [[ $(cat "$work/actions") != *'->'* ]]
done

# --- Kali PC: wake, shut down, and never a boot-order or OS-switch command ---
reset WINDOWS OFF; run 0 kali on; actions 'wake-kali'; kali_is KALI; main_is WINDOWS
reset OFF KALI; run 0 kali on; actions ''; main_is OFF
reset WINDOWS KALI; run 0 kali off; actions 'kali->off'; kali_is OFF; main_is WINDOWS
reset OFF OFF; run 0 kali off; actions ''
reset OFF ALIVE; run 3 kali off; actions ''

# --- Restart: back to the same OS, believed only after the OS went away ---
reset WINDOWS KALI; run 0 kali restart; actions 'kali->restart'; kali_is KALI; main_is WINDOWS; err 'KALI is ready'
reset WINDOWS OFF; run 0 main restart; actions 'windows->restart'; main_is WINDOWS; err 'WINDOWS is ready'
reset UBUNTU OFF; run 0 main restart; actions $'ubuntu->windows\nwindows->ubuntu'; main_is UBUNTU; err 'UBUNTU is ready'
reset WINDOWS OFF; printf 'UBUNTU,WINDOWS' > "$work/boot-order"   # the firmware came up in the other OS
run 0 main restart; actions $'windows->restart\nubuntu->windows'; main_is WINDOWS; err 'WARNING: Windows is no longer first'
for state in OFF ALIVE; do
    reset "$state" "$state"; run 3 main restart; run 3 kali restart; actions ''; err 'restart not sent'
done
reset OFF KALI; export MOCK_NO_REBOOT=1; run 4 kali restart; actions 'kali->restart'; err 'Restart not verified'
reset WINDOWS OFF; export MOCK_NO_REBOOT=1; run 4 main restart; actions 'windows->restart'
reset OFF KALI; export MOCK_ACTION_FAIL=1; run 5 kali restart; actions 'kali->restart'; kali_is KALI
reset OFF KALI; export MOCK_DISCONNECT=1; run 0 kali restart; actions 'kali->restart'; kali_is KALI
reset OFF KALI; export MOCK_OLD_HELPER=1; run 5 kali restart; actions 'kali->restart'; err 're-run setup/setup-linux.sh'
reset OFF KALI; export MOCK_OLD_HELPER=1; run 5 kali off; kali_is KALI

# --- A command is never sent twice; a dropped reply is settled by observation ---
reset WINDOWS OFF; export MOCK_ACTION_FAIL=1; run 5 main ubuntu; actions 'windows->ubuntu'; main_is WINDOWS
reset UBUNTU OFF; export MOCK_ACTION_FAIL=1; run 5 main windows; actions 'ubuntu->windows'; main_is UBUNTU
reset OFF KALI; export MOCK_ACTION_FAIL=1; run 5 kali off; actions 'kali->off'; kali_is KALI
reset WINDOWS OFF; export MOCK_DISCONNECT=1; run 0 main ubuntu; actions 'windows->ubuntu'
reset WINDOWS OFF; export MOCK_DISCONNECT=1; run 0 main off; actions 'windows->off'
reset OFF KALI; export MOCK_DISCONNECT=1; run 0 kali off; actions 'kali->off'
reset OFF KALI; export MOCK_NO_ACK=1; run 5 kali off; actions 'kali->off'
reset WINDOWS OFF; export MOCK_NO_REBOOT=1; run 4 main ubuntu; actions 'windows->ubuntu'; err 'Timed out waiting for UBUNTU'
reset WINDOWS OFF; export MOCK_LAN_DOWN=1; run 3 main off; actions ''
reset OFF OFF; export MOCK_WOL_FAIL=1; printf 'WOL_RETRY_INTERVAL=1\n' >> "$work/config"
run 4 kali on; err 'Wake-on-LAN timed out'; check test "$(sort -u "$work/actions")" == wake-kali
check test "$(wc -l < "$work/actions")" -ge 2; check test "$(wc -l < "$work/actions")" -le 3

# --- Firmware boot order: guarded while switching, reported afterwards, never rewritten ---
reset WINDOWS OFF; export MOCK_ORDER_CHANGE_ON_SET=1; run 5 main ubuntu; actions 'windows->ubuntu'; main_is WINDOWS
err 'Firmware BootOrder changed'
reset WINDOWS OFF; export MOCK_ORDER_CHANGE_ON_BOOT=1; run 0 main ubuntu; main_is UBUNTU; err 'WARNING: Windows is no longer first'
reset WINDOWS OFF; export MOCK_FIRMWARE_UNAVAILABLE=1; run 0 main ubuntu; quiet WARNING
reset WINDOWS OFF; printf 'UBUNTU,WINDOWS' > "$work/boot-order"; run 0 doctor
check grep -q 'Main PC: WINDOWS' "$work/out"; check grep -q 'Kali PC: OFF' "$work/out"
check grep -q 'Windows is NOT first' "$work/out"
reset UBUNTU KALI; run 0 doctor
check grep -q 'Boot order: Windows first' "$work/out"; check grep -q 'KALI  *test@192.0.2.30:22  verified' "$work/out"
actions ''

# --- Usage and config are rejected before anything is contacted ---
reset WINDOWS KALI
for arguments in 'main on' 'main kali' 'main reboot' 'kali windows' 'kali ubuntu' 'restart' 'wake' 'off' 'main' 'main off now' 'main ubuntu;off' 'metrics KALI fast;id'; do
    # shellcheck disable=SC2086
    run 2 $arguments
done
run 2 main 'ubuntu; off'
run 0 help
printf 'WINDOWS_HOST=$(touch %s/injected)\n' "$work" >> "$work/config"; run 2 status; check test ! -e "$work/injected"
reset WINDOWS KALI; printf 'TYPO=1\n' >> "$work/config"; run 2 status; err 'Unknown config key'
reset WINDOWS KALI; printf 'DESKTOP_MAC=02:00:00:00:00:20\n' >> "$work/config"; run 2 status; err 'old single-PC config'
reset WINDOWS KALI; printf 'KALI_MAC=02:00:00:00:00:20\n' >> "$work/config"; run 2 status; err 'two different network cards'
reset WINDOWS KALI; printf 'KALI_HOST=192.0.2.20\n' >> "$work/config"; run 2 status; err 'not an address of the main PC'
reset WINDOWS KALI; sed -i '/^KALI_MAC=/d' "$work/config"; run 2 status; err 'Missing config value: KALI_MAC'
actions ''

# --- One operation per PC; the other PC stays available ---
reset WINDOWS OFF
exec 8>"$work/state/main.lock"
flock -n 8
run 6 main ubuntu; actions ''
run 0 main status; out WINDOWS
run 0 kali on; actions 'wake-kali'
flock -u 8
exec 8>&-
check test ! -e "$work/state/transition-main"; check test ! -e "$work/state/transition-kali"
printf 'PASS: %s controller runs against simulated PCs; no real SSH, firmware, shutdown or Wake-on-LAN.\n' "$count"
