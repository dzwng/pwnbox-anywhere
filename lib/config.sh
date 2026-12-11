#!/usr/bin/env bash
# Parse pwnbox.conf as literal KEY=value lines. It is never sourced as shell code.
load_config() {
    PWNBOX_CONFIG=${PWNBOX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/pwnbox/pwnbox.conf}
    [[ -r $PWNBOX_CONFIG ]] || fail 2 "Missing config: $PWNBOX_CONFIG (copy config/pwnbox.conf.example)."
    WINDOWS_SSH_PORT=22 UBUNTU_SSH_PORT=22 KALI_SSH_PORT=22
    WINDOWS_IDENTITY_FILE=$HOME/.ssh/pwnbox_control_windows
    UBUNTU_IDENTITY_FILE=$HOME/.ssh/pwnbox_control_ubuntu
    KALI_IDENTITY_FILE=$HOME/.ssh/pwnbox_control_kali
    KNOWN_HOSTS_FILE=$HOME/.ssh/pwnbox_control_known_hosts
    WOL_BROADCAST=auto WOL_PORT=9 LAN_HEALTH_HOST=
    CONNECT_TIMEOUT=3 PROBE_TIMEOUT=8 POLL_INTERVAL=3 WAKE_TIMEOUT=180 BOOT_TIMEOUT=240
    SHUTDOWN_TIMEOUT=120 WOL_ATTEMPTS=3 WOL_RETRY_INTERVAL=20 OFF_SAMPLES=3

    local line key value number=0
    while IFS= read -r line || [[ -n $line ]]; do
        number=$((number + 1)) line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || fail 2 "Invalid config line $number; use KEY=value without shell quoting."
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        case $key in
            MAIN_MAC|KALI_MAC|UBUNTU_BCD_GUID|KNOWN_HOSTS_FILE|LAN_HEALTH_HOST|WOL_BROADCAST|WOL_PORT|\
            WINDOWS_HOST|WINDOWS_USER|WINDOWS_SSH_PORT|WINDOWS_IDENTITY_FILE|\
            UBUNTU_HOST|UBUNTU_USER|UBUNTU_SSH_PORT|UBUNTU_IDENTITY_FILE|\
            KALI_HOST|KALI_USER|KALI_SSH_PORT|KALI_IDENTITY_FILE|\
            CONNECT_TIMEOUT|PROBE_TIMEOUT|POLL_INTERVAL|WAKE_TIMEOUT|BOOT_TIMEOUT|SHUTDOWN_TIMEOUT|\
            WOL_ATTEMPTS|WOL_RETRY_INTERVAL|OFF_SAMPLES) printf -v "$key" '%s' "$value";;
            DESKTOP_MAC|LINUX_OS|KALI_WINDOWS_BCD_GUID|WINDOWS_BOOT_ID|KALI_BOOT_ID|OFF_CACHE_TTL)
                fail 2 "$key is from the old single-PC config format. Migrate $PWNBOX_CONFIG as described in docs/setup.md (upgrade section).";;
            *) fail 2 "Unknown config key: $key";;
        esac
    done < "$PWNBOX_CONFIG"

    for key in MAIN_MAC KALI_MAC UBUNTU_BCD_GUID LAN_HEALTH_HOST \
               WINDOWS_HOST WINDOWS_USER UBUNTU_HOST UBUNTU_USER KALI_HOST KALI_USER; do
        [[ -n ${!key-} ]] || fail 2 "Missing config value: $key"
    done
    for key in MAIN_MAC KALI_MAC; do
        [[ ${!key} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || fail 2 "Invalid $key (expected AA:BB:CC:DD:EE:FF)."
    done
    [[ ${MAIN_MAC,,} != "${KALI_MAC,,}" ]] || fail 2 'MAIN_MAC and KALI_MAC must be two different network cards.'
    for key in WINDOWS_HOST UBUNTU_HOST KALI_HOST LAN_HEALTH_HOST WOL_BROADCAST; do
        [[ ${!key} =~ ^[a-zA-Z0-9][a-zA-Z0-9.:-]*$ ]] || fail 2 "Invalid $key (use an IP or hostname)."
    done
    [[ $KALI_HOST != "$WINDOWS_HOST" && $KALI_HOST != "$UBUNTU_HOST" ]] ||
        fail 2 'KALI_HOST must be the Kali PC, not an address of the main PC.'
    for key in WINDOWS_USER UBUNTU_USER KALI_USER; do
        [[ ${!key} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.\\@-]*$ ]] || fail 2 "Invalid $key."
    done
    [[ $UBUNTU_BCD_GUID =~ ^\{[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}\}$ ]] ||
        fail 2 'Invalid UBUNTU_BCD_GUID (the {...} identifier of the Ubuntu entry in "bcdedit /enum firmware").'
    for key in WINDOWS_SSH_PORT UBUNTU_SSH_PORT KALI_SSH_PORT WOL_PORT CONNECT_TIMEOUT PROBE_TIMEOUT \
               POLL_INTERVAL WAKE_TIMEOUT BOOT_TIMEOUT SHUTDOWN_TIMEOUT WOL_ATTEMPTS WOL_RETRY_INTERVAL OFF_SAMPLES; do
        [[ ${!key} =~ ^[1-9][0-9]{0,4}$ ]] || fail 2 "Invalid positive integer: $key"
    done
    (( WINDOWS_SSH_PORT <= 65535 && UBUNTU_SSH_PORT <= 65535 && KALI_SSH_PORT <= 65535 && WOL_PORT <= 65535 )) || fail 2 'Invalid port.'
    (( PROBE_TIMEOUT >= CONNECT_TIMEOUT && WOL_ATTEMPTS <= 10 )) ||
        fail 2 'PROBE_TIMEOUT must cover CONNECT_TIMEOUT; WOL_ATTEMPTS must be <= 10.'
    for key in WINDOWS_IDENTITY_FILE UBUNTU_IDENTITY_FILE KALI_IDENTITY_FILE KNOWN_HOSTS_FILE; do
        value=${!key}
        [[ $value != '~/'* ]] || value="$HOME/${value#\~/}"
        [[ $value == /* ]] || fail 2 "$key must be an absolute path or ~/path."
        [[ -r $value ]] || fail 2 "Cannot read $key: $value"
        printf -v "$key" '%s' "$value"
    done
    for key in ssh timeout python3; do
        command -v "$key" >/dev/null || fail 2 "Missing dependency: $key"
    done
}
