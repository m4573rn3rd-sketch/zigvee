#!/usr/bin/env bash
# Idempotent installer for Zigvee's 100% Swift Mail Server (zigvee-mail.service) — ZERO Postfix, ZERO Dovecot.
# Runs SMTP inbound (25), authenticated Submission (587), and IMAPS (993) backed directly by zigvee.db.
set -euo pipefail

ZIGVEE_BIN="${ZIGVEE_BIN:-/usr/local/bin/zigvee}"
MAIL_DOMAIN="${ZIGVEE_MAIL_DOMAIN:-zigvee.com}"
DKIM_DIR="/etc/zigvee/dkim"
DKIM_SELECTOR="${ZIGVEE_DKIM_SELECTOR:-mail}"
DKIM_KEY="${DKIM_DIR}/${DKIM_SELECTOR}.private"
DKIM_PUB="${DKIM_DIR}/${DKIM_SELECTOR}.txt"

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo bash linux/setup-mail-server.sh)." >&2
  exit 1
fi

if [ ! -x "$ZIGVEE_BIN" ]; then
  echo "Zigvee binary not found at $ZIGVEE_BIN" >&2
  exit 1
fi

# 1. Generate 2048-bit RSA DKIM keypair once (idempotent) if openssl is available
mkdir -p /etc/zigvee "$DKIM_DIR"
chmod 700 "$DKIM_DIR"
if [ ! -f "$DKIM_KEY" ] && command -v openssl >/dev/null 2>&1; then
  openssl genrsa -out "$DKIM_KEY" 2048 2>/dev/null
  chmod 600 "$DKIM_KEY"
  PUB_B64="$(openssl rsa -in "$DKIM_KEY" -pubout 2>/dev/null | grep -v '^-----' | tr -d '\r\n')"
  printf '%s._domainkey.%s. IN TXT "v=DKIM1; k=rsa; p=%s"\n' "$DKIM_SELECTOR" "$MAIL_DOMAIN" "$PUB_B64" >"$DKIM_PUB"
  chmod 644 "$DKIM_PUB"
fi

# 2. Ensure /etc/zigvee/web.env has ZIGVEE_MAIL_DOMAIN, ZIGVEE_DKIM_KEY, ZIGVEE_DKIM_SELECTOR
touch /etc/zigvee/web.env
chmod 600 /etc/zigvee/web.env
grep -q '^ZIGVEE_MAIL_DOMAIN=' /etc/zigvee/web.env || echo "ZIGVEE_MAIL_DOMAIN=${MAIL_DOMAIN}" >>/etc/zigvee/web.env
grep -q '^ZIGVEE_DKIM_SELECTOR=' /etc/zigvee/web.env || echo "ZIGVEE_DKIM_SELECTOR=${DKIM_SELECTOR}" >>/etc/zigvee/web.env
if [ -f "$DKIM_KEY" ]; then
  grep -q '^ZIGVEE_DKIM_KEY=' /etc/zigvee/web.env || echo "ZIGVEE_DKIM_KEY=${DKIM_KEY}" >>/etc/zigvee/web.env
fi

# 3. Install zigvee-mail.service systemd unit
cat >/etc/systemd/system/zigvee-mail.service <<EOF
[Unit]
Description=Zigvee 100% Swift Mail Server (SMTP 25 + Submission 587 + IMAPS 993)
After=network-online.target zigvee-web.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=-/etc/zigvee/web.env
ExecStart=${ZIGVEE_BIN} --serve-mail --mail-domain ${MAIL_DOMAIN} --smtp-port 25 --submission-port 587 --imaps-port 993
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable zigvee-mail.service >/dev/null 2>&1 || true
systemctl restart zigvee-mail.service
sleep 1
systemctl is-active zigvee-mail.service
ss -tlnp | grep -E ':(25|587|993) ' || true

if [ -f "$DKIM_PUB" ]; then
  echo "=== DKIM DNS TXT Record ==="
  cat "$DKIM_PUB"
fi
