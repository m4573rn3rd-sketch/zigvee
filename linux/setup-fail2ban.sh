#!/usr/bin/env bash
# Idempotent Fail2Ban installer & SQLite action configurator for Zigvee (100% Swift, zero Python).
# Configures sshd (plus postfix/dovecot/nginx-http-auth when their logs exist) to log every ban/unban
# and cached GeoIP lookup directly into Zigvee's SQLite database via `/usr/local/bin/zigvee --fail2ban-event`.
set -euo pipefail

ZIGVEE_BIN="${ZIGVEE_BIN:-/usr/local/bin/zigvee}"
SERVICE_NAME="${ZIGVEE_SERVICE:-zigvee-web.service}"

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g. sudo bash linux/setup-fail2ban.sh)." >&2
  exit 1
fi

if [ ! -x "$ZIGVEE_BIN" ]; then
  echo "Zigvee binary not found or not executable at $ZIGVEE_BIN" >&2
  exit 1
fi

# 1. Install fail2ban if not already present (Debian/Ubuntu)
if ! command -v fail2ban-client >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fail2ban
  else
    echo "fail2ban is not installed and apt-get is unavailable; install fail2ban manually first." >&2
    exit 1
  fi
fi

# 2. Discover service user and active SQLite DB path from zigvee-web.service
SVC_USER="${ZIGVEE_USER:-}"
DB_PATH="${ZIGVEE_WEB_DB:-}"

if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files "$SERVICE_NAME" >/dev/null 2>&1; then
  UNIT_TEXT="$(systemctl cat "$SERVICE_NAME" 2>/dev/null || true)"
  if [ -z "$SVC_USER" ]; then
    SVC_USER="$(printf '%s\n' "$UNIT_TEXT" | awk -F= '/^[[:space:]]*User=/{u=$2} END{gsub(/[[:space:]]/,"",u); print u}')"
  fi
  if [ -z "$DB_PATH" ]; then
    DB_PATH="$(printf '%s\n' "$UNIT_TEXT" | sed -n 's/.*--web-db[= ][^ ]*\([^ ]*\).*/\1/p' | tail -n 1 || true)"
    # Robust extraction of --web-db <path>
    DB_PATH="$(printf '%s\n' "$UNIT_TEXT" | grep -oE -- '--web-db[[:space:]=]+[^[:space:]"'\'']+' | tail -n 1 | sed -E 's/^--web-db[[:space:]=]+//' || true)"
  fi
  if [ -z "$DB_PATH" ]; then
    DB_PATH="$(printf '%s\n' "$UNIT_TEXT" | grep -oE 'ZIGVEE_WEB_DB=[^[:space:]"'\'']+' | tail -n 1 | sed 's/^ZIGVEE_WEB_DB=//' || true)"
  fi
  if [ -z "$DB_PATH" ]; then
    ENV_FILE="$(printf '%s\n' "$UNIT_TEXT" | awk -F= '/^[[:space:]]*EnvironmentFile=/{f=$2} END{gsub(/^[[:space:]-]+|[[:space:]]+$/,"",f); print f}')"
    if [ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ]; then
      DB_PATH="$(grep -oE '^ZIGVEE_WEB_DB=[^[:space:]"'\'']+' "$ENV_FILE" | tail -n 1 | sed 's/^ZIGVEE_WEB_DB=//' || true)"
    fi
  fi
fi

if [ -z "$SVC_USER" ]; then
  SVC_USER="root"
fi

if [ -z "$DB_PATH" ]; then
  USER_HOME="$(getent passwd "$SVC_USER" | cut -d: -f6 || echo /root)"
  DB_PATH="${USER_HOME}/Documents/Zigvee/zigvee.db"
fi

mkdir -p "$(dirname "$DB_PATH")"
if id "$SVC_USER" >/dev/null 2>&1 && [ "$SVC_USER" != "root" ]; then
  chown "$SVC_USER":"$SVC_USER" "$(dirname "$DB_PATH")" 2>/dev/null || true
fi

# 3. Pick firewall banaction compatible with this host
BANACTION="iptables-multiport"
if command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; then
  BANACTION="nftables-multiport"
fi

# 4. Write 100% Swift Fail2Ban SQLite action
if [ "$SVC_USER" != "root" ] && command -v runuser >/dev/null 2>&1; then
  RUN_PREFIX="runuser -u ${SVC_USER} -- "
else
  RUN_PREFIX=""
fi

mkdir -p /etc/fail2ban/action.d /etc/fail2ban/jail.d

cat >/etc/fail2ban/action.d/zigvee-sqlite.conf <<EOF
[Definition]
actionstart =
actionstop =
actioncheck =
actionban = ${RUN_PREFIX}${ZIGVEE_BIN} --fail2ban-event --web-db "${DB_PATH}" --jail "<name>" --action ban --ip "<ip>" --failures "<failures>" --bantime "<bantime>"
actionunban = ${RUN_PREFIX}${ZIGVEE_BIN} --fail2ban-event --web-db "${DB_PATH}" --jail "<name>" --action unban --ip "<ip>" --failures "<failures>" --bantime "<bantime>"

[Init]
name = default
bantime = 0
EOF

# 5. Write Fail2Ban jails (matching sshd + optional postfix/dovecot/nginx-http-auth)
POSTFIX_ENABLED="false"
DOVECOT_ENABLED="false"
if [ -f /var/log/mail.log ]; then
  POSTFIX_ENABLED="true"
  DOVECOT_ENABLED="true"
fi

NGINX_AUTH_ENABLED="false"
if [ -f /var/log/nginx/error.log ] && [ -f /etc/fail2ban/filter.d/nginx-http-auth.conf ]; then
  NGINX_AUTH_ENABLED="true"
fi

cat >/etc/fail2ban/jail.d/zigvee.local <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime = 30m
findtime = 10m
maxretry = 3
banaction = ${BANACTION}
banaction_allports = ${BANACTION}
action = %(action_)s
         zigvee-sqlite[name=%(__name__)s, bantime="%(bantime)s"]

[sshd]
enabled = true
port = ssh
backend = auto
maxretry = 3
findtime = 10m
bantime = 30m

[postfix]
enabled = ${POSTFIX_ENABLED}
port = smtp,465,submission
logpath = /var/log/mail.log
maxretry = 5
findtime = 10m
bantime = 1h

[dovecot]
enabled = ${DOVECOT_ENABLED}
port = imaps,submission
logpath = /var/log/mail.log
maxretry = 5
findtime = 10m
bantime = 30m

[nginx-http-auth]
enabled = ${NGINX_AUTH_ENABLED}
port = http,https
logpath = /var/log/nginx/error.log
maxretry = 5
findtime = 10m
bantime = 30m
EOF

# 6. Enable & restart fail2ban, then import any existing /var/log/fail2ban.log entries
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban
sleep 1
fail2ban-client status || true

if [ -f /var/log/fail2ban.log ]; then
  if [ -n "$RUN_PREFIX" ]; then
    runuser -u "$SVC_USER" -- "$ZIGVEE_BIN" --fail2ban-import /var/log/fail2ban.log --web-db "$DB_PATH" || true
  else
    "$ZIGVEE_BIN" --fail2ban-import /var/log/fail2ban.log --web-db "$DB_PATH" || true
  fi
fi

echo "Zigvee Fail2Ban configured: user=${SVC_USER} db=${DB_PATH} banaction=${BANACTION} postfix=${POSTFIX_ENABLED} dovecot=${DOVECOT_ENABLED} nginx=${NGINX_AUTH_ENABLED}"
