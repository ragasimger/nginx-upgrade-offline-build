#!/usr/bin/env bash
# Restore the previous nginx packages + configuration from an upgrade backup.
#   bash scripts/rollback.sh [--yes] [--config-only] [BACKUP_DIR]     (default: latest backup)
#   bash scripts/rollback.sh --list                                    (show available backups)
# --config-only restores /etc/nginx, external certs/keys and systemd/logrotate files WITHOUT touching packages.
# The config is ALWAYS restored, even if the package step fails or the old .debs are unavailable.
# Uses only files kept in the backup (exact old .debs); no internet, no unrelated downgrades.
set -Eeuo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"
umask 077

ASSUME_YES=0; BACKUP_DIR=""; CONFIG_ONLY=0
while (($#)); do
  case $1 in
    --yes|-y) ASSUME_YES=1 ;;
    --config-only) CONFIG_ONLY=1 ;;
    --list) ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | while read -r d; do printf '%s  [%s]\n' "${d%/}" "$(cat "${d}STATUS" 2>/dev/null || echo no-status)"; done; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) BACKUP_DIR=$1 ;;
  esac
  shift
done
require_root
trap 'warn "error at line $LINENO: $BASH_COMMAND"' ERR
trap '' HUP
[[ -n $BACKUP_DIR ]] || BACKUP_DIR=$(latest_backup_dir)
[[ -n $BACKUP_DIR && -d $BACKUP_DIR ]] || die "no backup directory found"
B=$(cd "$BACKUP_DIR" && pwd)
mkdir -p "$LOG_ROOT"; chmod 700 "$LOG_ROOT"
exec > >(tee -a "$LOG_ROOT/rollback-$(date +%Y-%m-%d-%H%M%S).log") 2>&1
exec 9>/run/nginx-offline-upgrade.lock 2>/dev/null || true
flock -n 9 2>/dev/null || true   # install.sh may already hold it (auto-rollback); do not deadlock

info "Rolling back using $B  (config-only=$CONFIG_ONLY)"
for f in state.env backup-manifest.txt; do [[ -r $B/$f ]] || die "backup incomplete: $f missing"; done
load_env "$B/state.env"
: "${HAD_PKG:=1}" "${HAD_DIR:=1}" "${HAD_CONF:=1}"   # backups from older versions of this tool had all of them
if ((HAD_DIR)); then [[ -r $B/nginx-config.tar.gz ]] || die "backup incomplete: nginx-config.tar.gz missing"; fi
( cd "$B" && sha256sum -c --quiet backup-manifest.txt ) || die "backup integrity check FAILED - refusing to roll back from a damaged backup (plain copy: $B/config-tree)"
ok "backup integrity verified"

PKG_RESULT="not attempted (--config-only)"; PKG_FAILED=0

# ---- 1. packages (failure here must NOT prevent restoring the configuration) ------------------
rollback_packages() {
  local RB p v d c debs=() SIM
  if ((HAD_PKG == 0)); then   # nginx was not installed before the run: put the system back that way
    info "nginx was not installed before - removing the packages this run installed"
    export DEBIAN_FRONTEND=noninteractive
    systemctl stop nginx 2>/dev/null || true
    if [[ -n $(installed_version nginx) ]]; then dpkg --remove nginx || return 1; fi
    return 0
  fi
  RB=$(mktemp -d); mkdir -p "$RB/empty"; : >"$RB/names"; : >"$RB/none"
  [[ -r $B/old-packages.txt ]] || { warn "backup lists no packages"; return 1; }
  while read -r p v; do
    [[ -n $p ]] || continue
    d=""
    for c in "$B/rollback-packages/${p}_"*.deb; do
      [[ -f $c && $(dpkg-deb -f "$c" Version) == "$v" && $(dpkg-deb -f "$c" Package) == "$p" ]] && d=$c && break
    done
    [[ -n $d ]] || { warn "backup has no .deb for $p $v (try /var/cache/apt/archives)"; rm -rf "$RB"; return 1; }
    debs+=("$d"); echo "$p" >>"$RB/names"
  done <"$B/old-packages.txt"
  ((${#debs[@]})) || { rm -rf "$RB"; return 1; }
  SIM="$RB/sim.txt"
  local APTO=(-o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$RB/empty" -o APT::Sandbox::User=root
              -o APT::Install-Recommends=false -o DPkg::Lock::Timeout=120)
  if ! apt-get "${APTO[@]}" -s --allow-downgrades install "${debs[@]}" >"$SIM" 2>&1; then
    cat "$SIM" >&2; warn "rollback transaction cannot be satisfied from local files"; rm -rf "$RB"; return 1
  fi
  grep -E '^(Inst|Remv)' "$SIM" | sed 's/^/  /'
  if ! analyze_transaction "$SIM" "${ALLOWED_REMOVE_REGEX:-^(nginx|nginx-common|nginx-core|nginx-full|nginx-light|nginx-extras|nginx-doc|libnginx-mod-[a-z0-9.+-]+)$}" "$RB/names" "$RB/none" "$RB/names"; then
    warn "REJECTED: rollback transaction would touch unrelated packages"; rm -rf "$RB"; return 1
  fi
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l
  systemctl stop nginx 2>/dev/null || true
  info "Reinstalling exact previous packages"
  apt-get "${APTO[@]}" -y --allow-downgrades -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confmiss install "${debs[@]}" || { rm -rf "$RB"; return 1; }
  rm -rf "$RB"
}

if ((!ASSUME_YES)); then
  [[ -t 0 ]] || die "no terminal; re-run with --yes"
  what="the previous packages and the configuration"; ((CONFIG_ONLY)) && what="the configuration only"
  printf 'Restore %s from %s? Type YES: ' "$what" "$B"; read -r ans
  [[ $ans == YES ]] || die "aborted by operator"
fi

# nginx was installed but /etc/nginx did not exist: move the new tree aside FIRST so reinstalling the old
# package recreates its own default config (--force-confmiss) instead of leaving nginx without one.
if ((HAD_PKG && !HAD_DIR && !CONFIG_ONLY)) && [[ -e /etc/nginx || -L /etc/nginx ]]; then
  systemctl stop nginx 2>/dev/null || true
  mv /etc/nginx "/etc/nginx.upgrade-failed-$(date +%Y%m%d-%H%M%S)"
fi
if ((!CONFIG_ONLY)); then
  if ( rollback_packages ); then PKG_RESULT="restored $PREV_DEB_VERSION"; ((HAD_PKG)) || PKG_RESULT="removed (nginx was not installed before)"
  else PKG_FAILED=1; PKG_RESULT="FAILED - previous packages NOT restored (config will still be restored)"; warn "$PKG_RESULT"; fi
fi

# ---- 2. configuration: stage -> validate -> swap (the current tree is never destroyed) ------------
TS=$(date +%Y%m%d-%H%M%S)
if ((HAD_DIR)); then
  STAGE=$(mktemp -d /etc/.nginx-restore.XXXXXX)
  tar --numeric-owner -xpzf "$B/nginx-config.tar.gz" -C "$STAGE" \
    || { rm -rf "$STAGE"; die "cannot extract config archive; plain copy is in $B/config-tree"; }
  [[ -d $STAGE/etc/nginx ]] || { rm -rf "$STAGE"; die "config archive has no etc/nginx"; }
  if [[ -e /etc/nginx || -L /etc/nginx ]]; then
    mv /etc/nginx "/etc/nginx.upgrade-failed-$TS"
    info "current config kept at /etc/nginx.upgrade-failed-$TS (root-only; delete when no longer needed)"
  fi
  mv "$STAGE/etc/nginx" /etc/nginx; rm -rf "$STAGE"
  ok "/etc/nginx restored from backup"
  # the old install had no nginx.conf: keep the package's default one so the restored package is usable
  if ((HAD_PKG)) && [[ ! -f /etc/nginx/nginx.conf && -f /etc/nginx.upgrade-failed-$TS/nginx.conf ]]; then
    cp -a "/etc/nginx.upgrade-failed-$TS/nginx.conf" /etc/nginx/nginx.conf
  fi
elif ((CONFIG_ONLY)); then
  info "/etc/nginx did not exist before the run - nothing to restore (--config-only)"
elif ((!HAD_PKG)) && [[ -e /etc/nginx || -L /etc/nginx ]]; then
  mv /etc/nginx "/etc/nginx.upgrade-failed-$TS"
  ok "/etc/nginx did not exist before the run; the installed one was moved to /etc/nginx.upgrade-failed-$TS (not deleted)"
fi
if [[ -f $B/external-files.tar.gz ]]; then   # only fills in what is missing; never clobbers newer certs
  tar --numeric-owner --skip-old-files -xpzf "$B/external-files.tar.gz" -C / && ok "config-referenced files outside /etc/nginx checked/restored"
fi
[[ -f $B/nginx-systemd-and-misc.tar.gz ]] && tar --numeric-owner -xpzf "$B/nginx-systemd-and-misc.tar.gz" -C /
systemctl daemon-reload || warn "systemctl daemon-reload failed"

# ---- 3. validate + restore service state ------------------------------------------------------
if ((HAD_PKG && HAD_CONF)) && [[ -x $NGINX_BIN ]]; then
  "$NGINX_BIN" -t || die "restored configuration fails nginx -t - inspect $B and /etc/nginx"
fi
[[ $WAS_ENABLED == enabled ]] && { systemctl enable nginx >/dev/null 2>&1 || true; }
[[ $WAS_ENABLED == disabled ]] && { systemctl disable nginx >/dev/null 2>&1 || true; }
if ((HAD_PKG)) && [[ $WAS_ACTIVE == yes ]]; then systemctl restart nginx; sleep 2; systemctl is-active --quiet nginx || die "nginx did not start after rollback"; fi

# ---- 4. health ----------------------------------------------------------------------------------
cfg_diff=0; if ((HAD_DIR)); then cfg_diff=$( { cd /etc && find nginx -type f -exec sha256sum {} + | LC_ALL=C sort | sed 's#  nginx/#  /etc/nginx/#'; } | LC_ALL=C comm -13 - <(LC_ALL=C sort "$B/etc-nginx.sha") | wc -l ); fi
((cfg_diff == 0)) && ok "every backed-up config file is present with identical content" || warn "$cfg_diff backed-up config file(s) differ - compare with $B/config-tree"
ssl_files_hashes >"$B/ssl.now.tmp" 2>/dev/null || true
diff -q "$B/ssl-files-sha256.txt" "$B/ssl.now.tmp" >/dev/null && ok "SSL files match backup" || warn "SSL files differ from backup - review"
rm -f "$B/ssl.now.tmp"
echo "ROLLED-BACK $(date +%F-%H%M%S) packages=$([[ $PKG_FAILED == 1 ]] && echo failed || echo ok)" >"$B/STATUS"
echo
if ((PKG_FAILED)); then
  warn "ROLLBACK PARTIAL: configuration restored, packages NOT restored. Install manually: dpkg -i $B/rollback-packages/*.deb"
  echo "Nginx Rollback: PARTIAL"; echo "Packages: $PKG_RESULT"; echo "Configuration: VALID"; exit 1
fi
ok "ROLLBACK COMPLETE"
echo "Nginx Rollback: SUCCESS"
echo "Packages: $PKG_RESULT"
if ((HAD_PKG)); then echo "Restored Version: $(nginx_binary_version)"; else echo "Restored Version: none (nginx was not installed before)"; fi
echo "Service: $(nginx_state | tr a-z A-Z)"
echo "Configuration: VALID"
