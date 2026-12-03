#!/usr/bin/env bash
# Post-installation verification (read-only). Exit 0 = all checks passed.
#   bash scripts/verify.sh [--backup-dir DIR]
# With a backup dir (default: the latest one) it also compares behaviour with the
# pre-upgrade baselines: config tree, SSL files, listening ports, TLS and endpoints.
set -uo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib.sh"
load_env "$BUNDLE_ROOT/metadata/build.env"

BACKUP_DIR=""
while (($#)); do
  case $1 in --backup-dir) BACKUP_DIR=${2:?}; shift ;; *) die "unknown option: $1" ;; esac
  shift
done
require_root
[[ -n $BACKUP_DIR ]] || BACKUP_DIR=$(latest_backup_dir)
OUTDIR=${BACKUP_DIR:-$LOG_ROOT}; mkdir -p "$OUTDIR"
REPORT="$OUTDIR/verification-report.txt"
exec > >(tee "$REPORT") 2>&1
HAVE_BASE=0; [[ -n $BACKUP_DIR && -r $BACKUP_DIR/state.env ]] && HAVE_BASE=1
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

FAILS=0; TLS_FAIL=0; TLS_RAN=0; APP_FAIL=0; APP_RAN=0
pass() { ok "PASS  $*"; }
fail() { warn "FAIL  $*"; FAILS=$((FAILS + 1)); }
skip() { info "SKIP  $*"; }

info "Verification: expecting nginx $NGINX_VERSION ($NGINX_DEB_VERSION); baseline: $([[ $HAVE_BASE == 1 ]] && echo "$BACKUP_DIR" || echo none)"

# --- AC-01 / AC-02 version + package ------------------------------------------------
v=$(nginx_binary_version)
[[ $v == "$NGINX_VERSION" ]] && pass "nginx -v reports nginx/$v" || fail "nginx -v reports '$v', expected $NGINX_VERSION"
"$NGINX_BIN" -V >"$OUTDIR/nginx-V-after.txt" 2>&1 || true
iv=$(installed_version nginx)
[[ $iv == "$NGINX_DEB_VERSION" ]] && pass "package nginx $iv installed" || fail "package version is '$iv', expected $NGINX_DEB_VERSION"
maint=$(dpkg-query -W -f='${Maintainer}' nginx 2>/dev/null || true)
[[ $maint == *[Nn]ginx* ]] && pass "package maintainer: $maint" || fail "package maintainer '$maint' does not look like the nginx.org package"
[[ $(dpkg-query -W -f='${Architecture}' nginx 2>/dev/null) == "$TARGET_ARCH" ]] && pass "package architecture $TARGET_ARCH" || fail "package architecture is not $TARGET_ARCH"

# --- AC-04 dependencies ---------------------------------------------------------------
audit=$(dpkg --audit 2>&1 || true)
[[ -z $audit ]] && pass "dpkg --audit clean" || fail "dpkg reports problems: $audit"
if apt-get check >"$TMP/aptcheck.txt" 2>&1; then pass "apt-get check: all dependencies satisfied"
else fail "apt-get check failed: $(tail -3 "$TMP/aptcheck.txt" | tr '\n' ' ')"; fi

# --- AC-07 config ---------------------------------------------------------------------------
if "$NGINX_BIN" -t >"$TMP/t.txt" 2>&1; then pass "nginx -t: $(tr '\n' ' ' <"$TMP/t.txt")"; else fail "nginx -t failed: $(tr '\n' ' ' <"$TMP/t.txt")"; fi
"$NGINX_BIN" -T >"$OUTDIR/nginx-T-after.txt" 2>&1 || true

# --- AC-08 service / processes ---------------------------------------------------------------
WAS_ACTIVE=yes; ((HAVE_BASE)) && load_env "$BACKUP_DIR/state.env"
if [[ ${WAS_ACTIVE:-yes} == no ]]; then
  skip "service/process checks: nginx was not running before the installation, so it is not required to run now (service: $(nginx_state))"
else
systemctl is-active --quiet nginx && pass "service active" || fail "service is not active"
en=$(systemctl is-enabled nginx 2>/dev/null || true)
if ((HAVE_BASE)); then
  load_env "$BACKUP_DIR/state.env"
  [[ $en == "$WAS_ENABLED" ]] && pass "service enabled-state unchanged ($en)" || fail "enabled-state changed: was '$WAS_ENABLED', now '$en'"
else info "service enabled-state: $en"; fi
n=$(pgrep -cx nginx || true)
((n >= 2)) && pass "$n nginx processes running (master + workers)" || fail "only ${n} nginx process(es) running"
mpid=$(systemctl show -p MainPID --value nginx 2>/dev/null || echo 0)
if [[ $mpid != 0 ]]; then
  readlink "/proc/$mpid/exe" 2>/dev/null | grep -q '(deleted)' && fail "master process still runs a deleted (old) binary - restart nginx" || pass "master process runs the installed binary"
fi
fi

# --- listening ports ----------------------------------------------------------------------------
if command -v ss >/dev/null 2>&1; then
  listening_ports >"$TMP/ports.now"
  info "listening ports: $(tr '\n' ' ' <"$TMP/ports.now")"
  if ((HAVE_BASE)) && [[ -s $BACKUP_DIR/baseline-listening-ports.txt ]]; then
    missing=$(comm -23 "$BACKUP_DIR/baseline-listening-ports.txt" "$TMP/ports.now" | tr '\n' ' ')
    [[ -z $missing ]] && pass "all previously listening ports are listening" || fail "ports no longer listening: $missing"
  fi
else skip "ss not installed"; fi

# --- logs ---------------------------------------------------------------------------------------------
journalctl -u nginx -n 100 --no-pager >"$OUTDIR/journal-nginx.txt" 2>&1 || true
tail -n 100 /var/log/nginx/access.log >"$OUTDIR/access-log-tail.txt" 2>&1 || true
tail -n 100 /var/log/nginx/error.log  >"$OUTDIR/error-log-tail.txt"  2>&1 || true
if grep -Eq '\[(emerg|alert|crit)\]' "$OUTDIR/journal-nginx.txt" "$OUTDIR/error-log-tail.txt" 2>/dev/null; then
  warn "NOTE  critical entries in recent nginx logs - review $OUTDIR/journal-nginx.txt and error-log-tail.txt"
else pass "no emerg/alert/crit entries in recent logs"; fi

# --- AC-05 / AC-06 configuration + SSL preservation ----------------------------------------------------
HAD_DIR=1; ((HAVE_BASE)) && load_env "$BACKUP_DIR/state.env"
if ((HAVE_BASE)) && [[ ${HAD_DIR:-1} == 1 ]]; then
  snapshot_tree /etc/nginx "$TMP/now"
  old_only=$( (LC_ALL=C comm -23 "$BACKUP_DIR/etc-nginx.meta" "$TMP/now.meta"; LC_ALL=C comm -23 "$BACKUP_DIR/etc-nginx.sha" "$TMP/now.sha") | head -200)
  if [[ -s $BACKUP_DIR/disabled-modules.txt ]]; then   # deliberately not restored (replaced distro modules)
    old_only=$(printf '%s\n' "$old_only" | grep -vFf <(cut -d' ' -f1 "$BACKUP_DIR/disabled-modules.txt") | head -20 || true)
    note_dm=$(wc -l <"$BACKUP_DIR/disabled-modules.txt"); warn "NOTE  $note_dm distro module link(s) intentionally disabled (see $BACKUP_DIR/disabled-modules.txt)"
  fi
  new_only=$( (LC_ALL=C comm -13 "$BACKUP_DIR/etc-nginx.meta" "$TMP/now.meta") | head -20)
  if [[ -z $old_only && -z $new_only ]]; then pass "/etc/nginx identical to pre-upgrade backup (content, mode, owner)"
  elif [[ -z $old_only ]]; then warn "NOTE  /etc/nginx has additional entries (e.g. kept package files):"; echo "$new_only" | sed 's/^/        /' >&2; pass "no existing configuration was altered"
  else fail "existing configuration differs from backup:"; echo "$old_only" | sed 's/^/        /' >&2; fi
  ssl_files_hashes >"$TMP/ssl.now"
  if diff -q "$BACKUP_DIR/ssl-files-sha256.txt" "$TMP/ssl.now" >/dev/null; then pass "SSL certificates/keys intact ($(wc -l <"$TMP/ssl.now") files; content, mode, owner)"
  else fail "SSL files differ from backup"; diff "$BACKUP_DIR/ssl-files-sha256.txt" "$TMP/ssl.now" | sed 's/^/        /' >&2; fi
else skip "config/SSL comparison (no pre-existing configuration to compare with)"; fi

# --- AC-10 TLS ---------------------------------------------------------------------------------------------
if command -v openssl >/dev/null 2>&1; then
  while read -r p; do
    [[ -n $p ]] || continue
    TLS_RAN=1
    line=$(tls_summary_line "$p"); info "TLS port $p: $line"
    base=""; ((HAVE_BASE)) && base=$(grep "^$p " "$BACKUP_DIR/baseline-tls.txt" 2>/dev/null || true)
    if [[ -n $base ]]; then
      if [[ $line == "$base" ]]; then pass "TLS port $p unchanged vs baseline (protocols + certificate)"
      else fail "TLS port $p differs. before: $base  after: $line"; TLS_FAIL=1; fi
    elif [[ $line == *tls1.2=ok* || $line == *tls1.3=ok* ]]; then pass "TLS port $p negotiates TLS"
    else fail "TLS port $p: no TLS 1.2/1.3 handshake succeeded"; TLS_FAIL=1; fi
  done < <(ssl_listen_ports)
  ((TLS_RAN)) || skip "no ssl listeners in configuration"
else skip "openssl not installed - TLS checks not run"; fi

# --- AC-09 application endpoints -------------------------------------------------------------------------------
if [[ -s $BUNDLE_ROOT/verify-urls.txt ]] && command -v curl >/dev/null 2>&1; then
  while read -r u e ip; do
    APP_RAN=1
    code=$(probe_url "$u" "$ip")
    if [[ $e != - ]]; then want=$e
    elif ((HAVE_BASE)); then want=$(awk -F'\t' -v u="$u" '$1==u{print $2}' "$BACKUP_DIR/baseline-endpoints.txt")
    else want=""; fi
    if [[ -n $want ]]; then
      [[ $code == "$want" ]] && pass "endpoint $u -> $code (expected $want)" || { fail "endpoint $u -> $code (expected $want)"; APP_FAIL=1; }
    else
      [[ $code != 000 && $code -lt 500 ]] && pass "endpoint $u -> $code" || { fail "endpoint $u -> $code"; APP_FAIL=1; }
    fi
    if [[ $u == https://* ]] && command -v openssl >/dev/null 2>&1; then
      url_host_matches_cert "$u" "$ip" && pass "certificate matches hostname for $u" || { fail "certificate does NOT match hostname for $u"; TLS_FAIL=1; TLS_RAN=1; }
    fi
  done < <(read_urls "$BUNDLE_ROOT/verify-urls.txt")
else skip "no endpoints configured (verify-urls.txt) - application checks NOT run (AC-09 unverified)"; fi

res() { # RAN FAIL
  if (($1 == 0)); then echo SKIPPED; elif (($2)); then echo FAILED; else echo PASSED; fi
}
cat >"$OUTDIR/verify-summary.env" <<EOF
TLS_RESULT="$(res "$TLS_RAN" "$TLS_FAIL")"
APP_RESULT="$(res "$APP_RAN" "$APP_FAIL")"
CHECKS_FAILED="$FAILS"
EOF
echo
if ((FAILS)); then warn "VERIFICATION FAILED: $FAILS check(s) failed. Report: $REPORT"; exit 1; fi
ok "VERIFICATION PASSED. Report: $REPORT"
