#!/usr/bin/env bash
# Read-only production preflight (installer steps 1-6 + rollback readiness).
# Makes NO changes to the system. Exit 0 = safe to proceed, 1 = at least one check failed.
set -uo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"
load_env "$BUNDLE_ROOT/metadata/build.env"

FAILS=0; WARNS=0
shopt -s nullglob
pass() { ok "PASS  $*"; }
fail() { warn "FAIL  $*"; FAILS=$((FAILS + 1)); }
note() { warn "NOTE  $*"; WARNS=$((WARNS + 1)); }
MIN_FREE_MB=${MIN_FREE_MB:-500}

info "Preflight for nginx $NGINX_VERSION ($NGINX_DEB_VERSION) -> Ubuntu $TARGET_OS_VERSION/$TARGET_ARCH"

# 1. root
[[ $EUID -eq 0 ]] && pass "running as root" || fail "must run as root"

# 3. OS + architecture
# shellcheck source=/dev/null
. /etc/os-release
if [[ ${ID:-} == ubuntu && ${VERSION_ID:-} == "$TARGET_OS_VERSION" && ${VERSION_CODENAME:-} == "$TARGET_CODENAME" ]]; then
  pass "OS is Ubuntu $VERSION_ID ($VERSION_CODENAME)"
else fail "OS is ${PRETTY_NAME:-unknown}; this bundle is for Ubuntu $TARGET_OS_VERSION ($TARGET_CODENAME)"; fi
[[ $(dpkg --print-architecture 2>/dev/null) == "$TARGET_ARCH" ]] && pass "architecture $TARGET_ARCH" \
  || fail "architecture is $(dpkg --print-architecture 2>/dev/null), need $TARGET_ARCH"

# tools
for c in apt-get dpkg dpkg-deb dpkg-query gpg gpgv tar sha256sum flock find awk; do
  command -v "$c" >/dev/null 2>&1 || fail "required tool missing: $c"
done
have_systemd && pass "systemd is the running init" || note "systemd is not running here - service start/stop/enable steps are skipped and the service state is judged from the nginx process"
for c in ss openssl curl; do
  command -v "$c" >/dev/null 2>&1 || note "optional tool missing: $c (related post-install checks will be skipped/limited)"
done

# 2. archive integrity (SHA256SUMS) + authenticity (signed upstream indexes)
if (cd "$BUNDLE_ROOT" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1); then pass "bundle checksums (SHA256SUMS) match"
else fail "bundle checksum verification failed - archive is corrupt or modified"; fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
if ( prepare_keyring "$BUNDLE_ROOT/keys/nginx_signing.key" "$TMP/nginx.gpg" \
     && verify_index_chain "$BUNDLE_ROOT/metadata/apt-lists" "$TMP/nginx.gpg" "$TMP/verified.txt" \
     && verify_debs_in_index "$TMP/verified.txt" "$BUNDLE_ROOT"/packages/*.deb "$BUNDLE_ROOT"/packages/dependencies/*.deb "$BUNDLE_ROOT"/rollback-packages/*.deb ) >"$TMP/chain.log" 2>&1; then
  pass "package authenticity: signed indexes + pinned nginx key verified"
else
  sed 's/^/        /' "$TMP/chain.log" >&2; fail "package authenticity check failed"
fi

# bundle must not be writable by non-root
bad_perm=$(find "$BUNDLE_ROOT" \( ! -user root -o -perm -0002 -o -perm -0020 \) -print -quit 2>/dev/null)
[[ -z $bad_perm ]] && pass "bundle is root-owned and not group/world-writable" \
  || fail "bundle has unsafe ownership/permissions (e.g. $bad_perm). Extract as root: tar -xzf ... (umask 022)"

# 4. disk space
for mp in /var /usr /etc; do
  free=$(df -Pm "$mp" | awk 'NR==2{print $4}')
  ((free >= MIN_FREE_MB)) && pass "$mp has ${free} MB free" || fail "$mp has only ${free} MB free (need ${MIN_FREE_MB})"
done

# dpkg must be healthy and no earlier upgrade may be half-finished
audit=$(dpkg --audit 2>&1 || true)
if [[ -n $audit ]]; then
  printf '%s\n' "$audit" | sed 's/^/        dpkg --audit: /' >&2
  fail "dpkg reports broken/half-configured packages (see above; fix with: dpkg --configure -a)"
else pass "dpkg database is consistent"; fi
if inc=$(incomplete_backup_dir); then fail "an earlier upgrade did not finish: $inc - run: bash $SCRIPT_DIR/rollback.sh $inc"; else pass "no interrupted earlier upgrade"; fi
mkdir -p "$BACKUP_ROOT" 2>/dev/null
[[ -d $BACKUP_ROOT && -w $BACKUP_ROOT ]] && pass "backup location writable: $BACKUP_ROOT" || fail "backup location not writable: $BACKUP_ROOT"
if [[ -f /etc/nginx/nginx.conf ]]; then pass "/etc/nginx/nginx.conf exists - existing configuration will be preserved"
elif [[ -d /etc/nginx ]]; then note "/etc/nginx exists without nginx.conf - installation proceeds, existing files are kept"
else note "/etc/nginx does not exist - installation proceeds with the package default configuration"; fi

# 5. current nginx state
cur=$(installed_version nginx)
if [[ -z $cur ]]; then note "nginx package is not installed - this will be a fresh installation (rollback = remove nginx again)"
else
  pass "installed nginx package: $cur (binary reports $(nginx_binary_version))"
  if [[ $cur == "$NGINX_DEB_VERSION" ]]; then note "target version already installed - installer will treat this as complete"; fi
fi
systemctl is-active --quiet nginx && info "nginx service: active" || note "nginx service is not active"
if busy=$(pgrep -a -x 'apt|apt-get|dpkg|unattended-upgr' 2>/dev/null) && [[ -n $busy ]]; then
  printf '%s\n' "$busy" | sed 's/^/        running: /' >&2
  fail "another apt/dpkg process is running (see above)"; else pass "no competing package manager running"; fi

# 6. current configuration validity
if [[ -x $NGINX_BIN && -f /etc/nginx/nginx.conf ]]; then
  if "$NGINX_BIN" -t >"$TMP/nginx-t.log" 2>&1; then pass "current nginx configuration test passes"
  else sed 's/^/        /' "$TMP/nginx-t.log" >&2; fail "current nginx configuration is INVALID - fix before upgrading"; fi
else info "no existing nginx binary/config to test - skipped"; fi

# distro (non-nginx.org) packages that the official build replaces
mods=$(installed_nginx_pkgs | awk '$1 ~ /^(libnginx-mod-|nginx-(core|full|light|extras))/ {print $1}' | tr '\n' ' ')
if [[ -n $mods ]]; then
  note "distro nginx packages will be replaced by the official build: $mods"
  note "  config files are preserved; module-load links for removed modules are disabled (stream/mail are built in). If your config uses directives of a removed module, nginx -t fails after the upgrade and the previous version is restored automatically."
fi

# rollback readiness: exact old .debs must exist (bundle or apt cache)
missing=0
while read -r p v; do
  [[ -n $p ]] || continue
  if path=$(find_old_deb "$p" "$v" "$BUNDLE_ROOT"); then info "rollback package available: $p $v ($path)"
  else warn "rollback package NOT available: $p $v"; missing=1; fi
done < <(installed_nginx_pkgs)
if ((missing)); then
  if [[ ${ALLOW_NO_ROLLBACK_DEBS:-0} == 1 ]]; then note "proceeding WITHOUT rollback packages (ALLOW_NO_ROLLBACK_DEBS=1)"
  else fail "cannot guarantee rollback: exact installed .deb files are unavailable (bundle built for $OLD_NGINX_VERSION; see README)"; fi
elif [[ -z $(installed_nginx_pkgs) ]]; then info "no nginx packages installed - nothing to retain for rollback"
else pass "exact current .deb files are retained for rollback"; fi

echo
if ((FAILS)); then warn "PREFLIGHT FAILED: $FAILS failure(s), $WARNS note(s). Nothing was changed."; exit 1; fi
ok "PREFLIGHT PASSED ($WARNS note(s))"
