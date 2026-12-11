#!/usr/bin/env bash
# "pwnbox metrics OS MODE" sends one fixed read-only command per OS. No connection is made.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
python_exec=${PWNBOX_TEST_PYTHON:-$(command -v python3)}
mkdir "$work/fake"
touch "$work/key" "$work/known_hosts"
cat > "$work/config" <<CONFIG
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
CONFIG
export PWNBOX_CONFIG=$work/config PWNBOX_STATE_DIR=$work/state
cat > "$work/fake/ssh" <<FAKE
#!/usr/bin/env bash
exec "$python_exec" "$root/tests/metrics-endpoint-fixture.py" "\$@"
FAKE
chmod +x "$work/fake/ssh"
export PATH="$work/fake:$PATH"
for os in WINDOWS UBUNTU KALI; do
    for mode in fast disk; do
        export EXPECT_OS=$os EXPECT_MODE=$mode
        bash "$root/bin/pwnbox" metrics "$os" "$mode" > "$work/output"
        "$python_exec" -c 'import json,os,sys; assert json.load(open(sys.argv[1]))["os"] == os.environ["EXPECT_OS"]' "$work/output"
    done
done
for arguments in 'KALI;reboot disk' 'KALI disk;reboot' 'kali fast' 'DEBIAN fast' 'KALI'; do
    # shellcheck disable=SC2086
    if bash "$root/bin/pwnbox" metrics $arguments 2>/dev/null; then echo "Accepted: metrics $arguments"; exit 1; fi
done
echo 'PASS: metrics allowlist for Windows, Ubuntu and Kali; pinned host keys and dedicated multiplex sockets.'
