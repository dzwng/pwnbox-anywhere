#!/usr/bin/env bash
# Shared helpers: logging, machine selection and the controller's SSH transport.
log() { printf '[pwnbox] %s\n' "$*" >&2; }
fail() { local code=$1; shift; log "$*"; exit "$code"; }
now() { date +%s; }

init_state() {
    STATE_DIR=${PWNBOX_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/pwnbox}
    umask 077
    mkdir -p -- "$STATE_DIR"
    [[ ! -L $STATE_DIR ]] || fail 2 'State directory must not be a symlink.'
}

# A machine is one physical PC: the MAC that wakes it and the OSes it can boot.
# Every OS is an SSH endpoint configured as <OS>_HOST, <OS>_USER, ...
select_machine() {
    MACHINE=$1
    case $MACHINE in
        main) MACHINE_MAC=$MAIN_MAC MACHINE_OSES=(WINDOWS UBUNTU);;
        kali) MACHINE_MAC=$KALI_MAC MACHINE_OSES=(KALI);;
        *) fail 2 "Unknown machine: $MACHINE (use main or kali).";;
    esac
    TRANSITION_FILE=$STATE_DIR/transition-$MACHINE
}
is_running() { [[ " ${MACHINE_OSES[*]} " == *" $STATE "* ]]; }

# While an operation waits for a boot or shutdown, an unreachable machine is
# expected. The marker expires on its own if the controller is killed.
begin_transition() {
    printf '%s\n' "$(( $(now) + $1 + 2 * PROBE_TIMEOUT ))" > "$TRANSITION_FILE.tmp"
    mv -f -- "$TRANSITION_FILE.tmp" "$TRANSITION_FILE"
}
end_transition() { rm -f -- "$TRANSITION_FILE"; }
in_transition() {
    local deadline
    [[ -f $TRANSITION_FILE ]] && read -r deadline < "$TRANSITION_FILE" &&
        [[ $deadline =~ ^[0-9]+$ ]] && (( $(now) < deadline ))
}

# ssh_control OS COMMAND [extra ssh options]
# Fixed key, pinned host key, bounded time. The user's SSH config, agent and
# interactive keys are never involved.
ssh_control() {
    local os=$1 command=$2 host=${1}_HOST user=${1}_USER port=${1}_SSH_PORT key=${1}_IDENTITY_FILE
    shift 2
    timeout --kill-after=2 "${PROBE_TIMEOUT}s" ssh -F /dev/null -T \
        -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" -o "HostKeyAlias=pwnbox-control-${os,,}" \
        -o ConnectionAttempts=1 -o "ConnectTimeout=$CONNECT_TIMEOUT" \
        -o ServerAliveInterval=2 -o ServerAliveCountMax=2 "$@" \
        -i "${!key}" -p "${!port}" -l "${!user}" "${!host}" "$command"
}

# windows_ps SOURCE [extra ssh options]
# PowerShell travels as -EncodedCommand, so no shell on either side parses it.
windows_ps() {
    local encoded
    encoded=$(printf '%s' "\$ProgressPreference='SilentlyContinue'; $1" |
        python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode("ascii"))')
    # cmd.exe, the default OpenSSH shell on Windows, rejects longer command lines.
    (( ${#encoded} <= 8000 )) || fail 2 'PowerShell command exceeds the Windows command-line limit.'
    ssh_control WINDOWS "powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded" "${@:2}"
}
