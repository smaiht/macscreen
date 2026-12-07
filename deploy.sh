#!/bin/bash
# Настраивает VPS из .env. Запускается один раз, повторный запуск безопасен.
# Ставит nginx и certbot, если их нет, делает сайт DOMAIN, получает сертификат Let's Encrypt
# и проксирует https://DOMAIN/ на 127.0.0.1:PORT, куда macscreen пробрасывает себя по ssh.
# Заранее нужно: A-запись DOMAIN → VPS, вход по ssh-ключу, Ubuntu или Debian.
set -euo pipefail
cd "$(dirname "$0")"
[ -f .env ] || { echo "нет .env: cp .env.example .env и заполни"; exit 1; }

# .env не исполняется: берём только строки КЛЮЧ=значение
val() {
  local v
  v=$(grep -E "^[[:space:]]*$1[[:space:]]*=" .env | tail -1 | cut -d= -f2- | sed -E 's/^[[:space:]]+|[[:space:]]+$//g') || true
  case $v in \"*\" | \'*\') v=${v:1:${#v}-2} ;; esac
  printf '%s' "$v"
}
DOMAIN=$(val DOMAIN) SSH_HOST=$(val SSH_HOST) SSH_USER=$(val SSH_USER)
SSH_PORT=$(val SSH_PORT) PORT=$(val PORT) EMAIL=$(val CERTBOT_EMAIL)
[ -n "$DOMAIN" ] && [ -n "$SSH_HOST" ] || { echo "в .env нужны DOMAIN и SSH_HOST"; exit 1; }

echo "настраиваю ${DOMAIN} на ${SSH_USER:+$SSH_USER@}${SSH_HOST}…"
ssh -p "${SSH_PORT:-22}" -o BatchMode=yes "${SSH_USER:+$SSH_USER@}$SSH_HOST" \
  "if [ \"\$(id -u)\" = 0 ]; then bash -s -- $(printf '%q ' "$DOMAIN" "${PORT:-8787}" "$EMAIL"); else sudo -n bash -s -- $(printf '%q ' "$DOMAIN" "${PORT:-8787}" "$EMAIL"); fi" <<'REMOTE'
set -euo pipefail

# everything is inside main(): bash reads the whole script from stdin before running it,
# so apt-get and certbot can't swallow the rest of it
main() {
  local domain=$1 port=$2 email=$3
  local webroot=/var/www/certbot cert=/etc/letsencrypt/live/$1
  local conf=/etc/nginx/conf.d/$domain.conf link=
  if [ -d /etc/nginx/sites-enabled ] || ! command -v nginx >/dev/null; then
    conf=/etc/nginx/sites-available/$domain link=/etc/nginx/sites-enabled/$domain
  fi

  if ! command -v nginx >/dev/null || ! command -v certbot >/dev/null; then
    echo "ставлю nginx и certbot…"
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -yq nginx certbot
  fi
  if [ -e "$conf" ] && ! grep -q '^# macscreen' "$conf"; then
    echo "$conf уже есть, и это не конфиг macscreen: не трогаю"
    exit 1
  fi
  mkdir -p "$webroot"

  local l80='listen 80;' l443='listen 443 ssl;'
  if [ -e /proc/net/if_inet6 ]; then l80+=' listen [::]:80;'; l443+=' listen [::]:443 ssl;'; fi

  site() {   # $1: http (until there is a certificate) | https
    cat <<CONF
# macscreen: written by deploy.sh, overwritten on its next run
server {
    $l80
    server_name $domain;

    location /.well-known/acme-challenge/ {
        root $webroot;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
CONF
    [ "$1" = https ] || return 0
    cat <<CONF

server {
    $l443
    server_name $domain;
    ssl_certificate $cert/fullchain.pem;
    ssl_certificate_key $cert/privkey.pem;

    # the page and its WebSocket are served by the Mac itself, which keeps
    # \`ssh -R 127.0.0.1:$port:127.0.0.1:$port\` to this server
    location / {
        proxy_pass http://127.0.0.1:$port;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_buffering off;
        proxy_connect_timeout 5s;
        proxy_read_timeout 1d;
        proxy_send_timeout 1d;
        error_page 502 504 = @offline;
    }

    location @offline {
        default_type "text/html; charset=utf-8";
        add_header Cache-Control no-store always;
        return 503 '<!doctype html><meta name="viewport" content="width=device-width"><body style="background:#000;color:#bbb;font:16px -apple-system,system-ui,sans-serif;padding:28px">Мак не в сети: macscreen не запущен или нет туннеля. Страница обновится сама.<script>setTimeout(function(){location.reload()},5000)</script>';
    }
}
CONF
  }

  # the config stays only if nginx accepts it, otherwise the previous one comes back
  apply() {
    local backup=
    if [ -e "$conf" ]; then backup=$(mktemp); cp "$conf" "$backup"; fi
    site "$1" > "$conf"
    [ -z "$link" ] || ln -sfn "$conf" "$link"
    if ! nginx -tq; then
      if [ -n "$backup" ]; then cp "$backup" "$conf"; else rm -f "$conf" ${link:+"$link"}; fi
      echo "nginx не принял конфиг, вернул как было"
      exit 1
    fi
    [ -z "$backup" ] || rm -f "$backup"
    systemctl reload nginx
  }

  if [ ! -e "$cert/fullchain.pem" ]; then
    apply http
    echo "получаю сертификат…"
    local who=(--register-unsafely-without-email)
    [ -z "$email" ] || who=(-m "$email")
    certbot certonly --webroot -w "$webroot" -d "$domain" --cert-name "$domain" \
      --non-interactive --agree-tos "${who[@]}" --deploy-hook "systemctl reload nginx"
  fi
  apply https
  echo "готово: https://$domain/ → 127.0.0.1:$port ($conf)"
}
main "$@"
REMOTE
echo "дальше на маке: ./run.sh"
