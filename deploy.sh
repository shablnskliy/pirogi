#!/usr/bin/env bash
# Run on the target Ubuntu/Debian server, from a downloaded/cloned checkout.
set -Eeuo pipefail
umask 022

usage() {
  printf 'Usage: sudo bash deploy.sh --host DOMAIN_OR_IP [--port 80]\n'
}
HOST=''
PORT=80
while (($#)); do
  case "$1" in
    --host) [[ $# -ge 2 ]] || { usage; exit 2; }; HOST=$2; shift 2 ;;
    --port) [[ $# -ge 2 ]] || { usage; exit 2; }; PORT=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done
[[ $HOST =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ && ${#HOST} -le 253 ]] || {
  printf 'Pass a domain or IPv4 address with --host (without http:// or a path).\n' >&2; exit 2;
}
[[ $PORT =~ ^[0-9]{1,5}$ ]] || { printf 'Invalid port.\n' >&2; exit 2; }
PORT=$((10#$PORT))
((PORT >= 1 && PORT <= 65535)) || { printf 'Invalid port.\n' >&2; exit 2; }
((EUID == 0)) || { printf 'Run this script with sudo.\n' >&2; exit 1; }
SOURCE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/dist
[[ -s $SOURCE/index.html && -s $SOURCE/style.css && -d $SOURCE/assets ]] || {
  printf 'Missing dist/index.html, style.css or assets.\n' >&2; exit 1;
}
command -v apt-get >/dev/null || { printf 'Supported servers: Ubuntu/Debian.\n' >&2; exit 1; }
[[ -d /run/systemd/system ]] || { printf 'A server with systemd is required.\n' >&2; exit 1; }
if ! command -v nginx >/dev/null; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
fi
[[ -d /etc/nginx/sites-available && -d /etc/nginx/sites-enabled ]] || {
  printf 'Expected the standard Ubuntu/Debian Nginx directories.\n' >&2; exit 1;
}
nginx -t

BASE=/var/www/belkiny-landing
CONF=/etc/nginx/sites-available/belkiny-landing.conf
ENABLED=/etc/nginx/sites-enabled/belkiny-landing.conf
MARKER='# Managed by belkiny-landing/deploy.sh'
if [[ -e $CONF || -L $CONF ]]; then
  [[ -f $CONF && ! -L $CONF ]] && grep -qxF "$MARKER" "$CONF" || {
    printf 'Refusing to overwrite an unrelated Nginx configuration: %s\n' "$CONF" >&2; exit 1;
  }
fi
if [[ -e $ENABLED || -L $ENABLED ]]; then
  [[ -L $ENABLED && $(readlink -- "$ENABLED") == "$CONF" ]] || {
    printf 'An unrelated site occupies %s\n' "$ENABLED" >&2; exit 1;
  }
fi
if [[ -e $BASE/current && ! -L $BASE/current ]]; then
  printf 'Refusing to replace a regular directory at %s/current\n' "$BASE" >&2; exit 1;
fi

install -d -m 755 "$BASE/releases"
RELEASE=$(mktemp -d "$BASE/releases/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
cp -R -- "$SOURCE/." "$RELEASE/"
find "$RELEASE" -type d -exec chmod 755 {} +
find "$RELEASE" -type f -exec chmod 644 {} +
BACKUP=$(mktemp -d)
HAD_CONF=0
HAD_ENABLED=0
OLD_CURRENT=''
[[ ! -f $CONF ]] || { cp -p -- "$CONF" "$BACKUP/site.conf"; HAD_CONF=1; }
[[ ! -L $ENABLED ]] || HAD_ENABLED=1
[[ ! -L $BASE/current ]] || OLD_CURRENT=$(readlink -- "$BASE/current")
rollback() {
  local status=$?
  trap - ERR
  if ((HAD_CONF)); then cp -p -- "$BACKUP/site.conf" "$CONF"; else rm -f -- "$CONF"; fi
  if ((!HAD_ENABLED)); then rm -f -- "$ENABLED"; fi
  if [[ -n $OLD_CURRENT ]]; then
    ln -sfn -- "$OLD_CURRENT" "$BASE/current.rollback"
    mv -Tf -- "$BASE/current.rollback" "$BASE/current"
  else
    rm -f -- "$BASE/current"
  fi
  nginx -t && systemctl reload nginx || true
  printf 'Deployment failed; the previous site configuration was restored.\n' >&2
  exit "$status"
}
trap rollback ERR
cat > "$BACKUP/site.new" <<NGINX
$MARKER
server {
    listen $PORT;
    server_name $HOST;
    root $BASE/current;
    index index.html;
    charset utf-8;
    add_header X-Content-Type-Options nosniff always;

    location / {
        try_files \$uri \$uri/ =404;
    }
    location ~ /\. {
        deny all;
    }
    location ~* \.(?:jpg|jpeg|png|svg|woff2?|otf|ttf)$ {
        try_files \$uri =404;
        expires 1d;
    }
}
NGINX
install -m 644 "$BACKUP/site.new" "$CONF"
ln -sfn -- "$CONF" "$ENABLED"
ln -s -- "$RELEASE" "$RELEASE.current"
mv -Tf -- "$RELEASE.current" "$BASE/current"
nginx -t
systemctl enable nginx
if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi
trap - ERR
rm -f -- "$BACKUP/site.new" "$BACKUP/site.conf"
rmdir -- "$BACKUP"
printf '\nDeployed: http://%s:%s/\n' "$HOST" "$PORT"
printf 'Ensure TCP port %s is open in the server/provider firewall.\n' "$PORT"
printf 'For a domain, point its A record at this server. HTTPS is configured separately.\n'
