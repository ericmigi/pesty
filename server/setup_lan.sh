#!/bin/bash
# Lets devices on the local network sync without Tailscale, at
# https://<first part of the host name>.local:8443. Run as root on the server
# (Debian), after the steps in README.md. Usage: setup_lan.sh <network interface>
set -euo pipefail
interface="${1:?usage: setup_lan.sh <network interface>}"
host="$(tailscale status --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"

# Announces the .local name, on the local network only.
apt-get install -qy avahi-daemon >/dev/null
sed -i -E -e "s/^#?host-name=.*/host-name=${host%%.*}/" -e "s/^#?allow-interfaces=.*/allow-interfaces=$interface/" \
    -e 's/^#?use-ipv6=.*/use-ipv6=no/' -e 's/^#?publish-aaaa-on-ipv4=.*/publish-aaaa-on-ipv4=no/' /etc/avahi/avahi-daemon.conf
systemctl enable -q avahi-daemon
systemctl restart avahi-daemon

# The certificate is the one for the Tailscale name, which the apps check.
install -d -m 700 /etc/pesty-sync-tls
cat > /etc/systemd/system/pesty-sync-cert.service <<EOF
[Unit]
Description=Renew the Pesty sync certificate

[Service]
Type=oneshot
ExecStart=/usr/bin/tailscale cert --min-validity 720h --cert-file /etc/pesty-sync-tls/cert.pem --key-file /etc/pesty-sync-tls/key.pem $host
ExecStart=/usr/bin/systemctl restart pesty-sync
EOF
cat > /etc/systemd/system/pesty-sync-cert.timer <<EOF
[Unit]
Description=Renew the Pesty sync certificate weekly

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
install -d /etc/systemd/system/pesty-sync.service.d
cat > /etc/systemd/system/pesty-sync.service.d/lan.conf <<'EOF'
[Service]
LoadCredential=cert.pem:/etc/pesty-sync-tls/cert.pem
LoadCredential=key.pem:/etc/pesty-sync-tls/key.pem
Environment=PESTY_TLS_CERT=%d/cert.pem PESTY_TLS_KEY=%d/key.pem
EOF
systemctl daemon-reload
systemctl start pesty-sync-cert.service
systemctl enable -q --now pesty-sync-cert.timer
echo "Listening on https://${host%%.*}.local:8443"
