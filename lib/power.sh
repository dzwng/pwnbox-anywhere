#!/usr/bin/env bash
# The only commands that change a machine. None is ever sent twice: a dropped
# connection is settled by watching the machine, not by repeating the command.

# remote_action OS COMMAND
remote_action() {
    local os=$1 output rc=0 errors=$STATE_DIR/action-$MACHINE.err
    if [[ $os == WINDOWS ]]; then
        output=$(windows_ps "$2" 2>"$errors") || rc=$?
    else
        output=$(ssh_control "$os" "$2" 2>"$errors") || rc=$?
    fi
    if (( rc == 255 || rc == 124 || rc == 137 )); then
        log 'The connection closed before the reply arrived; verifying the result instead of resending.'
    elif (( rc != 0 )); then
        cat "$errors" >&2
        local hint=
        # The Linux control program answers 2 to a command it does not know.
        [[ $os == WINDOWS || $rc != 2 ]] || hint=" Its control program may be older than this controller: re-run setup/setup-linux.sh on that PC."
        fail 5 "$os refused the command (exit $rc); nothing was resent.$hint"
    elif [[ $output != *PWNBOX_ACCEPTED* ]]; then
        fail 5 "$os did not acknowledge the command."
    fi
}

shutdown_os() {
    log "Asking $1 to shut down..."
    if [[ $1 == WINDOWS ]]; then
        remote_action WINDOWS "& shutdown.exe /s /t 0; if (\$LASTEXITCODE -ne 0) { exit 5 }; Write-Output 'PWNBOX_ACCEPTED'"
    else
        remote_action "$1" off
    fi
}

# Reboot without choosing a boot target: the firmware decides what comes up.
restart_os() {
    log "Asking $1 to restart..."
    if [[ $1 == WINDOWS ]]; then
        remote_action WINDOWS "& shutdown.exe /r /t 0; if (\$LASTEXITCODE -ne 0) { exit 5 }; Write-Output 'PWNBOX_ACCEPTED'"
    else
        remote_action "$1" restart
    fi
}

# PowerShell: the permanent firmware boot order as a comma-separated id list.
windows_boot_order_function() {
    cat <<'PS'
function Get-PwnboxBootOrder {
    $raw = @(& bcdedit.exe /enum '{fwbootmgr}');
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read firmware BootOrder.' };
    $ids = @(); $collect = $false; $fields = 0;
    foreach ($line in $raw) {
        if ($line -match '^\s*displayorder\s+(\{(?:bootmgr|[0-9a-f-]{36})\})\s*$') {
            $fields++; $collect = $true; $ids += $Matches[1].ToLowerInvariant();
        } elseif ($collect -and $line -match '^\s+(\{(?:bootmgr|[0-9a-f-]{36})\})\s*$') {
            $ids += $Matches[1].ToLowerInvariant();
        } else { $collect = $false };
    };
    if ($fields -ne 1 -or $ids.Count -eq 0) { throw 'Cannot parse firmware BootOrder.' };
    return ($ids -join ',');
};
PS
}

# PowerShell: boot Ubuntu once, then reboot. The reboot is cancelled if the
# firmware reordered its permanent BootOrder while taking the one-time target.
windows_to_ubuntu_command() {
    printf '%s' "\$ErrorActionPreference = 'Stop'; $(windows_boot_order_function) \$before = Get-PwnboxBootOrder; "
    printf '%s' "& bcdedit.exe /set '{fwbootmgr}' bootsequence '$UBUNTU_BCD_GUID'; if (\$LASTEXITCODE -ne 0) { exit 5 }; "
    printf '%s' "if (\$before -ne (Get-PwnboxBootOrder)) { Write-Error -ErrorAction Continue 'Firmware BootOrder changed while setting the one-time boot target; reboot cancelled.'; exit 5 }; "
    printf '%s' "& shutdown.exe /r /t 0; if (\$LASTEXITCODE -ne 0) { exit 5 }; Write-Output 'PWNBOX_ACCEPTED'"
}

windows_first_command() {
    printf '%s' "\$ErrorActionPreference = 'Stop'; $(windows_boot_order_function) "
    printf '%s' "Write-Output ('PWNBOX_WINDOWS_FIRST=' + ((Get-PwnboxBootOrder).Split(',')[0] -eq '{bootmgr}').ToString().ToLowerInvariant())"
}

# The main PC cold-boots into Windows. To reach the other OS, the running one
# sets a one-time firmware boot target and reboots cleanly.
switch_os() {
    local from=$1 to=$2
    log "Restarting $from into $to..."
    case $from:$to in
        WINDOWS:UBUNTU) remote_action WINDOWS "$(windows_to_ubuntu_command)";;
        UBUNTU:WINDOWS) remote_action UBUNTU windows;;
        *) fail 2 "Cannot switch $MACHINE from $from to $to.";;
    esac
}

# Read-only. Wake-on-LAN lands in whichever OS is first in the firmware order,
# and some firmware reorders it by itself: report that instead of repairing it.
windows_boots_first() {
    local output
    if [[ $STATE == WINDOWS ]]; then
        output=$(windows_ps "$(windows_first_command)" 2>"$STATE_DIR/firmware.err") || return 2
    else
        output=$(ssh_control "$STATE" firmware 2>"$STATE_DIR/firmware.err") || return 2
    fi
    case $output in
        *PWNBOX_WINDOWS_FIRST=true*) return 0;;
        *PWNBOX_WINDOWS_FIRST=false*) return 1;;
        *) return 2;;
    esac
}
