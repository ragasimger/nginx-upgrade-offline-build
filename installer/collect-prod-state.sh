#!/usr/bin/env bash
# Run on PRODUCTION (read-only). Copies the dpkg status database so the UAT builder can resolve
# dependencies against production's real package set. Contains package names/versions only.
#   bash collect-prod-state.sh [output-file]      then copy it to UAT:  config/prod-state/dpkg-status
set -euo pipefail
OUT=${1:-./dpkg-status}
cp /var/lib/dpkg/status "$OUT"
chmod 0644 "$OUT"
echo "Wrote $OUT ($(wc -l <"$OUT") lines)"
echo "Installed nginx packages (needed for OLD_NGINX_VERSION in config/nginx-repository.conf):"
dpkg-query -W -f='  ${Package} ${Version}\n' 'nginx' 'nginx-*' 'libnginx-mod-*' 2>/dev/null || true
. /etc/os-release; echo "OS: $PRETTY_NAME ($(dpkg --print-architecture))"
