#!/usr/bin/env bash

# BGP-Antifilter: bare-metal installer (Debian/Ubuntu + RHEL/CentOS/Fedora)
# Usage:
#   sudo ./install.sh              # install / update
#   sudo ./install.sh --uninstall  # remove (данные в /etc/bird остаются)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="/root/.local/bgp-antifilter"
VENV_DIR="$INSTALL_DIR/venv"
CFG_DIR="/etc/bird/config"
GEN_DIR="/etc/bird/generated"
SETTINGS="$CFG_DIR/settings.env"
FRAGMENT="/etc/bird/antifilter.conf"

# Переопределяются окружением при первом запуске; дальше правятся в settings.env
BIRD_IP=${BIRD_IP:-}
PEER_IP=${PEER_IP:-}
MY_AS=${MY_AS:-64500}
PEER_AS=${PEER_AS:-65455}
BGP_COMMUNITY=${BGP_COMMUNITY:-65432,500}
BGP_PROTOCOL=${BGP_PROTOCOL:-mikrotik}
UPDATE_INTERVAL=${UPDATE_INTERVAL:-1800}
ADMIN_PORT=${ADMIN_PORT:-8080}

# --- детект семейства
. /etc/os-release
case "${ID:-}${ID_LIKE:-}" in
  *debian*|*ubuntu*)
    PKG="apt"; BIRD_MAIN_CONF="/etc/bird/bird.conf"
    PKG_INSTALL="apt-get install -y bird2"   # для bird3: подключи репо pkg.labs.nic.cz, как в deploy/Dockerfile
    ;;
  *fedora*|*rhel*|*centos*|*rocky*|*almalinux*)
    PKG="dnf"; BIRD_MAIN_CONF="/etc/bird.conf"
    PKG_INSTALL="dnf install -y bird"
    ;;
  *) echo "Неизвестный дистрибутив: ID=${ID:-?}"; exit 1 ;;
esac

if [[ "${1:-}" == "--uninstall" ]]; then
  systemctl disable --now bgp-antifilter-scheduler.service bgp-antifilter-admin.service 2>/dev/null || true
  rm -f /etc/systemd/system/bgp-antifilter-{scheduler,admin}.service
  systemctl daemon-reload
  rm -rf "$INSTALL_DIR"
  echo "Удалено. Списки и настройки сохранены: $CFG_DIR, $GEN_DIR"
  echo "Строку include в $BIRD_MAIN_CONF и фрагмент $FRAGMENT убери руками."
  exit 0
fi

# --- preflight
[[ $EUID -ne 0 ]] && { echo "Запускай под root (sudo)."; exit 1; }
for cmd in python3 rsync bird birdc; do
  command -v "$cmd" >/dev/null || { echo "Нет бинарника: $cmd ($PKG_INSTALL bird rsync python3-pip)"; exit 1; }
done
if [[ -z "$BIRD_IP" || -z "$PEER_IP" ]] && [[ ! -f "$SETTINGS" ]]; then
  echo "Задай адреса: sudo BIRD_IP=<мой-ip> PEER_IP=<ip-маршрутизатора> $0"
  exit 1
fi

# --- 1. код в рантайм
mkdir -p "$INSTALL_DIR" "$CFG_DIR" "$GEN_DIR"
rsync -a --delete \
  --exclude '.git' --exclude 'tests' --exclude 'docs' --exclude '.github' \
  --exclude 'docker-compose*.yml' --exclude 'Makefile' --exclude 'README*' \
  "$REPO_DIR/" "$INSTALL_DIR/"

# --- 2. venv + зависимости (как в Dockerfile, с хешами)
[[ -x "$VENV_DIR/bin/python3" ]] || python3 -m venv "$VENV_DIR"
REQS=()
for f in requirements-runtime.txt requirements-dns.txt; do
  [[ -f "$INSTALL_DIR/deploy/$f" ]] && REQS+=(-r "$INSTALL_DIR/deploy/$f")
done
"$VENV_DIR/bin/pip" install --quiet --no-cache-dir --disable-pip-version-check  --require-hashes "${REQS[@]}"
#"$VENV_DIR/bin/pip" install --quiet --no-cache-dir --require-hashes "${REQS[@]}"

# --- 3. патч установленных копий под bare metal (репа остаётся чистой)
cd "$INSTALL_DIR"
sed -i "s|^\. /lib\.sh|. $INSTALL_DIR/deploy/lib.sh|" deploy/run-scheduler.sh deploy/run-admin.sh
sed -i "s|exec python3 /admin-server.py|exec $VENV_DIR/bin/python3 $INSTALL_DIR/scripts/admin_server.py|" deploy/run-admin.sh
sed -i -e "s|/update-routes\.py|$INSTALL_DIR/scripts/update-routes.py|g" \
       -e "s|/generate-routes\.py|$INSTALL_DIR/scripts/generate-routes.py|g" \
       -e "s|/check-ip\.py|$INSTALL_DIR/scripts/check-ip.py|g" deploy/lib.sh

# --- 3b. флаг startup-refresh (в докере его создаёт container-start.sh;
#      без него run-scheduler.sh пропускает начальное обновление)
FLAG_PATH=$(sed -n 's/.*STARTUP_REFRESH_FLAG:-\([^}"'"'"']*\).*/\1/p' \
  deploy/run-scheduler.sh | head -1)
if [[ -z "$FLAG_PATH" ]]; then
  FLAG_PATH="/tmp/bgp-antifilter-refresh.flag"
fi
FLAG_DIR=$(dirname "$FLAG_PATH")
mkdir -p "$FLAG_DIR"
touch "$FLAG_PATH"
echo "startup-refresh flag: $FLAG_PATH"

# --- 4. settings.env (существующий не перезаписываем)
if [[ ! -f "$SETTINGS" ]]; then
  ADMIN_PASSWORD=$(openssl rand -hex 16)
  cat > "$SETTINGS" <<EOF
MY_AS=$MY_AS
PEER_AS=$PEER_AS
PEER_IP=$PEER_IP
BIRD_IP=$BIRD_IP
ROUTER_ID=$BIRD_IP
BGP_COMMUNITY=$BGP_COMMUNITY
BGP_PROTOCOL=$BGP_PROTOCOL
UPDATE_INTERVAL=$UPDATE_INTERVAL
CACHE_MAX_AGE=604800
FETCH_WORKERS=8
FETCH_TIMEOUT=30
FETCH_ATTEMPTS=5
FETCH_RETRY_DELAY=5
INCLUDE_GOOGLE_RANGES=1
REQUIRE_ALL_URL_SOURCES=0
MIN_PREFIX_LENGTH=8
ALLOW_BROAD_ROUTES=0
ADMIN_ENABLED=1
ADMIN_PORT=$ADMIN_PORT
ADMIN_PASSWORD=$ADMIN_PASSWORD
EOF
  chmod 600 "$SETTINGS"
  echo "=== ADMIN_PASSWORD: $ADMIN_PASSWORD  (сохрани, дальше только в $SETTINGS)"
fi

# --- 5. фрагмент BIRD-конфига (существующий не перезаписываем)
if [[ ! -f "$FRAGMENT" ]]; then
  cat > "$FRAGMENT" <<EOF
# BGP Antifilter (bare metal)
protocol static static_antifilter {
    ipv4;
    include "/etc/bird/generated/routes.conf";
}
EOF
fi
touch "$GEN_DIR/routes.conf"

# --- 6. systemd-юниты
install_unit() {
  local name=$1 desc=$2 script=$3
  cat > "/etc/systemd/system/$name" <<EOF
[Unit]
Description=$desc
After=network-online.target bird.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$INSTALL_DIR
EnvironmentFile=$SETTINGS
Environment=PATH=$VENV_DIR/bin:/usr/local/bin:/usr/bin:/bin
Environment=PYTHONPATH=$INSTALL_DIR
ExecStart=/bin/sh $INSTALL_DIR/deploy/$script
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
}
install_unit bgp-antifilter-scheduler.service "BGP Antifilter scheduler" run-scheduler.sh
install_unit bgp-antifilter-admin.service    "BGP Antifilter admin panel" run-admin.sh
systemctl daemon-reload

# --- 7. итог
echo
echo "Готово. Дальше руками:"
echo "1) В $BIRD_MAIN_CONF добавь в верхнюю секцию:  include \"/etc/bird/antifilter.conf\";"
echo "2) В свой экспортный фильтр BGP-сессии:"
echo '   if (proto = "static_antifilter") then { bgp_community.add((65432, 500)); accept; }'
echo "3) bird -p -c $BIRD_MAIN_CONF && birdc configure"
echo "4) systemctl enable --now bgp-antifilter-scheduler bgp-antifilter-admin"
echo "5) Проверка: birdc show protocols; birdc show route export mikrotik"
