#!/usr/bin/env bash
# Install or update the controller and its dashboard on the always-on ThinkPad.
# Safe to re-run after every "git pull": the config, SSH keys, dashboard password,
# history and existing Tailscale Serve routes are kept. Sends no power command.
set -Eeuo pipefail
[[ $EUID != 0 ]] || { echo 'Run as the controller user, without sudo (it asks for sudo itself).' >&2; exit 2; }
[[ $# == 0 ]] || { echo 'Usage: bash setup/setup-thinkpad.sh' >&2; exit 2; }
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
lib=/usr/local/lib/pwnbox
config_dir=$HOME/.config/pwnbox
state_dir=$HOME/.local/state/pwnbox

echo '==> Packages'
sudo apt-get update
sudo apt-get install -y openssh-client openssh-server python3 coreutils util-linux iputils-ping iproute2
sudo systemctl enable --now ssh

echo '==> Controller'
sudo rm -rf -- "$lib"
sudo install -d -m 0755 "$lib/bin" "$lib/lib" "$lib/web/static/vendor"
sudo install -m 0755 "$root/bin/pwnbox" "$lib/bin/pwnbox"
sudo install -m 0644 "$root"/lib/*.sh "$lib/lib/"
sudo install -m 0644 "$root"/web/*.py "$root"/web/*.ps1 "$lib/web/"
sudo install -m 0644 "$root"/web/static/*.* "$lib/web/static/"
sudo install -m 0644 "$root"/web/static/vendor/* "$lib/web/static/vendor/"
printf '#!/bin/sh\nexec %s/bin/pwnbox "$@"\n' "$lib" | sudo tee /usr/local/bin/pwnbox >/dev/null
sudo chmod 0755 /usr/local/bin/pwnbox
install -d -m 0700 "$config_dir" "$HOME/.ssh" "$state_dir/web"
if [[ ! -e $config_dir/pwnbox.conf ]]; then
    install -m 0600 "$root/config/pwnbox.conf.example" "$config_dir/pwnbox.conf"
    echo "Created $config_dir/pwnbox.conf from the example: fill it in (docs/setup.md)."
fi

echo '==> Dashboard'
first_install=false
if [[ ! -f $config_dir/web.json ]]; then
    first_install=true
    command -v tailscale >/dev/null || { echo 'Install and log in to Tailscale first; the dashboard is served through it.' >&2; exit 2; }
    # Take HTTPS 443 when Tailscale Serve is unused, else 8443. Never replace a route.
    public_url=$(python3 - <<'PY'
import json, re, subprocess
node = json.loads(subprocess.check_output(['tailscale', 'status', '--json'], timeout=10))
name = node.get('Self', {}).get('DNSName', '').rstrip('.')
if not re.fullmatch(r'[a-zA-Z0-9.-]+\.ts\.net', name):
    raise SystemExit('This ThinkPad needs a Tailscale MagicDNS name (enable MagicDNS and HTTPS in the admin console).')
serve = json.loads(subprocess.check_output(['tailscale', 'serve', 'status', '--json'], timeout=10))
if not isinstance(serve, dict):
    raise SystemExit('Unrecognized Tailscale Serve configuration; review it first.')
if serve.get('AllowFunnel'):
    raise SystemExit('Tailscale Funnel is configured; review it before adding the private dashboard.')
port = '8443' if serve else '443'
if port in serve.get('TCP', {}) or any(str(key).endswith(':' + port) for key in serve.get('Web', {})):
    raise SystemExit('HTTPS 8443 is already served. Existing routes were kept; free a port and re-run.')
print('https://' + name + ('' if port == '443' else ':' + port))
PY
)
    echo "Dashboard URL: $public_url"
    python3 "$lib/web/app.py" --set-password --public-url "$public_url"
else
    public_url=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["public_url"])' "$config_dir/web.json")
fi

sudo tee /etc/systemd/system/pwnbox-web.service >/dev/null <<UNIT
[Unit]
Description=Pwnbox Control Center
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER
Environment=HOME=$HOME
Environment=PYTHONDONTWRITEBYTECODE=1
WorkingDirectory=$lib
ExecStart=/usr/bin/python3 $lib/web/app.py --shortcut-port 8788
Restart=on-failure
RestartSec=5
UMask=0077
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=$state_dir
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
# "ip route" / "ip addr" use Netlink to resolve WOL_BROADCAST=auto.
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
TasksMax=96
MemoryMax=256M
TimeoutStopSec=10
KillMode=control-group

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable pwnbox-web.service
sudo systemctl restart pwnbox-web.service

# The backend must answer on loopback before anything is routed to it.
python3 - "$public_url" <<'PY'
import sys, time, urllib.request
from urllib.parse import urlsplit
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
request = urllib.request.Request('http://127.0.0.1:8787/', headers={'Host': urlsplit(sys.argv[1]).netloc})
for attempt in range(8):
    try:
        with opener.open(request, timeout=2) as response:
            if response.status == 200 and b'Pwnbox' in response.read():
                break
    except OSError:
        pass
    time.sleep(1)
else:
    raise SystemExit('The dashboard did not start; see "journalctl -u pwnbox-web". Tailscale Serve was not changed.')
PY
if $first_install; then
    port=${public_url##*:}
    [[ $port =~ ^[0-9]+$ ]] || port=443
    sudo tailscale serve --bg --https="$port" http://127.0.0.1:8787
fi

echo
echo "Controller: pwnbox status | pwnbox doctor"
echo "Dashboard:  $public_url  (from any device on your tailnet)"
