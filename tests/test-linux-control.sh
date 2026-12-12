#!/usr/bin/env bash
# The Linux endpoint helper against isolated files and command stubs; no sudo, EFI or power access.
set -Eeuo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MOCK_DIR=$work
mkdir "$work/fake" "$work/pwnbox"
sed -e 's|export PATH=.*|export PATH="$MOCK_DIR/fake:$PATH"|' \
    -e 's|source /etc/os-release|source "$MOCK_DIR/os-release"|' \
    -e 's|/etc/pwnbox/|$MOCK_DIR/pwnbox/|g' \
    -e 's|$EUID|${MOCK_EUID:-0}|g' "$root/setup/pwnbox-linux-control" > "$work/control"
cat > "$work/fake/efibootmgr" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ $# == 0 ]]; then
    printf 'Boot0000* Windows Boot Manager\nBoot0002* ubuntu\n'
    printf 'BootOrder: %s\n' "$(cat "$MOCK_DIR/order")"
    [[ ! -f $MOCK_DIR/next ]] || printf 'BootNext: %s\n' "$(cat "$MOCK_DIR/next")"
else
    [[ $1 == -n && $# == 2 ]] || exit 99
    printf 'bootnext:%s\n' "$2" >> "$MOCK_DIR/actions"
    [[ ${MOCK_EFI_FAIL:-0} != 1 ]] || exit 5
    [[ ${MOCK_EFI_IGNORE:-0} == 1 ]] || printf '%s' "$2" > "$MOCK_DIR/next"
    [[ ${MOCK_ORDER_CHANGE:-0} != 1 ]] || printf '0002,0000' > "$MOCK_DIR/order"
fi
EOF
cat > "$work/fake/systemd-run" <<'EOF'
#!/usr/bin/env bash
# Root is subject to block inhibitors on systemd >= 257; the job must override them.
case "$*" in
    *"--unit=pwnbox-reboot --on-active=3s "*' /usr/bin/systemctl --check-inhibitors=no reboot') action=reboot;;
    *"--unit=pwnbox-poweroff --on-active=3s "*' /usr/bin/systemctl --check-inhibitors=no poweroff') action=poweroff;;
    *) exit 99;;
esac
[[ ${MOCK_SCHEDULE_FAIL:-0} != 1 ]] || exit 1
printf '%s\n' "$action" >> "$MOCK_DIR/actions"
EOF
cat > "$work/fake/sudo" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -n && $2 == /usr/local/libexec/pwnbox-linux-control && $# == 3 ]] || exit 99
printf 'sudo:%s\n' "$3" >> "$MOCK_DIR/actions"
printf 'PWNBOX_ACCEPTED\n'
EOF
chmod +x "$work/fake/"*
count=0
run() {
    local expected=$1 rc=0; shift
    : > "$work/actions"
    bash "$work/control" "$@" > "$work/out" 2> "$work/err" || rc=$?
    [[ $rc == "$expected" ]] || { cat "$work/out" "$work/err"; echo "FAIL (line ${BASH_LINENO[0]}): exit $rc, expected $expected: $*"; exit 1; }
    count=$((count + 1))
}
actions() { [[ $(cat "$work/actions") == "$1" ]] || { echo "FAIL (line ${BASH_LINENO[0]})"; cat "$work/actions"; exit 1; }; }
accepted() { [[ $(cat "$work/out") == *PWNBOX_ACCEPTED* ]] || { echo "FAIL (line ${BASH_LINENO[0]}): not accepted"; exit 1; }; }
refused() { [[ $(cat "$work/out") != *PWNBOX_ACCEPTED* ]] || { echo "FAIL (line ${BASH_LINENO[0]}): accepted"; exit 1; }; }
says() { [[ $(cat "$work/out") == *"$1"* ]] || { echo "FAIL (line ${BASH_LINENO[0]}): output lacks $1"; cat "$work/out"; exit 1; }; }

# --- As root on Ubuntu next to Windows ---
printf 'ID=ubuntu\n' > "$work/os-release"
printf '0000\n' > "$work/pwnbox/windows-boot-id"
printf '0000,0002' > "$work/order"
run 0 off; actions 'poweroff'; accepted
run 0 restart; actions 'reboot'; accepted    # no boot target: the firmware order decides
run 0 windows; actions $'bootnext:0000\nreboot'; accepted
run 0 firmware; actions ''; says 'PWNBOX_WINDOWS_FIRST=true'
printf '0002,0000' > "$work/order"
run 0 firmware; actions ''; says 'PWNBOX_WINDOWS_FIRST=false'
printf '0000,0002' > "$work/order"
export MOCK_SCHEDULE_FAIL=1
run 1 off; actions ''; refused
run 1 restart; actions ''; refused
run 1 windows; actions 'bootnext:0000'; refused
unset MOCK_SCHEDULE_FAIL
export MOCK_ORDER_CHANGE=1          # firmware reordered itself: do not reboot
run 5 windows; actions 'bootnext:0000'; refused
unset MOCK_ORDER_CHANGE; printf '0000,0002' > "$work/order"
export MOCK_EFI_FAIL=1
run 5 windows; actions 'bootnext:0000'; refused
unset MOCK_EFI_FAIL
export MOCK_EFI_IGNORE=1; printf '0002' > "$work/next"   # BootNext did not stick
run 5 windows; actions 'bootnext:0000'; refused
unset MOCK_EFI_IGNORE
printf 'invalid\n' > "$work/pwnbox/windows-boot-id"
run 2 windows; actions ''
printf '0007\n' > "$work/pwnbox/windows-boot-id"         # no such firmware entry
run 5 windows; actions ''
for command in status reboot 'off; reboot' bootnext-windows ''; do
    run 2 "$command"; actions ''
done
run 2 off extra; actions ''

# --- As root on a single-OS PC (Kali): power off and restart only ---
printf 'ID=kali\n' > "$work/os-release"
rm "$work/pwnbox/windows-boot-id"
run 0 off; actions 'poweroff'; accepted
run 0 restart; actions 'reboot'; accepted
run 2 windows; actions ''; refused
run 2 firmware; actions ''

# --- As the SSH user: a fixed allowlist, privileged commands only through sudo ---
export MOCK_EUID=1000
for command in off restart windows firmware; do
    export SSH_ORIGINAL_COMMAND=$command
    run 0; actions "sudo:$command"
done
for command in 'off; id' 'reboot' 'bash' 'bootnext-windows' 'sudo off' ''; do
    export SSH_ORIGINAL_COMMAND=$command
    run 2; actions ''
done
export SSH_ORIGINAL_COMMAND=status
run 0; actions ''; [[ $(cat "$work/out") == PWNBOX_KALI ]]
run 2 off; actions ''     # arguments are never taken from the SSH user
printf 'ID=ubuntu\n' > "$work/os-release"
run 0; [[ $(cat "$work/out") == PWNBOX_UBUNTU ]]
echo "PASS: $count Linux endpoint checks; no real firmware, sudo or power command."
