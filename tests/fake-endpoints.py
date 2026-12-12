"""Two simulated PCs behind fake ssh, ping and python3 commands. Never touches a real host."""
import base64
import os
from pathlib import Path
import sys
import time

root = Path(os.environ['MOCK_DIR'])
tool, *args = sys.argv[1:]
LAN = '192.0.2.1'
GUID = '{00000000-0000-0000-0000-000000000000}'
MACHINES = {
    'main': dict(mac='02:00:00:00:00:20', host='192.0.2.20', oses=('WINDOWS', 'UBUNTU'), boots='WINDOWS'),
    'kali': dict(mac='02:00:00:00:00:30', host='192.0.2.30', oses=('KALI',), boots='KALI'),
}


def flag(name):
    return bool(os.environ.get('MOCK_' + name))


def state(machine):
    return (root / machine).read_text().strip()


def set_state(machine, value):
    (root / machine).write_text(value)


def record(action):
    with (root / 'actions').open('a', newline='\n') as stream:
        stream.write(action + '\n')


def alive(machine):
    """Does the PC answer ping/TCP? ALIVE is a PC that is on without working SSH."""
    return state(machine) in MACHINES[machine]['oses'] + ('ALIVE', 'BOTH')


def by(key, value):
    return next(name for name, spec in MACHINES.items() if spec[key] == value)


def windows_first():
    if flag('FIRMWARE_UNAVAILABLE'):
        sys.exit(5)
    order = (root / 'boot-order').read_text().strip().split(',')
    print('PWNBOX_WINDOWS_FIRST=' + str(order[0] == 'WINDOWS').lower())


if tool == 'python3' and args[0] == '-c':
    # The controller's local UTF-16LE encoder; nothing remote is executed.
    print(base64.b64encode(sys.stdin.read().encode('utf-16le')).decode())
    sys.exit(0)

if tool == 'python3':
    if ':' in args[1]:  # Wake-on-LAN: python3 - MAC BROADCAST PORT LAN_HOST
        machine = by('mac', args[1])
        record('wake-' + machine)
        if state(machine) == 'OFF' and not flag('WOL_FAIL'):
            set_state(machine, 'TRANSITION:' + MACHINES[machine]['boots'])
        sys.exit(0)
    sys.exit(0 if alive(by('host', args[1])) else 1)  # TCP liveness: python3 - HOST PORT

if tool == 'ping':
    host = args[-1]
    if host == LAN:
        sys.exit(1 if flag('LAN_DOWN') else 0)
    sys.exit(0 if alive(by('host', host)) else 1)

assert tool == 'ssh'
command, host = args[-1], args[-2]
os_name = next(name for name in ('WINDOWS', 'UBUNTU', 'KALI') if f'HostKeyAlias=pwnbox-control-{name.lower()}' in args)
machine = next(name for name, spec in MACHINES.items() if os_name in spec['oses'])
# The controller must never fall back to the user's own SSH setup or a wrong address.
assert host == MACHINES[machine]['host'], f'{os_name} was addressed at {host}'
assert args[:2] == ['-F', '/dev/null']
for option in ('BatchMode=yes', 'IdentitiesOnly=yes', 'StrictHostKeyChecking=yes'):
    assert option in args, option
current = state(machine)
if current.startswith('TRANSITION:'):
    set_state(machine, current.split(':', 1)[1])
    if flag('ORDER_CHANGE_ON_BOOT'):
        (root / 'boot-order').write_text('UBUNTU,WINDOWS')
    sys.exit(255)  # At least one unreachable observation while it boots.
if flag('HUNG'):
    time.sleep(10)
if current != os_name and current != 'BOTH':
    sys.exit(255)

if os_name == 'WINDOWS':
    command = base64.b64decode(command.split()[-1]).decode('utf-16le')
    if "Write-Output 'PWNBOX_WINDOWS'" in command:
        print('PWNBOX_WINDOWS')
        sys.exit(0)
    if 'PWNBOX_WINDOWS_FIRST=' in command:
        assert '/set' not in command and 'shutdown.exe' not in command, 'the boot order check must be read-only'
        windows_first()
        sys.exit(0)
    assert '/f' not in command, 'never force-close applications'
    if 'bcdedit' in command:
        # Safety properties of the generated command, not only its outcome.
        assert f"/set '{{fwbootmgr}}' bootsequence '{GUID}'" in command
        assert '/r /t 0' in command
        guard = command.index('if ($before -ne (Get-PwnboxBootOrder))')
        assert command.index('bootsequence') < guard < command.index('shutdown.exe')
        record('windows->ubuntu')
        if flag('ORDER_CHANGE_ON_SET'):
            print('Firmware BootOrder changed while setting the one-time boot target; reboot cancelled.', file=sys.stderr)
            sys.exit(5)
        if flag('ACTION_FAIL'):
            print('bcdedit failed', file=sys.stderr)
            sys.exit(5)
        if not flag('NO_REBOOT'):
            set_state(machine, 'TRANSITION:UBUNTU')
    elif '/r /t 0' in command:
        record('windows->restart')
        if flag('ACTION_FAIL'):
            sys.exit(5)
        if not flag('NO_REBOOT'):
            # Two silent probes, then whatever the firmware boots first.
            set_state(machine, 'TRANSITION:TRANSITION:' + (root / 'boot-order').read_text().split(',')[0])
    else:
        assert '/s /t 0' in command
        record('windows->off')
        if flag('ACTION_FAIL'):
            sys.exit(5)
        set_state(machine, 'OFF')
else:
    if command == 'status':
        print('PWNBOX_' + os.environ.get('MOCK_MARKER', os_name))
        sys.exit(0)
    # Ubuntu is restarted through "windows": a control program installed by an older release has no "restart".
    allowed = ('off', 'windows', 'firmware') if os_name == 'UBUNTU' else ('off', 'restart')
    assert command in allowed, f'{os_name} received {command}'
    if command == 'firmware':
        windows_first()
        sys.exit(0)
    record(f'{os_name.lower()}->{command}')
    if flag('OLD_HELPER'):
        print('Allowed commands: status, metrics, metrics-fast, off, windows, firmware.', file=sys.stderr)
        sys.exit(2)
    if flag('ACTION_FAIL'):
        sys.exit(5)
    if command == 'restart':
        if not flag('NO_REBOOT'):
            set_state(machine, f'TRANSITION:TRANSITION:{os_name}')
    else:
        set_state(machine, 'TRANSITION:WINDOWS' if command == 'windows' else 'OFF')
if flag('DISCONNECT'):
    sys.exit(255)
if flag('NO_ACK'):
    sys.exit(0)
print('PWNBOX_ACCEPTED')
