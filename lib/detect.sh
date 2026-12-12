#!/usr/bin/env bash
# What is each machine doing right now? Only a live, authenticated answer counts.

# probe_os OS: true only when that exact OS answers over SSH with its marker.
probe_os() {
    local os=$1 output
    if [[ $os == WINDOWS ]]; then
        output=$(windows_ps "if ([Environment]::OSVersion.Platform -ne 'Win32NT') { exit 1 }; Write-Output 'PWNBOX_WINDOWS'" \
            2>"$STATE_DIR/probe-windows.err") || return 1
    else
        output=$(ssh_control "$os" status 2>"$STATE_DIR/probe-${os,,}.err") || return 1
    fi
    [[ ${output//$'\r'/} == "PWNBOX_$os" ]]
}

host_alive() {
    local host=$1 port=$2
    if command -v ping >/dev/null && timeout 2 ping -n -c 1 -W 1 "$host" >/dev/null 2>&1; then return 0; fi
    timeout --kill-after=1 3 python3 - "$host" "$port" <<'PY'
import socket, sys
try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=1):
        pass
except (OSError, ValueError):
    sys.exit(1)
PY
}

# Any sign of life on any address of the selected machine.
machine_alive() {
    local os host port seen=' '
    for os in "${MACHINE_OSES[@]}"; do
        host=${os}_HOST port=${os}_SSH_PORT
        [[ $seen != *" ${!host}:${!port} "* ]] || continue
        seen+="${!host}:${!port} "
        ! host_alive "${!host}" "${!port}" || return 0
    done
    return 1
}

lan_healthy() {
    command -v ping >/dev/null && timeout 2 ping -n -c 1 -W 1 "$LAN_HEALTH_HOST" >/dev/null 2>&1
}

# Sets STATE for the selected machine:
#   <OS>           that OS answered with its marker
#   TRANSITIONING  silent, and a controller operation is waiting for a boot/shutdown
#   OFF            silent on SSH, ping and TCP while the LAN itself is healthy
#   UNKNOWN        anything else: alive without SSH, two OSes at once, LAN down
detect_state() {
    local os running=()
    for os in "${MACHINE_OSES[@]}"; do
        ! probe_os "$os" || running+=("$os")
    done
    if (( ${#running[@]} == 1 )); then STATE=${running[0]}
    elif (( ${#running[@]} > 1 )); then
        STATE=UNKNOWN
        log "${running[*]} answered at the same time; check the host addresses in the config."
    elif in_transition; then STATE=TRANSITIONING
    elif lan_healthy && ! machine_alive; then STATE=OFF
    else STATE=UNKNOWN
    fi
}

# wait_ready OS|ANY SECONDS [true = keep re-sending Wake-on-LAN while it stays silent]
wait_ready() {
    local target=$1 deadline=$(( $(now) + $2 )) resend=${3:-false} sent=1
    local next_wol=$(( $(now) + WOL_RETRY_INTERVAL ))
    while (( $(now) < deadline )); do
        detect_state
        if is_running && [[ $target == ANY || $STATE == "$target" ]]; then
            log "$STATE is up."
            return 0
        fi
        if $resend && ! is_running && (( sent < WOL_ATTEMPTS && $(now) >= next_wol )); then
            send_wol
            sent=$((sent + 1)) next_wol=$(( $(now) + WOL_RETRY_INTERVAL ))
        fi
        sleep "$POLL_INTERVAL"
    done
    if $resend; then
        fail 4 'Wake-on-LAN timed out: no OS answered over SSH. If the PC stayed off, check its MAC in the config, the Ethernet cable and Wake-on-LAN in firmware/OS. If it powered on, run "pwnbox doctor".'
    fi
    fail 4 "Timed out waiting for $target; last observed state: $STATE."
}

# wait_down OS: an accepted restart is only believed once that OS stops answering.
# Two silent probes in a row, so one dropped connection is not taken for a reboot.
wait_down() {
    local os=$1 deadline=$(( $(now) + SHUTDOWN_TIMEOUT )) silent=0
    log "Waiting for $os to go down (up to ${SHUTDOWN_TIMEOUT}s)..."
    while (( $(now) < deadline )); do
        if probe_os "$os"; then silent=0; else silent=$((silent + 1)); fi
        (( silent < 2 )) || return 0
        sleep 1
    done
    fail 4 "Restart not verified: $os kept answering, so it may not have restarted."
}

wait_off() {
    local deadline=$(( $(now) + SHUTDOWN_TIMEOUT )) samples=0
    log "Waiting for the PC to power down (up to ${SHUTDOWN_TIMEOUT}s)..."
    while (( $(now) < deadline )); do
        if lan_healthy && ! machine_alive; then samples=$((samples + 1)); else samples=0; fi
        if (( samples >= OFF_SAMPLES )); then
            log 'Powered off: the PC no longer answers while the LAN is healthy.'
            return 0
        fi
        sleep "$POLL_INTERVAL"
    done
    fail 4 'Shutdown not verified: the PC still answers, or LAN_HEALTH_HOST stopped answering ping.'
}
