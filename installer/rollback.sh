#!/usr/bin/env bash
# Restore the previous nginx packages + configuration from an upgrade backup.
#   bash scripts/rollback.sh [--yes] [BACKUP_DIR]      (default: latest backup)
# Uses only files kept in the backup (exact old .debs); no internet, no unrelated downgrades.
set -Eeuo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"
umask 077

ASSUME_YES=0; BACKUP_DIR=""
while (($#)); do
  case $1 in --yes|-y) ASSUME_YES=1 ;; -*) die "unknown option: $1" ;; *) BACKUP_DIR=$1 ;; esac
  shift
done
require_root
trap 'warn "error at line $LINENO: $BASH_COMMAND"' ERR
[[ -n $BACKUP_DIR ]] || BACKUP_DIR=$(latest_backup_dir)
[[ -n $BACKUP_DIR && -d $BACKUP_DIR ]] || die "no backup directory found"
B=$(cd "$BACKUP_DIR" && pwd)
mkdir -p "$LOG_ROOT"; chmod 700 "$LOG_ROOT"
exec > >(tee -a "$LOG_ROOT/rollback-$(date +%Y-%m-%d-%H%M%S).log") 2>&1
exec 9>/run/nginx-offline-upgrade.lock 2>/dev/null || true
flock -n 9 2>/dev/null || true   # install.sh may already hold it (auto-rollback); do not deadlock

info "Rolling back using $B"
for f in state.env old-packages.txt nginx-config.tar.gz backup-manifest.txt; do [[ -r $B/$f ]] || die "backup incomplete: $f missing"; done
load_env "$B/state.env"
( cd "$B" && sha256sum -c --quiet backup-manifest.txt ) || die "backup integrity check FAILED - refusing to roll back from a damaged backup"
ok "backup integrity verified"

# 1. collect the exact old packages
RB=$(mktemp -d); trap 'rm -rf "$RB"' EXIT
debs=(); : >"$RB/names"; : >"$RB/none"
while read -r p v; do
  [[ -n $p ]] || continue
  d=""
  for c in "$B/rollback-packages/${p}_"*.deb; do
    [[ -f $c && $(dpkg-deb -f "$c" Version) == "$v" && $(dpkg-deb -f "$c" Package) == "$p" ]] && d=$c && break
  done
  [[ -n $d ]] || die "backup has no .deb for $p $v - cannot roll back automatically (apt cache copy: /var/cache/apt/archives?)"
  debs+=("$d"); echo "$p" >>"$RB/names"
done <"$B/old-packages.txt"
((${#debs[@]})) || die "backup lists no packages"

# 2. simulate: only nginx-family changes allowed, downgrades only of the old packages
SIM="$RB/sim.txt"
mkdir -p "$RB/empty"
APTO=(-o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$RB/empty" -o APT::Sandbox::User=root
      -o APT::Install-Recommends=false -o DPkg::Lock::Timeout=120)
if ! apt-get "${APTO[@]}" -s --allow-downgrades install "${debs[@]}" >"$SIM" 2>&1; then
  cat "$SIM" >&2; die "rollback transaction cannot be satisfied from local files"
fi
grep -E '^(Inst|Remv)' "$SIM" | sed 's/^/  /'
analyze_transaction "$SIM" "${ALLOWED_REMOVE_REGEX:-^nginx(-common|-core)?$}" "$RB/names" "$RB/none" "$RB/names" \
  || die "REJECTED: rollback transaction would touch unrelated packages"

if ((!ASSUME_YES)); then
  [[ -t 0 ]] || die "no terminal; re-run with --yes"
  printf 'Restore nginx %s and the backed-up configuration? Type YES: ' "$PREV_DEB_VERSION"; read -r ans
  [[ $ans == YES ]] || die "aborted by operator"
fi

# 3. packages
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l
systemctl stop nginx 2>/dev/null || true
info "Reinstalling exact previous packages"
apt-get "${APTO[@]}" -y --allow-downgrades -o Dpkg::Options::=--force-confold install "${debs[@]}"

# 4. configuration + unit overrides: move the current tree aside (kept for forensics), restore the backup
TS=$(date +%Y%m%d-%H%M%S)
if [[ -d /etc/nginx ]]; then mv /etc/nginx "/etc/nginx.upgrade-failed-$TS"; info "current config kept at /etc/nginx.upgrade-failed-$TS (root-only; delete when no longer needed)"; fi
tar --numeric-owner -xpzf "$B/nginx-config.tar.gz" -C /
[[ -f $B/nginx-systemd-and-misc.tar.gz ]] && tar --numeric-owner -xpzf "$B/nginx-systemd-and-misc.tar.gz" -C /
systemctl daemon-reload || warn "systemctl daemon-reload failed"

# 5. validate + restore service state
"$NGINX_BIN" -t || die "restored configuration fails nginx -t - inspect $B and /etc/nginx"
[[ $WAS_ENABLED == enabled ]] && systemctl enable nginx >/dev/null 2>&1 || true
[[ $WAS_ENABLED == disabled ]] && systemctl disable nginx >/dev/null 2>&1 || true
if [[ $WAS_ACTIVE == yes ]]; then systemctl start nginx; sleep 2; systemctl is-active --quiet nginx || die "nginx did not start after rollback"; fi

# 6. health
now=$(installed_version nginx)
[[ $now == "$PREV_DEB_VERSION" ]] || die "installed version is $now, expected $PREV_DEB_VERSION"
ssl_files_hashes >"$RB/ssl.now"
diff -q "$B/ssl-files-sha256.txt" "$RB/ssl.now" >/dev/null && ok "SSL files match backup" || warn "SSL files differ from backup - review"
echo
ok "ROLLBACK COMPLETE"
echo "Nginx Rollback: SUCCESS"
echo "Restored Version: $(nginx_binary_version) (package $now)"
echo "Service: $(systemctl is-active nginx 2>/dev/null | tr a-z A-Z)"
echo "Configuration: VALID"
