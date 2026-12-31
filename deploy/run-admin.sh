#!/bin/sh
set -eu

# shellcheck source=deploy/lib.sh
. /opt/BGP-Antifilter.centos-metal/deploy/lib.sh
start_log_stream "admin"

if [ "${ADMIN_ENABLED:-0}" != "1" ]; then
  echo "admin server disabled; idling"
  exec tail -f /dev/null
fi

exec /opt/bgp-antifilter-venv/bin/python3 /opt/BGP-Antifilter.centos-metal/scripts/admin_server.py
