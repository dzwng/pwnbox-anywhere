#!/usr/bin/env bash
# Make this Linux install controllable by the ThinkPad: status, metrics, restart, shutdown
# and, on the dual-boot PC, "reboot into Windows". Run it on Ubuntu and on Kali.
# It never touches disks, GRUB, the firmware boot order or network settings.
set -Eeuo pipefail
usage() {
    cat >&2 <<'USAGE'
Usage: sudo bash setup/setup-linux.sh --public-key KEY [--windows-boot-id XXXX] [--user NAME]
  --public-key KEY        the controller's public key for this OS, from the ThinkPad:
                          the quoted "ssh-ed25519 ..." line itself, or a file holding it
  --windows-boot-id XXXX  dual-boot PC only: BootXXXX of "Windows Boot Manager" in efibootmgr
  --user NAME             account the controller logs in as (default: the sudo caller)
USAGE
    exit 2
}
[[ $EUID == 0 ]] || { echo 'Run with sudo.' >&2; exit 2; }
user=${SUDO_USER:-} public_key= windows_id=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --user) user=${2:?Missing user}; shift 2;;
        --public-key) public_key=${2:?Missing public key}; shift 2;;
        --windows-boot-id) windows_id=${2:?Missing boot ID}; shift 2;;
        *) usage;;
    esac
done
ID=
source /etc/os-release
[[ $ID == ubuntu || $ID == kali ]] || { echo 'Supported on Ubuntu and Kali.' >&2; exit 2; }
[[ $user =~ ^[a-z_][a-z0-9_-]*$ && $user != root ]] || { echo 'Specify a non-root user with --user.' >&2; exit 2; }
id "$user" >/dev/null
if [[ $public_key == 'ssh-ed25519 '* ]]; then
    key=$public_key
else
    [[ -n $public_key && -r $public_key ]] || usage
    key=$(tr -d '\r' < "$public_key")
fi
[[ $key =~ ^ssh-ed25519[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$ && $key != *$'\n'* ]] || { echo 'Expected one ed25519 public key.' >&2; exit 2; }
ssh-keygen -lf - <<< "$key" >/dev/null ||{ echo 'Public key is invalid.' >&2; exit 2; }
if [[ -n $windows_id ]]; then
    [[ $windows_id =~ ^[[:xdigit:]]{4}$ ]] || { echo 'The Windows boot ID is four hex digits, e.g. 0000.' >&2; exit 2; }
    [[ -d /sys/firmware/efi/efivars ]] || { echo 'Dual-boot control requires UEFI.' >&2; exit 2; }
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
helper=/usr/local/libexec/pwnbox-linux-control
home_dir=$(getent passwd "$user" | cut -d: -f6)
keys=$home_dir/.ssh/authorized_keys
key_blob=$(awk '{print $2}' <<< "$key")
# A key already installed without a pwnbox forced command is somebody's login key.
if [[ -f $keys ]] && grep -F -- "$key_blob" "$keys" | grep -vq 'command="/usr/local/libexec/pwnbox-'; then
    echo 'This key is already an unrestricted login key; use a dedicated controller key.' >&2; exit 2
fi

packages=(openssh-server python3 sudo ethtool)
[[ -z $windows_id ]] || packages+=(efibootmgr)
apt-get update
apt-get install -y "${packages[@]}"
install -d -m 0755 /usr/local/libexec
install -m 0755 -o root -g root "$root/setup/pwnbox-linux-control" "$helper"
install -m 0644 -o root -g root "$root/web/metrics.py" /usr/local/libexec/pwnbox-linux-metrics.py
allowed="$helper off, $helper restart"
if [[ -n $windows_id ]]; then
    efibootmgr | grep -i "^Boot${windows_id}[* ]" >/dev/null || { echo "Boot$windows_id is not a firmware entry; check \"sudo efibootmgr\"." >&2; exit 2; }
    install -d -m 0755 /etc/pwnbox
    printf '%s\n' "${windows_id^^}" > /etc/pwnbox/windows-boot-id
    allowed+=", $helper windows, $helper firmware"
else
    rm -f /etc/pwnbox/windows-boot-id
fi
tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
printf '%s ALL=(root) NOPASSWD: %s\n' "$user" "$allowed" > "$tmp"
# Only this file is checked: an unrelated problem elsewhere in /etc/sudoers.d must not abort the install.
visudo -cf "$tmp" >/dev/null
install -m 0440 -o root -g root "$tmp" /etc/sudoers.d/pwnbox-linux-control

install -d -m 0700 -o "$user" -g "$(id -gn "$user")" "$home_dir/.ssh"
touch "$keys"
# Replace any earlier pwnbox entry for this key; every other key is kept.
grep -vF -- "$key_blob" "$keys" > "$tmp" || true
printf 'restrict,command="%s" %s\n' "$helper" "$key" >> "$tmp"
install -m 0600 -o "$user" -g "$(id -gn "$user")" "$tmp" "$keys"
# Files from the pre-rename helper.
rm -f /usr/local/libexec/pwnbox-kali-control /etc/sudoers.d/pwnbox-kali-control /etc/sudoers.d/pwnbox-kali-boot-control \
      /etc/pwnbox/kali-boot-id /etc/pwnbox/ubuntu-boot-id
rmdir /etc/pwnbox 2>/dev/null || true   # kept only on the dual-boot PC
systemctl enable --now ssh

echo
echo "Done: the controller key can now run status, metrics, restart and shutdown on this ${ID^} install"
[[ -z $windows_id ]] || echo 'and reboot it into Windows.'
echo 'Host key fingerprint (compare it when the ThinkPad connects for the first time):'
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
echo 'Wake-on-LAN state of wired network cards ("g" means magic packet is enabled):'
for nic in /sys/class/net/*; do
    [[ -e $nic/device && ! -d $nic/wireless ]] || continue
    printf '  %s  MAC %s  Wake-on: %s\n' "${nic##*/}" "$(cat "$nic/address")" \
        "$(ethtool "${nic##*/}" 2>/dev/null | sed -n 's/^\s*Wake-on: //p' || true)"
done
echo "Everything this PC needs is installed: you can delete $root and any key file you copied here."
