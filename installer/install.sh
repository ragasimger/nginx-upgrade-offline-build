#!/usr/bin/env bash
# Offline nginx upgrade. Run as root on production from the extracted bundle:
#   bash scripts/install.sh [--dry-run] [--yes] [--auto-rollback] [--keep-new-config-files]
#                           [--skip-verify] [--allow-no-rollback-debs] [--no-auto-rollback]
#                           [--backup-copy-to DIR]
# On failure after changes began, the previous version AND config are restored automatically
# (disable with --no-auto-rollback). --backup-copy-to stores a second verified copy of the backup.
set -Eeuo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"
load_env "$BUNDLE_ROOT/metadata/build.env"
umask 077

DRY_RUN=0; ASSUME_YES=0; AUTO_ROLLBACK=1; COPY_TO=""; KEEP_NEW=0; SKIP_VERIFY=0
while (($#)); do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    --auto-rollback) AUTO_ROLLBACK=1 ;;
    --no-auto-rollback) AUTO_ROLLBACK=0 ;;
    --backup-copy-to) COPY_TO=${2:?--backup-copy-to needs a directory}; shift ;;
    --keep-new-config-files) KEEP_NEW=1 ;;
    --skip-verify) SKIP_VERIFY=1 ;;
    --allow-no-rollback-debs) export ALLOW_NO_ROLLBACK_DEBS=1 ;;
    -h|--help) sed -n '2,5p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

require_root
trap '' HUP   # a dropped SSH session must never kill the upgrade half-way
trap 'warn "error at line $LINENO: $BASH_COMMAND"' ERR
[[ $BUNDLE_ROOT != *[[:space:]]* ]] || die "bundle path must not contain whitespace: $BUNDLE_ROOT"
mkdir -p "$LOG_ROOT" "$BACKUP_ROOT"; chmod 700 "$LOG_ROOT" "$BACKUP_ROOT"
RUN_TS=$(date +%Y-%m-%d-%H%M%S)
LOG="$LOG_ROOT/install-$RUN_TS.log"
exec > >(tee -a "$LOG") 2>&1

exec 9>/run/nginx-offline-upgrade.lock
flock -n 9 || die "another nginx-offline-upgrade run is in progress"

CHANGES_STARTED=0; BACKUP_DIR=""; STATE=""
on_exit() {
  local rc=$?
  [[ -n $STATE ]] && rm -rf "$STATE"
  if ((rc != 0)); then
    trap '' INT TERM HUP   # never let the recovery itself be interrupted
    echo
    if ((CHANGES_STARTED)); then
      warn "UPGRADE FAILED after package changes began - the system may be in a mixed state."
      if ((AUTO_ROLLBACK)) && [[ -n $BACKUP_DIR ]]; then
        warn "--auto-rollback: restoring the previous version now"
        bash "$SCRIPT_DIR/rollback.sh" --yes "$BACKUP_DIR" \
          || warn "AUTOMATIC ROLLBACK FAILED - follow $BACKUP_DIR/RESTORE.txt (your config is in $BACKUP_DIR/nginx-config.tar.gz)"
      else
        warn "To restore the previous version AND configuration run:  bash $SCRIPT_DIR/rollback.sh $BACKUP_DIR"
        warn "Only the configuration:                                   bash $SCRIPT_DIR/rollback.sh --config-only $BACKUP_DIR"
        warn "Manual steps (no scripts needed): $BACKUP_DIR/RESTORE.txt"
      fi
    else
      warn "Upgrade stopped before any package change. Nothing needs rolling back."
    fi
    warn "Log: $LOG"
  fi
}
trap on_exit EXIT

info "nginx offline upgrade $RUN_TS (target $NGINX_DEB_VERSION)  dry-run=$DRY_RUN"

if inc=$(incomplete_backup_dir); then
  die "an earlier upgrade did not finish ($inc). Restore first: bash $SCRIPT_DIR/rollback.sh $inc"
fi

# --- Idempotency ----------------------------------------------------------------
cur=$(installed_version nginx)
if [[ $cur == "$NGINX_DEB_VERSION" ]]; then
  ok "nginx $cur is already installed - nothing to upgrade"
  if ((!SKIP_VERIFY)); then bash "$SCRIPT_DIR/verify.sh" || die "installed, but post-install verification failed"; fi
  exit 0
fi

# --- Steps 1-6: preflight (root, archive integrity, OS/arch, disk, service, config) ---
bash "$SCRIPT_DIR/preflight.sh" || die "preflight failed"
# What exists today decides the mode (nothing here is an error; missing pieces just mean "install it"):
HAD_PKG=0; HAD_DIR=0; HAD_CONF=0; CAN_PROBE=0
if [[ -n $cur ]]; then HAD_PKG=1; fi
if [[ -d /etc/nginx ]]; then HAD_DIR=1; fi
if [[ -f /etc/nginx/nginx.conf ]]; then HAD_CONF=1; fi
if ((HAD_CONF)) && [[ -x $NGINX_BIN ]]; then CAN_PROBE=1; fi
if ((HAD_PKG && HAD_CONF)); then
  info "mode: UPGRADE - nginx $cur and /etc/nginx/nginx.conf found; the existing configuration is preserved"
elif ((HAD_PKG && HAD_DIR)); then
  warn "mode: INSTALL - nginx $cur is installed but /etc/nginx/nginx.conf is missing; other files in /etc/nginx are kept, the package default nginx.conf is created"
elif ((HAD_PKG)); then
  warn "mode: INSTALL - nginx $cur is installed but /etc/nginx does not exist; the package default config is created"
elif ((HAD_DIR)); then
  warn "mode: INSTALL - nginx is not installed; the existing /etc/nginx content is kept, missing package files are added"
else
  info "mode: INSTALL - nginx is not installed and /etc/nginx does not exist (fresh installation)"
fi
PREV_VERSION=$(nginx_binary_version || true); : "${PREV_VERSION:=none}"

# --- Steps 8-9: simulate against the bundled local repo only, reject unsafe changes ------
STATE=$(mktemp -d /var/tmp/nginx-upgrade-apt.XXXXXX)
make_local_apt "$STATE" "$BUNDLE_ROOT/packages"
apt-get "${LOCAL_APT_OPTS[@]}" update >"$STATE/update.log" 2>&1 || { cat "$STATE/update.log" >&2; die "cannot index the bundled package repository"; }
if ! apt-get "${LOCAL_APT_OPTS[@]}" -s install "nginx=$NGINX_DEB_VERSION" >"$STATE/sim.txt" 2>&1; then
  cat "$STATE/sim.txt" >&2
  die "package transaction cannot be satisfied from the bundle (missing/conflicting dependencies)"
fi
cp "$BUNDLE_ROOT/metadata/allowed-upgrades.txt" "$STATE/allowed-upgrades.txt" 2>/dev/null || : >"$STATE/allowed-upgrades.txt"
echo "--- simulated package transaction ---"
grep -E '^(Inst|Remv)' "$STATE/sim.txt" | sed 's/^/  /'
echo "-------------------------------------"
analyze_transaction "$STATE/sim.txt" "$ALLOWED_REMOVE_REGEX" "$BUNDLE_ROOT/metadata/package-list.txt" "$STATE/allowed-upgrades.txt" \
  || die "REJECTED: transaction contains changes outside the approved scope"
ok "transaction is within the approved scope"

if ((DRY_RUN)); then
  ok "DRY RUN COMPLETE - no backup was taken and nothing was changed."
  exit 0
fi

if ((!ASSUME_YES)); then
  [[ -t 0 ]] || die "no terminal available for confirmation; re-run with --yes"
  printf 'Proceed with upgrade %s -> %s ? A brief nginx restart will occur. Type YES: ' "$PREV_VERSION" "$NGINX_VERSION"
  read -r ans; [[ $ans == YES ]] || die "aborted by operator"
fi

# --- Step 7: backup --------------------------------------------------------------
cfg_kb=$({ du -sk /etc/nginx 2>/dev/null || true; } | cut -f1); share_kb=$({ du -sk /usr/share/nginx 2>/dev/null || true; } | cut -f1)
need_mb=$(( ( ${cfg_kb:-0} * 4 + ${share_kb:-0} * 2 ) / 1024 + 50 ))
have_mb=$(df -Pm "$BACKUP_ROOT" | awk 'NR==2{print $4}')
((have_mb >= need_mb)) || die "not enough space for the backup in $BACKUP_ROOT (${have_mb} MB free, need ~${need_mb} MB)"
BACKUP_DIR="$BACKUP_ROOT/$RUN_TS"
[[ ! -e $BACKUP_DIR ]] || die "backup directory already exists, refusing to overwrite: $BACKUP_DIR"
mkdir -m 700 "$BACKUP_DIR"
B=$BACKUP_DIR
info "Creating backup in $B"

if ((HAD_DIR)); then
  tar --numeric-owner -pczf "$B/nginx-config.tar.gz" -C / etc/nginx
  snapshot_tree /etc/nginx "$B/etc-nginx"
else
  info "no /etc/nginx to back up (fresh installation)"
  : >"$B/etc-nginx.meta"; : >"$B/etc-nginx.sha"
fi
{ ssl_files_hashes || true; } >"$B/ssl-files-sha256.txt"
installed_nginx_pkgs >"$B/old-packages.txt"
dpkg -l 'nginx' 'nginx-*' 'libnginx-mod-*' >"$B/nginx-package-list.txt" 2>&1 || true
{
  while read -r p _; do dpkg-query -s "$p"; echo; dpkg -L "$p"; echo; done <"$B/old-packages.txt"
  echo "== dpkg --verify"; dpkg --verify nginx nginx-common 2>&1 || true
} >"$B/nginx-package-metadata.txt" 2>&1
{
  if [[ -x $NGINX_BIN ]]; then ls -l "$NGINX_BIN"; sha256sum "$NGINX_BIN"; "$NGINX_BIN" -V 2>&1 || true; echo; ldd "$NGINX_BIN" 2>&1 || true
  else echo "nginx binary not installed"; fi
} >"$B/nginx-binary-info.txt"
{
  systemctl cat nginx 2>&1 || true; echo
  systemctl show nginx -p FragmentPath -p DropInPaths -p MainPID -p ActiveState -p UnitFileState 2>&1 || true
} >"$B/nginx-systemd.txt"
if [[ -x $NGINX_BIN ]]; then "$NGINX_BIN" -v >"$B/nginx-version.txt" 2>&1 || true; else echo none >"$B/nginx-version.txt"; fi
if ((CAN_PROBE)); then
  "$NGINX_BIN" -t >"$B/nginx-config-test.txt" 2>&1 || true
  "$NGINX_BIN" -T >"$B/nginx-T.txt" 2>&1 || true
fi

extras=()
for f in /etc/systemd/system/nginx.service /etc/systemd/system/nginx.service.d /etc/logrotate.d/nginx /etc/default/nginx /etc/init.d/nginx /usr/share/nginx/html; do
  [[ -e $f ]] && extras+=("${f#/}")
done
if ((${#extras[@]})); then tar --numeric-owner -pczf "$B/nginx-systemd-and-misc.tar.gz" -C / "${extras[@]}"; fi

# Files the config depends on that live OUTSIDE /etc/nginx (certs, keys, dhparam, htpasswd, includes).
# Symlinks are dereferenced so e.g. /etc/letsencrypt/live/* is captured with its real content.
external_config_files >"$B/external-files.lst" || true
if [[ -s $B/external-files.lst ]]; then
  tar --numeric-owner -hpczf "$B/external-files.tar.gz" -C / -T <(sed 's#^/##' "$B/external-files.lst")
  info "also backed up $(wc -l <"$B/external-files.lst") config-referenced file(s) outside /etc/nginx"
fi
# Plain, directly usable copy of the config tree (restorable with nothing but cp/mv)
if ((HAD_DIR)); then cp -a /etc/nginx "$B/config-tree"; fi
# Recovery tooling + manual instructions travel WITH the backup (the bundle may be gone later)
mkdir "$B/scripts"; install -m 0755 "$SCRIPT_DIR/lib.sh" "$SCRIPT_DIR/rollback.sh" "$B/scripts/"
cat >"$B/RESTORE.txt" <<EOT
Recovery for the nginx upgrade of $RUN_TS (all steps work offline; run as root)

A) Everything (packages + config), preferred:
     bash $B/scripts/rollback.sh $B
B) Config only (packages left as they are):
     bash $B/scripts/rollback.sh --config-only $B
C) By hand, no scripts:
     systemctl stop nginx
     mv /etc/nginx /etc/nginx.broken 2>/dev/null
     [ -f $B/nginx-config.tar.gz ] && tar --numeric-owner -xpzf $B/nginx-config.tar.gz -C /   # (absent when /etc/nginx did not exist before)
     [ -f $B/external-files.tar.gz ] && tar --skip-old-files --numeric-owner -xpzf $B/external-files.tar.gz -C /
     dpkg -i $B/rollback-packages/*.deb                        # previous nginx packages
     nginx -t && systemctl start nginx
Backup content: nginx-config.tar.gz (/etc/nginx), config-tree/ (same, uncompressed), external-files.tar.gz
(certs/keys outside /etc/nginx), rollback-packages/ (exact previous .debs), *-systemd-and-misc.tar.gz.
EOT
echo "IN-PROGRESS $RUN_TS" >"$B/STATUS"

mkdir "$B/rollback-packages"
while read -r p v; do
  src=$(find_old_deb "$p" "$v" "$BUNDLE_ROOT") || {
    [[ ${ALLOW_NO_ROLLBACK_DEBS:-0} == 1 ]] && { warn "no rollback .deb for $p $v"; continue; }
    die "rollback package for $p $v vanished"; }
  cp -p "$src" "$B/rollback-packages/"
done <"$B/old-packages.txt"

# pre-upgrade behavioural baselines (compared again by verify.sh)
{ listening_ports || true; } >"$B/baseline-listening-ports.txt"
: >"$B/baseline-tls.txt"
if ((CAN_PROBE)) && command -v openssl >/dev/null 2>&1; then
  while read -r p; do if [[ -n $p ]]; then tls_summary_line "$p" >>"$B/baseline-tls.txt"; fi; done < <(ssl_listen_ports)
fi
: >"$B/baseline-endpoints.txt"
if command -v curl >/dev/null 2>&1 && [[ -s $BUNDLE_ROOT/verify-urls.txt ]]; then
  while read -r u _ ip; do printf '%s\t%s\n' "$u" "$(probe_url "$u" "$ip")" >>"$B/baseline-endpoints.txt"; done < <(read_urls "$BUNDLE_ROOT/verify-urls.txt")
fi

was_active=no; systemctl is-active --quiet nginx && was_active=yes
cat >"$B/state.env" <<EOF
BACKUP_DIR="$B"
RUN_TS="$RUN_TS"
WAS_ACTIVE="$was_active"
WAS_ENABLED="$(systemctl is-enabled nginx 2>/dev/null || echo unknown)"
PREV_VERSION="$PREV_VERSION"
PREV_DEB_VERSION="$cur"
HAD_PKG="$HAD_PKG"
HAD_DIR="$HAD_DIR"
HAD_CONF="$HAD_CONF"
NEW_DEB_VERSION="$NGINX_DEB_VERSION"
ALLOWED_REMOVE_REGEX="$ALLOWED_REMOVE_REGEX"
EOF
{ echo "created: $RUN_TS"; echo "host: $(hostname -f 2>/dev/null || hostname)"; echo "bundle: $BUNDLE_ROOT"; echo; cat "$B/old-packages.txt"; } >"$B/backup-summary.txt"
( cd "$B" && find . -type f ! -name backup-manifest.txt ! -name STATUS -print0 | sort -z | xargs -0 sha256sum >backup-manifest.txt )

# verify the recovery point (AC-11)
( cd "$B" && sha256sum -c --quiet backup-manifest.txt ) || die "backup self-check failed (checksums)"
if ((HAD_DIR)); then
  tar --numeric-owner -dzf "$B/nginx-config.tar.gz" -C / || die "backup does not match /etc/nginx - aborting before any change"
  [[ $(tar -tzf "$B/nginx-config.tar.gz" | wc -l) == $(find /etc/nginx | wc -l) ]] || die "backup archive is incomplete"
fi
ok "backup verified: $B"
if [[ -n $COPY_TO ]]; then
  mkdir -p "$COPY_TO" && cp -a "$B" "$COPY_TO/" && ( cd "$COPY_TO/$(basename "$B")" && sha256sum -c --quiet backup-manifest.txt ) \
    || die "could not write/verify the second backup copy in $COPY_TO - aborting before any change"
  ok "second backup copy verified: $COPY_TO/$(basename "$B")"
fi

# --- Step 10: install -------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l
info "Installing verified packages from the local bundle"
CHANGES_STARTED=1
trap '' INT TERM HUP    # do not let Ctrl-C / signals interrupt dpkg mid-transaction
apt-get "${LOCAL_APT_OPTS[@]}" -y -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confmiss \
  install "nginx=$NGINX_DEB_VERSION"
[[ $(installed_version nginx) == "$NGINX_DEB_VERSION" ]] || die "nginx $NGINX_DEB_VERSION is not the installed version after install"
ok "packages installed"

# --- Step 11: reconcile config so behaviour is unchanged -----------------------------
snapshot_tree /etc/nginx "$STATE/post"
export LC_ALL=C
{ comm -23 "$B/etc-nginx.meta" "$STATE/post.meta" | awk -F'\t' '$2=="f"||$2=="l"||$2=="d"{print $1}'
  comm -23 "$B/etc-nginx.sha"  "$STATE/post.sha"  | sed 's/^[0-9a-f]\{64\}  //'; } | sort -u >"$STATE/restore.lst"
# Module-enable links (Ubuntu's /etc/nginx/modules-enabled/*.conf -> /usr/share/nginx/modules-available/...) whose
# target was removed together with the replaced distro module package must NOT come back as dangling links:
# nginx would fail to start on them. They are left out, listed in $B/disabled-modules.txt and reported.
: >"$B/disabled-modules.txt"
if [[ -s $STATE/restore.lst ]]; then
  : >"$STATE/restore.keep"
  while IFS= read -r f; do
    tgt=$(awk -F'\t' -v p="$f" '$1==p && $2=="l"{print $5; exit}' "$B/etc-nginx.meta")
    if [[ -n $tgt ]]; then
      [[ $tgt == /* ]] || tgt="$(dirname "$f")/$tgt"
      if [[ ! -e $tgt ]]; then printf '%s -> %s\n' "$f" "$tgt" >>"$B/disabled-modules.txt"; continue; fi
    fi
    printf '%s\n' "$f" >>"$STATE/restore.keep"
  done <"$STATE/restore.lst"
  mv "$STATE/restore.keep" "$STATE/restore.lst"
fi
if [[ -s $B/disabled-modules.txt ]]; then
  warn "these module links were NOT restored because the module package they point to is replaced by the official build"
  warn "(stream/mail are built into the official binary; other modules need an nginx.org nginx-module-* package):"
  sed 's/^/    /' "$B/disabled-modules.txt" >&2
fi
if [[ -s $STATE/restore.lst ]]; then
  warn "package scripts changed/removed these config files; restoring from backup:"; sed 's/^/    /' "$STATE/restore.lst" >&2
  sed 's#^/##' "$STATE/restore.lst" >"$STATE/restore-members.lst"
  tar --numeric-owner -xpzf "$B/nginx-config.tar.gz" -C / --overwrite --no-recursion -T "$STATE/restore-members.lst"
fi
comm -13 <(cut -f1 "$B/etc-nginx.meta" | sort) <(find /etc/nginx \( -type f -o -type l \) | sort) >"$STATE/added.lst"
# Quarantine package-added files only when UPGRADING an existing install (the old config already had its own
# copies). With no nginx installed, the existing config may rely on package files (mime.types, ...): keep them.
if [[ -s $STATE/added.lst ]] && ((HAD_CONF && HAD_PKG)); then
  if ((KEEP_NEW)); then warn "package added config files (kept: --keep-new-config-files):"; sed 's/^/    /' "$STATE/added.lst" >&2
  else
    warn "package added config files that were not part of your configuration; quarantining to $B/package-added-config-files/"
    while read -r f; do
      mkdir -p "$B/package-added-config-files/$(dirname "${f#/}")"; mv "$f" "$B/package-added-config-files/${f#/}"; echo "    $f"
    done <"$STATE/added.lst"
  fi
fi
unset LC_ALL

# Integrity gate: every file/symlink that existed before MUST exist again with identical content.
snapshot_tree /etc/nginx "$STATE/final"
[[ -d /etc/nginx && -f /etc/nginx/nginx.conf ]] || die "/etc/nginx/nginx.conf is missing after the installation"
missing=$(comm -23 "$B/etc-nginx.sha" "$STATE/final.sha" | wc -l)
((missing == 0)) || { comm -23 "$B/etc-nginx.sha" "$STATE/final.sha" | sed 's/^/    /' >&2; die "configuration integrity check failed: $missing file(s) differ from the backup"; }
ok "configuration integrity verified: all original files present and unchanged"

# --- Steps 11-12: validate and (re)start --------------------------------------------
systemctl daemon-reload || warn "systemctl daemon-reload failed"
"$NGINX_BIN" -t || die "nginx configuration test FAILED after upgrade"
ok "nginx configuration valid"

load_env "$B/state.env"
if [[ $WAS_ENABLED == enabled ]]; then systemctl enable nginx >/dev/null 2>&1 || true; fi
if [[ $WAS_ACTIVE == yes ]]; then
  if systemctl is-active --quiet nginx; then
    pid=$(systemctl show -p MainPID --value nginx)
    if [[ $pid != 0 ]] && readlink "/proc/$pid/exe" 2>/dev/null | grep -q '(deleted)'; then
      info "running master still uses the old binary - restarting nginx"; systemctl restart nginx
    fi
  else
    info "starting nginx"; systemctl start nginx
  fi
  sleep 2
  systemctl is-active --quiet nginx || die "nginx is not active after upgrade"
fi

# --- Step 13: post-installation checks -----------------------------------------------
TLS_RESULT="SKIPPED"; APP_RESULT="SKIPPED"; VERIFY_RC=0
if ((!SKIP_VERIFY)); then
  bash "$SCRIPT_DIR/verify.sh" --backup-dir "$B" || VERIFY_RC=$?
  [[ -r $B/verify-summary.env ]] && load_env "$B/verify-summary.env"
fi

NEW_VERSION=$(nginx_binary_version)
{
  if ((VERIFY_RC == 0)); then echo "Nginx Upgrade: SUCCESS"; else echo "Nginx Upgrade: COMPLETED WITH FAILED CHECKS"; fi
  echo "Previous Version: $PREV_VERSION"
  echo "Installed Version: $NEW_VERSION"
  echo "Configuration: VALID"
  echo "Service: $(nginx_state | tr a-z A-Z)"
  echo "TLS Checks: $TLS_RESULT"
  echo "Application Checks: $APP_RESULT"
  echo "Rollback Backup: AVAILABLE ($B)"
} | tee "$B/installation-report.txt"
echo "FINISHED verify-rc=$VERIFY_RC $(date +%F-%H%M%S)" >"$B/STATUS"   # no longer IN-PROGRESS
((VERIFY_RC == 0)) || die "post-installation verification failed (see $B/verification-report.txt)"
