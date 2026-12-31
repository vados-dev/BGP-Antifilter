#!/bin/sh

set -eu

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"
start_log_stream "admin"

if [ "${ADMIN_ENABLED:-0}" != "1" ]; then
  echo "admin server disabled; idling"
  exec tail -f /dev/null
fi

exec python3 "$SCRIPT_DIR/admin-server.py"
